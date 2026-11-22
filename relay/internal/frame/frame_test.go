package frame

import (
	"bytes"
	"strings"
	"testing"
)

func TestDecodeRejectsUnknownVersionAndType(t *testing.T) {
	if _, err := Decode([]byte(`{"v":2,"type":"hello"}`)); err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("version: got %v", err)
	}
	if _, err := Decode([]byte(`{"v":1,"type":"ready"}`)); err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("type: got %v", err)
	}
	if _, err := Decode([]byte(`not json`)); err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("json: got %v", err)
	}
}

func TestValidateHello(t *testing.T) {
	room := strings.Repeat("a", 32)
	device := strings.Repeat("b", 32)
	token := bytes.Repeat([]byte{7}, 32)

	role, gotRoom, gotDevice, err := ValidateHello(Frame{
		V: 1, Type: TypeHello, Room: room, Role: RoleHost, Device: device, HostToken: token,
	})
	if err != nil || role != RoleHost || gotRoom != room || gotDevice != device {
		t.Fatalf("host: %v %v %v %v", role, gotRoom, gotDevice, err)
	}

	_, _, _, err = ValidateHello(Frame{
		V: 1, Type: TypeHello, Room: room, Role: RoleHost, Device: device,
	})
	if err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("host without token: %v", err)
	}

	_, _, _, err = ValidateHello(Frame{
		V: 1, Type: TypeHello, Room: room, Role: RoleTerminal, Device: device, HostToken: token,
	})
	if err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("terminal with token: %v", err)
	}

	_, _, _, err = ValidateHello(Frame{
		V: 1, Type: TypeHello, Room: "ABC", Role: RoleTerminal, Device: device,
	})
	if err == nil || err.Code != "BAD_FRAME" {
		t.Fatalf("short room: %v", err)
	}

	_, _, _, err = ValidateHello(Frame{
		V: 1, Type: TypeHello, Room: strings.Repeat("A", 32), Role: RoleTerminal, Device: device,
	})
	if err == nil {
		t.Fatal("uppercase room accepted")
	}
}

func TestValidateData(t *testing.T) {
	room := strings.Repeat("a", 32)
	device := strings.Repeat("b", 32)
	msg := strings.Repeat("c", 32)

	ok := Frame{V: 1, Type: TypeData, Room: room, Device: device, MsgID: msg,
		Seq: 2, Chunk: 0, Chunks: 1, Total: 3, Payload: []byte{1, 2, 3}}
	if err := ValidateData(ok, room, device); err != nil {
		t.Fatalf("valid: %v", err)
	}

	bad := ok
	bad.Payload = []byte{1, 2}
	if err := ValidateData(bad, room, device); err == nil {
		t.Fatal("short payload accepted")
	}

	bad = ok
	bad.Total = 1
	bad.Chunks = 2
	bad.Payload = []byte{1}
	if err := ValidateData(bad, room, device); err == nil {
		t.Fatal("bad chunks accepted")
	}

	bad = ok
	bad.Total = MaxMessage + 1
	if err := ValidateData(bad, room, device); err == nil || err.Code != "OVERSIZE" {
		t.Fatalf("oversize: %v", err)
	}

	bad = ok
	bad.MsgID = "XYZ"
	if err := ValidateData(bad, room, device); err == nil {
		t.Fatal("bad msgId accepted")
	}
}

func TestChunkMath(t *testing.T) {
	room := strings.Repeat("a", 32)
	device := strings.Repeat("b", 32)
	msg := strings.Repeat("c", 32)

	for _, total := range []int{1, ChunkSize - 1, ChunkSize, ChunkSize + 1, 2 * ChunkSize} {
		chunks := (total + ChunkSize - 1) / ChunkSize
		last := total - ChunkSize*(chunks-1)
		for i := 0; i < chunks; i++ {
			n := ChunkSize
			if i == chunks-1 {
				n = last
			}
			f := Frame{V: 1, Type: TypeData, Room: room, Device: device, MsgID: msg,
				Chunk: i, Chunks: chunks, Total: total, Payload: make([]byte, n)}
			if err := ValidateData(f, room, device); err != nil {
				t.Fatalf("total=%d chunk=%d/%d: %v", total, i, chunks, err)
			}
		}
	}
}

func TestEncodeUsesStandardBase64(t *testing.T) {
	data, err := Encode(Frame{V: 1, Type: TypeData, Payload: []byte{0xfb, 0xff}})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(data, []byte(`"payload":"+/8="`)) {
		t.Fatalf("payload encoding: %s", data)
	}
}

func TestCloseCode(t *testing.T) {
	cases := map[string]int{
		"AUTH_FAILED": 4000, "BAD_FRAME": 4001, "OVERSIZE": 4002,
		"ROOM_FULL": 4003, "RATE_LIMITED": 4004, "PEER_SLOW": 4006,
		"REPLACED": 4007, "INTERNAL": 4005, "unknown": 4005,
	}
	for code, want := range cases {
		if got := CloseCode(code); got != want {
			t.Fatalf("%s: got %d want %d", code, got, want)
		}
	}
}
