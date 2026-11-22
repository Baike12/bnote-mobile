package hub

import (
	"testing"
	"time"

	"bnote-mobile/relay/internal/frame"
)

type fakePeer struct {
	conn   *Conn
	inbox  chan frame.Frame
	closed chan string
	block  bool
}

func newFake(role frame.Role, room, device string) *fakePeer {
	f := &fakePeer{inbox: make(chan frame.Frame, 16), closed: make(chan string, 1)}
	f.conn = &Conn{
		Role:   role,
		Room:   room,
		Device: device,
		Send: func(fr frame.Frame) bool {
			if f.block {
				return false
			}
			f.inbox <- fr
			return true
		},
		Close: func(code string) { f.closed <- code },
	}
	return f
}

func token(n byte) [32]byte {
	var h [32]byte
	h[0] = n
	return h
}

func dataFrame(room, device string, seq uint64) frame.Frame {
	return frame.Frame{
		V: frame.Version, Type: frame.TypeData, Room: room, Device: device,
		MsgID: "00112233445566778899aabbccddeeff", Seq: seq,
		Chunk: 0, Chunks: 1, Total: 2, Payload: []byte{byte(seq), 1},
	}
}

func TestHostForwardsToTerminals(t *testing.T) {
	h := New(DefaultLimits())
	host := newFake(frame.RoleHost, "room", "host")
	term := newFake(frame.RoleTerminal, "room", "term")
	if _, err := h.JoinHost(host.conn, token(1)); err != nil {
		t.Fatal(err)
	}
	if err := h.JoinTerminal(term.conn); err != nil {
		t.Fatal(err)
	}

	slow := h.Forward(host.conn, dataFrame("room", "host", 2))
	if len(slow) != 0 {
		t.Fatalf("slow=%v", slow)
	}
	select {
	case got := <-term.inbox:
		if got.Seq != 2 {
			t.Fatalf("seq=%d", got.Seq)
		}
	default:
		t.Fatal("terminal did not receive")
	}

	h.Forward(term.conn, dataFrame("room", "term", 3))
	select {
	case got := <-host.inbox:
		if got.Device != "term" {
			t.Fatalf("device=%s", got.Device)
		}
	default:
		t.Fatal("host did not receive")
	}
}

func TestHostTokenRules(t *testing.T) {
	h := New(DefaultLimits())
	first := newFake(frame.RoleHost, "room", "host1")
	second := newFake(frame.RoleHost, "room", "host2")
	impostor := newFake(frame.RoleHost, "room", "host3")

	if _, err := h.JoinHost(first.conn, token(1)); err != nil {
		t.Fatal(err)
	}
	evicted, err := h.JoinHost(second.conn, token(1))
	if err != nil || evicted != first.conn {
		t.Fatalf("same token: evicted=%v err=%v", evicted, err)
	}
	if _, err := h.JoinHost(impostor.conn, token(2)); err == nil || err.Code != "AUTH_FAILED" {
		t.Fatalf("different token: %v", err)
	}
	if !h.HasHost("room") {
		t.Fatal("host lost after rejected impostor")
	}
}

func TestReplacedHostLeaveDoesNotEvictSuccessor(t *testing.T) {
	h := New(DefaultLimits())
	first := newFake(frame.RoleHost, "room", "host1")
	second := newFake(frame.RoleHost, "room", "host2")
	_, _ = h.JoinHost(first.conn, token(1))
	_, _ = h.JoinHost(second.conn, token(1))
	h.Leave(first.conn)
	if !h.HasHost("room") {
		t.Fatal("successor evicted by old host's leave")
	}
}

func TestTerminalCreatedRoomAcceptsHost(t *testing.T) {
	h := New(DefaultLimits())
	term := newFake(frame.RoleTerminal, "room", "term")
	if err := h.JoinTerminal(term.conn); err != nil {
		t.Fatal(err)
	}
	host := newFake(frame.RoleHost, "room", "host")
	if _, err := h.JoinHost(host.conn, token(9)); err != nil {
		t.Fatal(err)
	}
	if !h.HasHost("room") {
		t.Fatal("host did not attach")
	}
}

func TestRoomFull(t *testing.T) {
	h := New(Limits{MaxTerminals: 2, EmptyRoomTTL: time.Hour})
	for i := 0; i < 2; i++ {
		c := newFake(frame.RoleTerminal, "room", "t")
		if err := h.JoinTerminal(c.conn); err != nil {
			t.Fatalf("join %d: %v", i, err)
		}
	}
	c := newFake(frame.RoleTerminal, "room", "t")
	if err := h.JoinTerminal(c.conn); err == nil || err.Code != "ROOM_FULL" {
		t.Fatalf("got %v", err)
	}
}

func TestForwardIgnoresNonMembers(t *testing.T) {
	h := New(DefaultLimits())
	host := newFake(frame.RoleHost, "room", "host")
	_, _ = h.JoinHost(host.conn, token(1))
	outsider := newFake(frame.RoleTerminal, "room", "x")
	if slow := h.Forward(outsider.conn, dataFrame("room", "x", 2)); slow != nil {
		t.Fatal("outsider forwarded")
	}
	if slow := h.Forward(host.conn, dataFrame("room", "host", 2)); len(slow) != 0 {
		t.Fatal("no terminals, nothing to do")
	}
}

func TestSlowPeerIsReported(t *testing.T) {
	h := New(DefaultLimits())
	host := newFake(frame.RoleHost, "room", "host")
	term := newFake(frame.RoleTerminal, "room", "term")
	_, _ = h.JoinHost(host.conn, token(1))
	_ = h.JoinTerminal(term.conn)
	term.block = true
	slow := h.Forward(host.conn, dataFrame("room", "host", 2))
	if len(slow) != 1 || slow[0] != term.conn {
		t.Fatalf("slow=%v", slow)
	}
}

func TestSweepDropsOnlyEmptyRooms(t *testing.T) {
	h := New(Limits{MaxTerminals: 8, EmptyRoomTTL: time.Hour})
	host := newFake(frame.RoleHost, "room-a", "host")
	term := newFake(frame.RoleTerminal, "room-b", "term")
	_, _ = h.JoinHost(host.conn, token(1))
	_ = h.JoinTerminal(term.conn)
	h.Leave(term.conn)

	h.Sweep(time.Now().Add(30 * time.Minute))
	if h.Rooms() != 2 {
		t.Fatalf("swept early: %d", h.Rooms())
	}
	h.Sweep(time.Now().Add(2 * time.Hour))
	if h.Rooms() != 1 {
		t.Fatalf("empty room survived: %d", h.Rooms())
	}
	if !h.HasHost("room-a") {
		t.Fatal("hosted room was swept")
	}
}
