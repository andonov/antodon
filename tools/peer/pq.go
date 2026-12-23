package main

// The post-quantum layer on the agent's channels (AGENT_PEER_PROTOCOL.md §8.2,
// version 2.2). DTLS's key exchange is classical: a recording of today's
// traffic could be broken later by a quantum computer. So, on top of it, the
// phone and the agent exchange an ML-KEM-768 secret and seal every later frame
// with AES-256-GCM:
//   phone -> agent  {"type":"pq.hello","ek":"<base64 encapsulation key>"}
//   agent -> phone  {"type":"pq.ct","ct":"<base64 ciphertext>"}       (plain)
// One key per direction and channel:
//   HKDF-SHA256(ikm = the shared secret, salt = the pairing secret K,
//               info = "apm-agent-pq|" + link + "|" + phone fp + "|" + agent fp + "|" + direction + "|" + channel)
// Every later frame is {"type":"pq","n":<counter>,"c":"<base64>"}: the frame's
// JSON sealed, nonce = 4 zero bytes + the counter (8 bytes, big-endian), one
// counter per key from 0. A frame out of order, repeated or altered is refused,
// and so is a plain frame once the layer is on. The reference is the
// Messenger's agentpq.js.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/mlkem"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"sync"
)

// pqKeys: the sealing and opening keys of one channel, with their counters.
type pqKeys struct {
	mu        sync.Mutex
	out, in   cipher.AEAD
	sent, nxt uint64
}

// pqAnswer: the agent's side of pq.hello. It returns the pq.ct frame and the
// keys of both channels.
func pqAnswer(ekB64 string, k []byte, link, phoneFp, agentFp string) (map[string]any, map[string]*pqKeys, error) {
	ekb, err := base64.StdEncoding.DecodeString(ekB64)
	if err != nil {
		return nil, nil, err
	}
	ek, err := mlkem.NewEncapsulationKey768(ekb)
	if err != nil {
		return nil, nil, err
	}
	shared, ct := ek.Encapsulate()
	keys := map[string]*pqKeys{}
	for _, ch := range []string{"agent", "audio"} {
		ks, err := pqChannelKeys(shared, k, link, phoneFp, agentFp, "agent", ch)
		if err != nil {
			return nil, nil, err
		}
		keys[ch] = ks
	}
	return map[string]any{"type": "pq.ct", "ct": base64.StdEncoding.EncodeToString(ct)}, keys, nil
}

// pqChannelKeys: the keys of one channel, for side me ("phone" or "agent").
func pqChannelKeys(shared, k []byte, link, phoneFp, agentFp, me, channel string) (*pqKeys, error) {
	base := "apm-agent-pq|" + link + "|" + phoneFp + "|" + agentFp + "|"
	out, in := "agent>phone", "phone>agent"
	if me == "phone" {
		out, in = in, out
	}
	ko, err := pqAEAD(shared, k, base+out+"|"+channel)
	if err != nil {
		return nil, err
	}
	ki, err := pqAEAD(shared, k, base+in+"|"+channel)
	if err != nil {
		return nil, err
	}
	return &pqKeys{out: ko, in: ki}, nil
}

func pqAEAD(shared, salt []byte, info string) (cipher.AEAD, error) {
	key, err := hkdf.Key(sha256.New, shared, salt, info, 32)
	if err != nil {
		return nil, err
	}
	b, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

func pqNonce(n uint64) []byte {
	b := make([]byte, 12)
	binary.BigEndian.PutUint64(b[4:], n)
	return b
}

type pqFrame struct {
	Type string `json:"type"`
	N    uint64 `json:"n"`
	C    string `json:"c"`
}

// seal: a frame's JSON text, sealed, as {"type":"pq","n","c"}.
func (p *pqKeys) seal(text []byte) []byte {
	p.mu.Lock()
	n := p.sent
	p.sent++
	p.mu.Unlock()
	c := p.out.Seal(nil, pqNonce(n), text, nil)
	b, _ := json.Marshal(pqFrame{Type: "pq", N: n, C: base64.StdEncoding.EncodeToString(c)})
	return b
}

var errPQ = errors.New("pq_out_of_order_or_altered")

// open: the JSON text of a sealed frame; refused out of order, repeated or altered.
func (p *pqKeys) open(raw []byte) ([]byte, error) {
	var f pqFrame
	if json.Unmarshal(raw, &f) != nil || f.Type != "pq" {
		return nil, errPQ
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if f.N != p.nxt {
		return nil, errPQ
	}
	c, err := base64.StdEncoding.DecodeString(f.C)
	if err != nil {
		return nil, errPQ
	}
	text, err := p.in.Open(nil, pqNonce(f.N), c, nil)
	if err != nil {
		return nil, errPQ
	}
	p.nxt++
	return text, nil
}
