// Command gen writes the protocol v1 golden vectors.
//
// It is the only writer of protocol/vectors/*.json. Both the Swift and the
// Rust test suites load the files this command produces; if a value here is
// changed without a protocol change, one side will fail, which is the point.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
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

type pairVector struct {
	Room         string `json:"room"`
	DeviceID     string `json:"deviceId"`
	MacEdSeed    string `json:"macEdSeed"`
	MacEdPub     string `json:"macEdPub"`
	MacXPriv     string `json:"macXPriv"`
	MacXPub      string `json:"macXPub"`
	PhoneEphPriv string `json:"phoneEphPriv"`
	PhoneEphPub  string `json:"phoneEphPub"`
	MacEphPriv   string `json:"macEphPriv"`
	MacEphPub    string `json:"macEphPub"`
	Code         string `json:"code"`
	TH           string `json:"th"`
	SS           string `json:"ss"`
	Master       string `json:"master"`
	H2T          string `json:"h2t"`
	T2H          string `json:"t2h"`
	Proof        string `json:"proof"`
	Sig          string `json:"sig"`
}

type authVector struct {
	Room            string `json:"room"`
	DeviceID        string `json:"deviceId"`
	MacEdPub        string `json:"macEdPub"`
	MacXPub         string `json:"macXPub"`
	PhoneStaticPriv string `json:"phoneStaticPriv"`
	PhoneStaticPub  string `json:"phoneStaticPub"`
	PhoneEphPriv    string `json:"phoneEphPriv"`
	PhoneEphPub     string `json:"phoneEphPub"`
	MacEphPriv      string `json:"macEphPriv"`
	MacEphPub       string `json:"macEphPub"`
	TH              string `json:"th"`
	SS              string `json:"ss"`
	Master          string `json:"master"`
	H2T             string `json:"h2t"`
	T2H             string `json:"t2h"`
	Sig             string `json:"sig"`
}

type e2eFile struct {
	Note string     `json:"note"`
	Pair pairVector `json:"pair"`
	Auth authVector `json:"auth"`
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

type tlsPinFile struct {
	Note       string `json:"note"`
	Host       string `json:"host"`
	SPKISHA256 string `json:"spkiSha256Base64"`
	CertSHA256 string `json:"certSha256Base64"`
	NotBefore  string `json:"notBefore"`
	NotAfter   string `json:"notAfter"`
	Subject    string `json:"subject"`
	SAN        string `json:"san"`
}

func main() {
	out := flag.String("out", "..", "output directory")
	flag.Parse()

	// Test-only keys. They are fixed so the vectors are reproducible; nothing
	// here is used outside tests.
	macEdSeed := mustHex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
	macEd := ed25519.NewKeyFromSeed(macEdSeed)
	macEdPub := macEd.Public().(ed25519.PublicKey)

	macXPriv := mustHex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
	phoneEphPriv := mustHex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
	macEphPriv := mustHex("1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389")
	phoneStaticPriv := mustHex("a8ae6e5c8b1f3e0a3f4b3d2c1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f")

	room := "00112233445566778899aabbccddeeff"
	deviceID := "0123456789abcdef0123456789abcdef"
	code := mustHex("b1946ac92492d2347c6235b4d2611184")

	macXPub := x25519Pub(macXPriv)
	phoneEphPub := x25519Pub(phoneEphPriv)
	macEphPub := x25519Pub(macEphPriv)
	phoneStaticPub := x25519Pub(phoneStaticPriv)

	thPair := sha256.Sum256(concat(
		lp([]byte("v1")), lp([]byte("pair")), lp([]byte(room)),
		lp([]byte(deviceID)), lp(macEdPub), lp(macXPub),
		lp(phoneEphPub), lp(macEphPub),
	))
	ssPair := x25519(phoneEphPriv, macEphPub)
	pairMaster, pairH2T, pairT2H := schedule(ssPair, thPair[:])
	proof := hmacSHA256(code, thPair[:])
	sigPair := ed25519.Sign(macEd, thPair[:])

	thAuth := sha256.Sum256(concat(
		lp([]byte("v1")), lp([]byte("auth")), lp([]byte(room)),
		lp([]byte(deviceID)), lp(macEdPub), lp(macXPub),
		lp(phoneStaticPub), lp(phoneEphPub), lp(macEphPub),
	))
	ssAuth := concat(x25519(phoneEphPriv, macXPub), x25519(phoneStaticPriv, macEphPub))
	authMaster, authH2T, authT2H := schedule(ssAuth, thAuth[:])
	sigAuth := ed25519.Sign(macEd, thAuth[:])

	e2e := e2eFile{
		Note: "Test-only keys. All values are lowercase hex. lp(x)=uint32_be(len)||x.",
		Pair: pairVector{
			Room: room, DeviceID: deviceID,
			MacEdSeed: hex.EncodeToString(macEdSeed), MacEdPub: hex.EncodeToString(macEdPub),
			MacXPriv: hex.EncodeToString(macXPriv), MacXPub: hex.EncodeToString(macXPub),
			PhoneEphPriv: hex.EncodeToString(phoneEphPriv), PhoneEphPub: hex.EncodeToString(phoneEphPub),
			MacEphPriv: hex.EncodeToString(macEphPriv), MacEphPub: hex.EncodeToString(macEphPub),
			Code: hex.EncodeToString(code),
			TH:   hex.EncodeToString(thPair[:]), SS: hex.EncodeToString(ssPair),
			Master: hex.EncodeToString(pairMaster), H2T: hex.EncodeToString(pairH2T), T2H: hex.EncodeToString(pairT2H),
			Proof: hex.EncodeToString(proof), Sig: hex.EncodeToString(sigPair),
		},
		Auth: authVector{
			Room: room, DeviceID: deviceID,
			MacEdPub: hex.EncodeToString(macEdPub), MacXPub: hex.EncodeToString(macXPub),
			PhoneStaticPriv: hex.EncodeToString(phoneStaticPriv), PhoneStaticPub: hex.EncodeToString(phoneStaticPub),
			PhoneEphPriv: hex.EncodeToString(phoneEphPriv), PhoneEphPub: hex.EncodeToString(phoneEphPub),
			MacEphPriv: hex.EncodeToString(macEphPriv), MacEphPub: hex.EncodeToString(macEphPub),
			TH: hex.EncodeToString(thAuth[:]), SS: hex.EncodeToString(ssAuth),
			Master: hex.EncodeToString(authMaster), H2T: hex.EncodeToString(authH2T), T2H: hex.EncodeToString(authT2H),
			Sig: hex.EncodeToString(sigAuth),
		},
	}

	aead := aeadFile{
		Note: "ChaCha20-Poly1305. sealedHex is nonce||ciphertext||tag, the bytes that are fragmented.",
		Cases: []aeadCase{
			aeadVector("text-delta", pairH2T, "host", 2, []byte(`{"t":"evt","name":"agent.event","data":{"sessionId":"0123456789abcdef0123456789abcdef","eventSeq":1,"event":{"type":"text_delta","text":"你好"}}}`), "c0ffee000102030405060708"),
			aeadVector("rpc", pairT2H, "terminal", 2, []byte(`{"t":"rpc","id":"00112233445566778899aabbccddeeff","method":"sessions.send","params":{"liveId":"fedcba98765432100123456789abcdef","text":"hi","clientId":"11112222333344445555666677778888"}}`), "0badf00d0e0f101112131415"),
			aeadVector("empty-json-object", authH2T, "host", 7, []byte(`{}`), "deadbeefcafebabe00000001"),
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

	tlsPin := tlsPinFile{
		Note:       "Leaf certificate currently served on 443 by the VPS. Regenerate with scripts/pin-cert.sh after rotation.",
		Host:       "101.96.243.197",
		SPKISHA256: "2648Yf8zvduIfHI6XtUPuaonp5tsE9cympnKVptI2h8=",
		CertSHA256: "gk1CHYKxrWYDDp5OnFTabWOPHwtqVHjFWxXCyUzTytU=",
		NotBefore:  "2026-09-23T16:17:40Z",
		NotAfter:   "2027-10-25T16:17:40Z",
		Subject:    "CN=101.96.243.197, O=LexQA",
		SAN:        "IP:101.96.243.197, IP:127.0.0.1, DNS:localhost",
	}

	files := map[string]any{
		"e2e.json":  e2e,
		"aead.json": aead,
		"fragment.json": struct {
			Note  string         `json:"note"`
			Chunk int            `json:"chunkSize"`
			Cases []fragmentCase `json:"cases"`
		}{"chunkSize is fixed; a message must never be split on another boundary.", chunkSize, fragments},
		"replay.json":  replay,
		"tls-pin.json": tlsPin,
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
	}{1, sums}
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

func aeadVector(name string, key []byte, sender string, seq uint64, plaintext []byte, nonceHex string) aeadCase {
	nonce := mustHex(nonceHex)
	aead, err := chacha20poly1305.New(key)
	if err != nil {
		fail("aead: %v", err)
	}
	aad := fmt.Sprintf("bnote|v1|%s|%s|%d", "00112233445566778899aabbccddeeff", sender, seq)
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

func schedule(ss, th []byte) (master, h2t, t2h []byte) {
	// protocol/v1.md §5.5: salt is the fixed label, info is the transcript hash.
	reader := hkdf.New(sha256.New, ss, []byte("bnote-e2e-v1"), th)
	master = make([]byte, 32)
	if _, err := io.ReadFull(reader, master); err != nil {
		fail("hkdf master: %v", err)
	}
	h2t = hkdfExpand(master, []byte("bnote|v1|h2t"))
	t2h = hkdfExpand(master, []byte("bnote|v1|t2h"))
	return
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
