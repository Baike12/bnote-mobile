package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"bnote-mobile/relay/internal/frame"
	"bnote-mobile/relay/internal/hub"
)

func startRelay(t *testing.T) *httptest.Server {
	t.Helper()
	s := newServer(hub.New(hub.DefaultLimits()), log.New(io.Discard, "", 0), true)
	ts := httptest.NewServer(s.handler())
	t.Cleanup(ts.Close)
	return ts
}

func dial(t *testing.T, ts *httptest.Server) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/ws", nil)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = c.CloseNow() })
	return c
}

func writeFrame(t *testing.T, c *websocket.Conn, f frame.Frame) {
	t.Helper()
	data, err := frame.Encode(f)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := c.Write(ctx, websocket.MessageText, data); err != nil {
		t.Fatalf("write: %v", err)
	}
}

func readFrame(t *testing.T, c *websocket.Conn) frame.Frame {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	typ, data, err := c.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if typ != websocket.MessageText {
		t.Fatalf("binary frame")
	}
	// Not frame.Decode: the relay only accepts client-to-relay types, while a
	// test also reads ready and error frames.
	var f frame.Frame
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatalf("decode: %v", err)
	}
	return f
}

func join(t *testing.T, ts *httptest.Server, role frame.Role, room, device string, token []byte) *websocket.Conn {
	t.Helper()
	c := dial(t, ts)
	hello := frame.Frame{V: 1, Type: frame.TypeHello, Room: room, Role: role, Device: device}
	if role == frame.RoleHost {
		hello.HostToken = token
	}
	writeFrame(t, c, hello)
	ready := readFrame(t, c)
	if ready.Type != frame.TypeReady || ready.Room != room || ready.Role != role {
		t.Fatalf("ready: %+v", ready)
	}
	return c
}

func token(b byte) []byte {
	out := make([]byte, 32)
	for i := range out {
		out[i] = b
	}
	return out
}

const room = "00112233445566778899aabbccddeeff"

func id(n int) string { return fmt.Sprintf("%032x", n) }

func data(device string, seq uint64, body []byte) frame.Frame {
	return frame.Frame{
		V: 1, Type: frame.TypeData, Room: room, Device: device, MsgID: id(99),
		Seq: seq, Chunk: 0, Chunks: 1, Total: len(body), Payload: body,
	}
}

func TestForwardsOpaquePayload(t *testing.T) {
	ts := startRelay(t)
	host := join(t, ts, frame.RoleHost, room, id(1), token(1))
	term := join(t, ts, frame.RoleTerminal, room, id(2), nil)

	body := []byte{0, 1, 2, 0xff, 0xfe} // not JSON: the relay must not care
	writeFrame(t, host, data(id(1), 2, body))
	got := readFrame(t, term)
	if got.Type != frame.TypeData || string(got.Payload) != string(body) || got.Seq != 2 {
		t.Fatalf("forwarded: %+v", got)
	}

	writeFrame(t, term, data(id(2), 2, []byte{9}))
	back := readFrame(t, host)
	if back.Device != id(2) || !bytes.Equal(back.Payload, []byte{9}) {
		t.Fatalf("reverse: %+v", back)
	}
}

func TestDifferentHostTokenRejected(t *testing.T) {
	ts := startRelay(t)
	_ = join(t, ts, frame.RoleHost, room, id(1), token(1))

	c := dial(t, ts)
	writeFrame(t, c, frame.Frame{V: 1, Type: frame.TypeHello, Room: room, Role: frame.RoleHost,
		Device: id(2), HostToken: token(2)})
	errFrame := readFrame(t, c)
	if errFrame.Type != frame.TypeError || errFrame.Code != "AUTH_FAILED" {
		t.Fatalf("got %+v", errFrame)
	}
	assertClosedWith(t, c, 4000)
}

func TestSameHostTokenReplaces(t *testing.T) {
	ts := startRelay(t)
	first := join(t, ts, frame.RoleHost, room, id(1), token(1))
	_ = join(t, ts, frame.RoleHost, room, id(2), token(1))

	errFrame := readFrame(t, first)
	if errFrame.Type != frame.TypeError || errFrame.Code != "REPLACED" {
		t.Fatalf("got %+v", errFrame)
	}
	assertClosedWith(t, first, 4007)
}

func TestRoomFull(t *testing.T) {
	ts := startRelay(t)
	_ = join(t, ts, frame.RoleHost, room, id(1), token(1))
	for i := 0; i < 8; i++ {
		_ = join(t, ts, frame.RoleTerminal, room, id(100+i), nil)
	}
	c := dial(t, ts)
	writeFrame(t, c, frame.Frame{V: 1, Type: frame.TypeHello, Room: room, Role: frame.RoleTerminal, Device: id(200)})
	f := readFrame(t, c)
	if f.Type != frame.TypeError || f.Code != "ROOM_FULL" {
		t.Fatalf("got %+v", f)
	}
	assertClosedWith(t, c, 4003)
}

func TestDataBeforeHelloRejected(t *testing.T) {
	ts := startRelay(t)
	c := dial(t, ts)
	writeFrame(t, c, data(id(1), 2, []byte{1, 2}))
	f := readFrame(t, c)
	if f.Type != frame.TypeError || f.Code != "BAD_FRAME" {
		t.Fatalf("got %+v", f)
	}
	assertClosedWith(t, c, 4001)
}

func TestOversizeMessageRejected(t *testing.T) {
	ts := startRelay(t)
	c := join(t, ts, frame.RoleTerminal, room, id(1), nil)
	writeFrame(t, c, frame.Frame{
		V: 1, Type: frame.TypeData, Room: room, Device: id(1), MsgID: id(9),
		Chunk: 0, Chunks: 128, Total: frame.MaxMessage + 1, Payload: make([]byte, frame.ChunkSize),
	})
	f := readFrame(t, c)
	if f.Type != frame.TypeError || f.Code != "OVERSIZE" {
		t.Fatalf("got %+v", f)
	}
	assertClosedWith(t, c, 4002)
}

func TestFrameRateLimited(t *testing.T) {
	ts := startRelay(t)
	c := join(t, ts, frame.RoleTerminal, room, id(1), nil)
	for i := 0; i < 300; i++ {
		writeFrame(t, c, frame.Frame{V: 1, Type: frame.TypePing})
	}
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_, raw, err := c.Read(ctx)
		cancel()
		if err != nil {
			if websocket.CloseStatus(err) == 4004 {
				return // the close code is the rate-limit signal; the error frame raced it
			}
			t.Fatalf("closed without RATE_LIMITED: %v", err)
		}
		f, ferr := frame.Decode(raw)
		if ferr != nil {
			continue
		}
		if f.Type == frame.TypeError {
			if f.Code != "RATE_LIMITED" {
				t.Fatalf("got %s", f.Code)
			}
			assertClosedWith(t, c, 4004)
			return
		}
	}
	t.Fatal("no error frame")
}

func TestHealth(t *testing.T) {
	ts := startRelay(t)
	resp, err := http.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != 200 || !strings.Contains(string(body), `"status":"ok"`) {
		t.Fatalf("%d %s", resp.StatusCode, body)
	}
}

func assertClosedWith(t *testing.T, c *websocket.Conn, want websocket.StatusCode) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for {
		_, _, err := c.Read(ctx)
		if err == nil {
			continue
		}
		if got := websocket.CloseStatus(err); got != want {
			t.Fatalf("close status %d, want %d (%v)", got, want, err)
		}
		return
	}
}
