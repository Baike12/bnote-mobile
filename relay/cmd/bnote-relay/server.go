package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"log"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"bnote-mobile/relay/internal/frame"
	"bnote-mobile/relay/internal/hub"
	"bnote-mobile/relay/internal/limit"
)

const (
	helloTimeout   = 10 * time.Second
	handshakeGrace = 60 * time.Second
	pingEvery      = 20 * time.Second
	pongTimeout    = 30 * time.Second
	maxPerIP       = 16
	sendQueue      = 64
)

type server struct {
	hub        *hub.Hub
	ip         *limit.IPCount
	log        *log.Logger
	trustProxy bool
}

func newServer(h *hub.Hub, logger *log.Logger, trustProxy bool) *server {
	return &server{hub: h, ip: limit.NewIPCount(), log: logger, trustProxy: trustProxy}
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.health)
	mux.HandleFunc("/ws", s.websocket)
	return mux
}

func (s *server) health(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"status": "ok",
		"rooms":  s.hub.Rooms(),
	})
}

func (s *server) websocket(w http.ResponseWriter, r *http.Request) {
	ip := s.clientIP(r)
	if !s.ip.Acquire(ip, maxPerIP) {
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer s.ip.Release(ip)

	ws, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(frame.MaxFrame)

	hello, ferr := readHello(ws)
	if ferr != nil {
		s.failAndClose(ws, ferr.Code, ferr.Message)
		return
	}
	role, room, device, ferr := frame.ValidateHello(hello)
	if ferr != nil {
		s.failAndClose(ws, ferr.Code, ferr.Message)
		return
	}

	p := newPeer(ws, role, room, device)
	defer s.hub.Leave(p.conn)

	var evicted *hub.Conn
	if role == frame.RoleHost {
		hash := sha256.Sum256(hello.HostToken)
		evicted, ferr = s.hub.JoinHost(p.conn, hash)
	} else {
		ferr = s.hub.JoinTerminal(p.conn)
	}
	if ferr != nil {
		s.failAndClose(ws, ferr.Code, ferr.Message)
		return
	}
	if evicted != nil {
		// Same host token: the Mac reconnected and replaces its old socket.
		evicted.Close("REPLACED")
	}
	s.log.Printf("connected role=%s device=%s ip=%s", role, device, ip)

	ready, _ := frame.Encode(frame.ReadyFrame(room, role, device))
	wctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	err = ws.Write(wctx, websocket.MessageText, ready)
	cancel()
	if err != nil {
		return
	}

	go p.writeLoop()
	go p.heartbeat()

	p.readLoop(s)
	p.hangup()
	p.stop(2 * time.Second)
}

func (s *server) failAndClose(ws *websocket.Conn, code, message string) {
	data, _ := frame.Encode(frame.ErrorFrame(code, message))
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = ws.Write(ctx, websocket.MessageText, data)
	_ = ws.Close(websocket.StatusCode(frame.CloseCode(code)), code)
}

func (s *server) clientIP(r *http.Request) string {
	if s.trustProxy {
		if ip := r.Header.Get("X-Real-IP"); ip != "" {
			return ip
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func (s *server) sweepLoop(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			s.hub.Sweep(now)
		}
	}
}

func readHello(ws *websocket.Conn) (frame.Frame, *frame.Error) {
	ctx, cancel := context.WithTimeout(context.Background(), helloTimeout)
	defer cancel()
	typ, data, err := ws.Read(ctx)
	if err != nil {
		return frame.Frame{}, &frame.Error{Code: "BAD_FRAME", Message: "no hello"}
	}
	if typ != websocket.MessageText {
		return frame.Frame{}, &frame.Error{Code: "BAD_FRAME", Message: "binary frame"}
	}
	f, ferr := frame.Decode(data)
	if ferr != nil {
		return frame.Frame{}, ferr
	}
	if f.Type != frame.TypeHello {
		return frame.Frame{}, &frame.Error{Code: "BAD_FRAME", Message: "first frame must be hello"}
	}
	return f, nil
}

type closeReq struct {
	code    string
	message string
}

type peer struct {
	ws       *websocket.Conn
	conn     *hub.Conn
	room     string
	role     frame.Role
	device   string
	send     chan frame.Frame
	closeReq chan closeReq
	ctx      context.Context
	cancel   context.CancelFunc
	done     chan struct{}
	once     sync.Once
	lastPong atomic.Int64
	limiter  *limit.Bucket
	deadline atomic.Int64 // handshake deadline in unix nanos; 0 = none
}

func newPeer(ws *websocket.Conn, role frame.Role, room, device string) *peer {
	ctx, cancel := context.WithCancel(context.Background())
	p := &peer{
		ws:       ws,
		room:     room,
		role:     role,
		device:   device,
		send:     make(chan frame.Frame, sendQueue),
		closeReq: make(chan closeReq, 1),
		ctx:      ctx,
		cancel:   cancel,
		done:     make(chan struct{}),
		limiter:  limit.NewBucket(128, 256, time.Now()),
	}
	p.lastPong.Store(time.Now().UnixNano())
	if role == frame.RoleTerminal {
		// The Mac may sit connected for hours waiting for a phone; only a
		// terminal must complete pairing quickly.
		p.deadline.Store(time.Now().Add(handshakeGrace).UnixNano())
	}
	p.conn = &hub.Conn{
		Role:   role,
		Room:   room,
		Device: device,
		Send:   p.enqueue,
		Close:  func(code string) { p.fail(code, "") },
	}
	return p
}

func (p *peer) enqueue(f frame.Frame) bool {
	select {
	case p.send <- f:
		return true
	default:
		return false
	}
}

// fail asks the writer goroutine to send an error frame and close. The first
// request wins; later ones are ignored.
func (p *peer) fail(code, message string) {
	p.once.Do(func() {
		select {
		case p.closeReq <- closeReq{code: code, message: message}:
		default:
		}
	})
}

func (p *peer) hangup() {
	p.once.Do(func() {
		select {
		case p.closeReq <- closeReq{}:
		default:
		}
	})
}

func (p *peer) writeLoop() {
	defer close(p.done)
	for {
		select {
		case <-p.ctx.Done():
			return
		case req := <-p.closeReq:
			if req.code != "" {
				data, _ := frame.Encode(frame.ErrorFrame(req.code, req.message))
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				_ = p.ws.Write(ctx, websocket.MessageText, data)
				cancel()
				_ = p.ws.Close(websocket.StatusCode(frame.CloseCode(req.code)), req.code)
			} else {
				_ = p.ws.Close(websocket.StatusNormalClosure, "")
			}
			p.cancel()
			return
		case f := <-p.send:
			data, err := frame.Encode(f)
			if err != nil {
				continue
			}
			ctx, cancel := context.WithTimeout(p.ctx, 10*time.Second)
			err = p.ws.Write(ctx, websocket.MessageText, data)
			cancel()
			if err != nil {
				p.cancel()
				return
			}
		}
	}
}

func (p *peer) heartbeat() {
	ping := time.NewTicker(pingEvery)
	defer ping.Stop()
	watch := time.NewTicker(time.Second)
	defer watch.Stop()
	for {
		select {
		case <-p.ctx.Done():
			return
		case <-ping.C:
			if !p.enqueue(frame.Frame{V: frame.Version, Type: frame.TypePing}) {
				p.fail("PEER_SLOW", "outbound queue full")
				return
			}
		case <-watch.C:
			if time.Since(time.Unix(0, p.lastPong.Load())) > pongTimeout {
				p.hangup()
				return
			}
			if d := p.deadline.Load(); d != 0 && time.Now().UnixNano() > d {
				p.hangup()
				return
			}
		}
	}
}

func (p *peer) readLoop(s *server) {
	// The handshake deadline only applies until the E2E layer is up; the relay
	// cannot see that, so it extends the deadline on every data frame once the
	// peer has started talking. A silent peer is still dropped after 60 s.
	for {
		typ, data, err := p.ws.Read(p.ctx)
		if err != nil {
			return
		}
		if typ != websocket.MessageText {
			p.fail("BAD_FRAME", "binary frame")
			return
		}
		if !p.limiter.Allow(time.Now()) {
			p.fail("RATE_LIMITED", "frame rate exceeded")
			return
		}
		f, ferr := frame.Decode(data)
		if ferr != nil {
			p.fail(ferr.Code, ferr.Message)
			return
		}
		switch f.Type {
		case frame.TypePong:
			p.lastPong.Store(time.Now().UnixNano())
		case frame.TypePing:
			p.enqueue(frame.Frame{V: frame.Version, Type: frame.TypePong})
		case frame.TypeData:
			if verr := frame.ValidateData(f, p.room, p.device); verr != nil {
				p.fail(verr.Code, verr.Message)
				return
			}
			p.deadline.Store(0)
			for _, slow := range s.hub.Forward(p.conn, f) {
				slow.Close("PEER_SLOW")
			}
		case frame.TypeHello:
			p.fail("BAD_FRAME", "duplicate hello")
			return
		}
	}
}

// stop gives the writer up to d to flush the close frame after the reader
// stops, then tears the connection down.
func (p *peer) stop(d time.Duration) {
	select {
	case <-p.done:
	case <-time.After(d):
	}
	p.cancel()
	_ = p.ws.CloseNow()
}
