// Package hub owns the in-memory rooms. It knows nothing about WebSockets:
// a connection arrives as a Conn with a non-blocking Send and a Close callback,
// which keeps the routing rules testable without a network.
package hub

import (
	"sync"
	"time"

	"bnote-mobile/relay/internal/frame"
)

type Limits struct {
	MaxTerminals int
	EmptyRoomTTL time.Duration
}

func DefaultLimits() Limits {
	return Limits{MaxTerminals: 8, EmptyRoomTTL: time.Hour}
}

// Conn is one joined peer. Send must not block: it reports false when the
// peer's outbound queue is full, and the hub then disconnects that peer.
// Close must be safe to call from another goroutine.
type Conn struct {
	Role   frame.Role
	Room   string
	Device string
	Send   func(frame.Frame) bool
	Close  func(code string)
}

type room struct {
	host       *Conn
	hostToken  [32]byte
	hasToken   bool
	terminals  map[*Conn]struct{}
	emptySince time.Time
}

type Hub struct {
	mu     sync.Mutex
	rooms  map[string]*room
	limits Limits
}

func New(limits Limits) *Hub {
	return &Hub{rooms: make(map[string]*room), limits: limits}
}

// JoinHost is the checked form of Join used by the server.
func (h *Hub) JoinHost(c *Conn, tokenHash [32]byte) (*Conn, *frame.Error) {
	h.mu.Lock()
	defer h.mu.Unlock()

	r, ok := h.rooms[c.Room]
	if !ok {
		r = &room{terminals: make(map[*Conn]struct{})}
		h.rooms[c.Room] = r
	}
	if r.hasToken && r.hostToken != tokenHash {
		return nil, &frame.Error{Code: "AUTH_FAILED", Message: "host token mismatch"}
	}
	if !r.hasToken {
		r.hostToken = tokenHash
		r.hasToken = true
	}
	old := r.host
	r.host = c
	r.emptySince = time.Time{}
	return old, nil
}

// JoinTerminal is the checked form of Join used by the server.
func (h *Hub) JoinTerminal(c *Conn) *frame.Error {
	h.mu.Lock()
	defer h.mu.Unlock()

	r, ok := h.rooms[c.Room]
	if !ok {
		r = &room{terminals: make(map[*Conn]struct{})}
		h.rooms[c.Room] = r
	}
	if len(r.terminals) >= h.limits.MaxTerminals {
		return &frame.Error{Code: "ROOM_FULL", Message: "too many terminals in room"}
	}
	r.terminals[c] = struct{}{}
	r.emptySince = time.Time{}
	return nil
}

// Leave removes c if it is still the member the room holds. A replaced host
// calling Leave later must not clear its successor.
func (h *Hub) Leave(c *Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	r, ok := h.rooms[c.Room]
	if !ok {
		return
	}
	if c.Role == frame.RoleHost {
		if r.host == c {
			r.host = nil
		}
	} else {
		delete(r.terminals, c)
	}
	if r.host == nil && len(r.terminals) == 0 {
		r.emptySince = time.Now()
	}
}

// Forward delivers f to the peers of c's room. It returns the peers whose
// queues overflowed; the caller closes them with code "PEER_SLOW".
func (h *Hub) Forward(c *Conn, f frame.Frame) []*Conn {
	h.mu.Lock()
	defer h.mu.Unlock()

	r, ok := h.rooms[c.Room]
	if !ok {
		return nil
	}

	var slow []*Conn
	if c.Role == frame.RoleHost {
		if r.host != c {
			return nil
		}
		for t := range r.terminals {
			if !t.Send(f) {
				slow = append(slow, t)
			}
		}
		return slow
	}

	if _, ok := r.terminals[c]; !ok {
		return nil
	}
	if r.host != nil && !r.host.Send(f) {
		slow = append(slow, r.host)
	}
	return slow
}

// Sweep drops rooms that have had no host and no terminal for the TTL.
func (h *Hub) Sweep(now time.Time) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for id, r := range h.rooms {
		if r.host != nil || len(r.terminals) > 0 {
			continue
		}
		if now.Sub(r.emptySince) >= h.limits.EmptyRoomTTL {
			delete(h.rooms, id)
		}
	}
}

func (h *Hub) Rooms() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.rooms)
}

// HasHost reports whether a room currently has a host connection. Used only
// by tests and diagnostics; the phone never depends on it.
func (h *Hub) HasHost(roomID string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	r, ok := h.rooms[roomID]
	return ok && r.host != nil
}
