// Command gen writes the protocol v2 golden vectors.
//
// It is the only writer of protocol/vectors/*.json. Both the Swift and the
// Rust test suites load the files this command produces; if a value here is
// changed without a protocol change, one side will fail, which is the point.
package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/curve25519"
	"golang.org/x/crypto/hkdf"
)

const chunkSize = 65536

type handshakeVector struct {
	Note         string `json:"note"`
	RemoteKey    string `json:"remoteKey"`
	Room         string `json:"room"`
	PSK          string `json:"psk"`
	DeviceID     string `json:"deviceId"`
	Name         string `json:"name"`
	PhoneEphPriv string `json:"phoneEphPriv"`
	PhoneEphPub  string `json:"phoneEphPub"`
	HostEphPriv  string `json:"hostEphPriv"`
	HostEphPub   string `json:"hostEphPub"`
	TH           string `json:"th"`
	SS           string `json:"ss"`
	PRK          string `json:"prk"`
	H2T          string `json:"h2t"`
	T2H          string `json:"t2h"`
	KAuth        string `json:"kAuth"`
	HostTag      string `json:"hostTag"`
	PhoneTag     string `json:"phoneTag"`
}

type aeadCase struct {
	Name       string `json:"name"`
	Key        string `json:"key"`
	Nonce      string `json:"nonce"`
	AAD        string `json:"aad"`
	Plaintext  string `json:"plaintextHex"`
	Sealed     string `json:"sealedHex"`
	Ciphertext string `json:"ciphertextHex"`
	Tag        string `json:"tagHex"`
}

type aeadFile struct {
	Note  string     `json:"note"`
	Cases []aeadCase `json:"cases"`
}

type fragmentCase struct {
	Total      int   `json:"total"`
	Chunks     int   `json:"chunks"`
	LastLength int   `json:"lastLength"`
	Offsets    []int `json:"offsets"`
}

type replayStep struct {
	Seq    uint64 `json:"seq"`
	Accept bool   `json:"accept"`
}

type replayFile struct {
	Note  string       `json:"note"`
	Steps []replayStep `json:"steps"`
}

type frameCase struct {
	Name string `json:"name"`
	JSON string `json:"json"`
}

type framesFile struct {
	Note   string      `json:"note"`
	Frames []frameCase `json:"frames"`
}

// presenceFrame is declared with non-omitempty fields so `present:false` is
// serialized; the relay must never drop it and neither may a client.
type presenceFrame struct {
	V       int    `json:"v"`
	Type    string `json:"type"`
	Present bool   `json:"present"`
	Epoch   uint64 `json:"epoch"`
}

type helloFrame struct {
	V         int    `json:"v"`
	Type      string `json:"type"`
	Room      string `json:"room"`
	Role      string `json:"role"`
	Device    string `json:"device"`
	HostToken string `json:"hostToken,omitempty"`
}

type readyFrame struct {
	V      int    `json:"v"`
	Type   string `json:"type"`
	Room   string `json:"room"`
	Role   string `json:"role"`
	Device string `json:"device"`
}

type dataFrame struct {
	V       int    `json:"v"`
	Type    string `json:"type"`
	Room    string `json:"room"`
	Role    string `json:"role"`
	Device  string `json:"device"`
	Seq     uint64 `json:"seq"`
	MsgID   string `json:"msgId"`
	Chunk   int    `json:"chunk"`
	Chunks  int    `json:"chunks"`
	Total   int    `json:"total"`
	Payload string `json:"payload"`
}

type errorFrame struct {
	V       int    `json:"v"`
	Type    string `json:"type"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

func main() {
	out := flag.String("out", "..", "output directory")
	flag.Parse()

	// Test-only values. They are fixed so the vectors are reproducible;
	// nothing here is used outside tests.
	remoteKey := mustHex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
	deviceID := mustHex("0123456789abcdef0123456789abcdef")
	phoneEphPriv := mustHex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
	hostEphPriv := mustHex("1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389")
	name := []byte("iPhone")

	room := hkdfLabel(remoteKey, "bnote-relay-v2", "room", 16)
	psk := hkdfLabel(remoteKey, "bnote-e2e-v2", "psk", 32)

	phoneEphPub := x25519Pub(phoneEphPriv)
	hostEphPub := x25519Pub(hostEphPriv)

	th := sha256.Sum256(concat(
		lp([]byte("v2")), lp([]byte("handshake")), lp(room),
		lp(deviceID), lp(name), lp(phoneEphPub), lp(hostEphPub),
	))
	ss := x25519(phoneEphPriv, hostEphPub)
	prk := hmacSHA256(pskSalt(), concat(psk, ss))
	h2t := hkdfExpand(prk, concat([]byte("bnote|v2|h2t"), th[:]))
	t2h := hkdfExpand(prk, concat([]byte("bnote|v2|t2h"), th[:]))
	kAuth := hkdfExpand(prk, concat([]byte("bnote|v2|auth"), th[:]))
	hostTag := hmacSHA256(kAuth, concat(lp([]byte("v2")), lp([]byte("host")), th[:]))
	phoneTag := hmacSHA256(kAuth, concat(lp([]byte("v2")), lp([]byte("phone")), th[:]))

	handshake := handshakeVector{
		Note: "Test-only values. All values are lowercase hex. lp(x)=uint32_be(len)||x.",
		RemoteKey: hex.EncodeToString(remoteKey), Room: hex.EncodeToString(room),
		PSK: hex.EncodeToString(psk), DeviceID: hex.EncodeToString(deviceID), Name: string(name),
		PhoneEphPriv: hex.EncodeToString(phoneEphPriv), PhoneEphPub: hex.EncodeToString(phoneEphPub),
		HostEphPriv: hex.EncodeToString(hostEphPriv), HostEphPub: hex.EncodeToString(hostEphPub),
		TH: hex.EncodeToString(th[:]), SS: hex.EncodeToString(ss), PRK: hex.EncodeToString(prk),
		H2T: hex.EncodeToString(h2t), T2H: hex.EncodeToString(t2h), KAuth: hex.EncodeToString(kAuth),
		HostTag: hex.EncodeToString(hostTag), PhoneTag: hex.EncodeToString(phoneTag),
	}

	roomHex := hex.EncodeToString(room)
	deviceHex := hex.EncodeToString(deviceID)
	hostToken := bytes.Repeat([]byte{0x2a}, 32)

	aead := aeadFile{
		Note: "ChaCha20-Poly1305. sealedHex is nonce||ciphertext||tag, the bytes that are fragmented.",
		Cases: []aeadCase{
			aeadVector("text-delta", h2t, roomHex, "host", 2, []byte(`{"t":"evt","name":"agent.event","data":{"sessionId":"0123456789abcdef0123456789abcdef","eventSeq":1,"event":{"type":"text_delta","text":"你好"}}}`), "c0ffee000102030405060708"),
			aeadVector("rpc", t2h, roomHex, "terminal", 2, []byte(`{"t":"rpc","id":"00112233445566778899aabbccddeeff","method":"sessions.send","params":{"liveId":"fedcba98765432100123456789abcdef","text":"hi","clientId":"11112222333344445555666677778888"}}`), "0badf00d0e0f101112131415"),
			aeadVector("empty-json-object", h2t, roomHex, "host", 7, []byte(`{}`), "deadbeefcafebabe00000001"),
		},
	}

	fragments := []fragmentCase{}
	for _, n := range []int{1, 65535, 65536, 65537, 131072, 196608, 8388608} {
		chunks := (n + chunkSize - 1) / chunkSize
		offsets := make([]int, chunks)
		for i := range offsets {
			offsets[i] = i * chunkSize
		}
		fragments = append(fragments, fragmentCase{
			Total: n, Chunks: chunks, LastLength: n - chunkSize*(chunks-1), Offsets: offsets,
		})
	}

	seqs := []uint64{1, 3, 2, 2, 1, 0, 66, 2, 3, 3, 67, 130, 67, 68, 129, 130, 131}
	replay := replayFile{
		Note:  "Fresh window (max=0, bitmap=0). Apply in order; reject means the frame must be discarded.",
		Steps: []replayStep{},
	}
	var win replayWindow
	for _, seq := range seqs {
		replay.Steps = append(replay.Steps, replayStep{seq, win.accept(seq)})
	}

	frames := framesFile{
		Note: "Each json is one WebSocket text frame. Decoders must accept every entry; encoders must emit present:false for the offline presence frame.",
		Frames: []frameCase{
			jsonFrame("hello-terminal", helloFrame{V: 2, Type: "hello", Room: roomHex, Role: "terminal", Device: deviceHex}),
			jsonFrame("hello-host", helloFrame{V: 2, Type: "hello", Room: roomHex, Role: "host", Device: deviceHex, HostToken: base64.StdEncoding.EncodeToString(hostToken)}),
			jsonFrame("ready-terminal", readyFrame{V: 2, Type: "ready", Room: roomHex, Role: "terminal", Device: deviceHex}),
			jsonFrame("presence-online", presenceFrame{V: 2, Type: "presence", Present: true, Epoch: 3}),
			jsonFrame("presence-offline", presenceFrame{V: 2, Type: "presence", Present: false, Epoch: 3}),
			jsonFrame("data-terminal", dataFrame{
				V: 2, Type: "data", Room: roomHex, Role: "terminal", Device: deviceHex,
				Seq: 2, MsgID: "00112233445566778899aabbccddeeff",
				Chunk: 0, Chunks: 1, Total: 3, Payload: base64.StdEncoding.EncodeToString([]byte{1, 2, 3}),
			}),
			jsonFrame("error-auth-failed", errorFrame{V: 2, Type: "error", Code: "AUTH_FAILED", Message: "host token mismatch"}),
		},
	}

	files := map[string]any{
		"handshake.json": handshake,
		"aead.json":      aead,
		"fragment.json": struct {
			Note  string         `json:"note"`
			Chunk int            `json:"chunkSize"`
			Cases []fragmentCase `json:"cases"`
		}{"chunkSize is fixed; a message must never be split on another boundary.", chunkSize, fragments},
		"replay.json": replay,
		"frames.json": frames,
	}

	sums := map[string]string{}
	names := make([]string, 0, len(files))
	for name := range files {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		data, err := json.MarshalIndent(files[name], "", "  ")
		if err != nil {
			fail("marshal %s: %v", name, err)
		}
		data = append(data, '\n')
		path := filepath.Join(*out, name)
		if err := os.WriteFile(path, data, 0o644); err != nil {
			fail("write %s: %v", path, err)
		}
		sum := sha256.Sum256(data)
		sums[name] = hex.EncodeToString(sum[:])
	}

	manifest := struct {
		Version int               `json:"version"`
		Files   map[string]string `json:"files"`
	}{2, sums}
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		fail("marshal manifest: %v", err)
	}
	data = append(data, '\n')
	if err := os.WriteFile(filepath.Join(*out, "manifest.json"), data, 0o644); err != nil {
		fail("write manifest: %v", err)
	}
	fmt.Printf("wrote %d vectors + manifest to %s\n", len(names), *out)
	for _, name := range names {
		fmt.Printf("  %-14s %s\n", name, sums[name])
	}
}

func jsonFrame(name string, v any) frameCase {
	data, err := json.Marshal(v)
	if err != nil {
		fail("marshal frame %s: %v", name, err)
	}
	return frameCase{Name: name, JSON: string(data)}
}

type replayWindow struct {
	max  uint64
	bits uint64
}

func (w *replayWindow) accept(seq uint64) bool {
	if seq == 0 {
		return false
	}
	if seq > w.max {
		shift := seq - w.max
		if shift >= 64 {
			w.bits = 1
		} else {
			w.bits = (w.bits << shift) | 1
		}
		w.max = seq
		return true
	}
	diff := w.max - seq
	if diff >= 64 {
		return false
	}
	bit := uint64(1) << diff
	if w.bits&bit != 0 {
		return false
	}
	w.bits |= bit
	return true
}

func aeadVector(name string, key []byte, room, sender string, seq uint64, plaintext []byte, nonceHex string) aeadCase {
	nonce := mustHex(nonceHex)
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		fail("aead: %v", err)
	}
	aad := fmt.Sprintf("bnote|v2|%s|%s|%d", room, sender, seq)
	sealed := aead.Seal(nil, nonce, plaintext, []byte(aad))
	ct, tag := sealed[:len(sealed)-16], sealed[len(sealed)-16:]
	return aeadCase{
		Name: name, Key: hex.EncodeToString(key), Nonce: nonceHex, AAD: aad,
		Plaintext:  hex.EncodeToString(plaintext),
		Sealed:     hex.EncodeToString(concat(nonce, sealed)),
		Ciphertext: hex.EncodeToString(ct),
		Tag:        hex.EncodeToString(tag),
	}
}

func pskSalt() []byte { return []byte("bnote-e2e-v2") }

// hkdfLabel is HKDF-SHA256(salt, ikm, info, L) as defined in protocol/v2.md
// §6.2: the salt is the ASCII label, the info is the field name.
func hkdfLabel(ikm []byte, salt, info string, length int) []byte {
	out := make([]byte, length)
	r := hkdf.New(sha256.New, ikm, []byte(salt), []byte(info))
	if _, err := io.ReadFull(r, out); err != nil {
		fail("hkdf %q: %v", info, err)
	}
	return out
}

func hkdfExpand(prk, info []byte) []byte {
	out := make([]byte, 32)
	r := hkdf.Expand(sha256.New, prk, info)
	if _, err := io.ReadFull(r, out); err != nil {
		fail("hkdf expand: %v", err)
	}
	return out
}

func hmacSHA256(key, msg []byte) []byte {
	h := hmac.New(sha256.New, key)
	h.Write(msg)
	return h.Sum(nil)
}

func x25519(priv, pub []byte) []byte {
	out, err := curve25519.X25519(priv, pub)
	if err != nil {
		fail("x25519: %v", err)
	}
	return out
}

func x25519Pub(priv []byte) []byte {
	return x25519(priv, curve25519.Basepoint)
}

func lp(b []byte) []byte {
	var n [4]byte
	binary.BigEndian.PutUint32(n[:], uint32(len(b)))
	return concat(n[:], b)
}

func concat(parts ...[]byte) []byte {
	var buf bytes.Buffer
	for _, p := range parts {
		buf.Write(p)
	}
	return buf.Bytes()
}

func mustHex(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		fail("hex %q: %v", s, err)
	}
	return b
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "gen: "+format+"\n", args...)
	os.Exit(1)
}
