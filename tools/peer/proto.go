// The Averato Messenger's peer protocol, version 2 (AGENT_PEER_PROTOCOL.md): the pairing secret, the IDs, the
// DTLS fingerprint proof, and the agent's key in eagent. Shared by the companion and the test phone.
package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/base32"
	"encoding/hex"
	"errors"
	"regexp"
	"strings"
	"time"
)

var b64u = base64.RawURLEncoding

func mac(k []byte, text string) []byte {
	m := hmac.New(sha256.New, k)
	m.Write([]byte(text))
	return m.Sum(nil)
}

// tag(K, text): base64url of the HMAC's first 18 bytes (24 characters).
func tag(k []byte, text string) string { return b64u.EncodeToString(mac(k, text)[:18]) }

func day(t time.Time) string { return t.UTC().Format("2006-01-02") }

// The meeting IDs to join now: today's, and yesterday's or tomorrow's within an hour of midnight UTC.
func meetIDs(k []byte, now time.Time) []string {
	ids := []string{tag(k, "apm-meet|"+day(now))}
	switch now.UTC().Hour() {
	case 0:
		ids = append(ids, tag(k, "apm-meet|"+day(now.Add(-24*time.Hour))))
	case 23:
		ids = append(ids, tag(k, "apm-meet|"+day(now.Add(24*time.Hour))))
	}
	return ids
}

func todayID(k []byte) string { return tag(k, "apm-meet|"+day(time.Now())) }
func wakeID(k []byte) string  { return tag(k, "apm-wake|phone|"+day(time.Now())) }

var fpRe = regexp.MustCompile(`(?i)a=fingerprint:sha-256 ([0-9A-F:]+)`)

func fingerprint(sdp string) string {
	if m := fpRe.FindStringSubmatch(sdp); m != nil {
		return strings.ToUpper(m[1])
	}
	return ""
}

// auth: proves the SDP's DTLS fingerprint with K, so the meeting point can't sit in between.
func auth(k []byte, role, link, sdp string) string {
	return b64u.EncodeToString(mac(k, "apm-agent|dtls|"+role+"|"+link+"|"+fingerprint(sdp)))
}

// parseCode: "AV2-XXXX-..." -> K: 26 base32 characters (130 bits), its first 16 bytes.
func parseCode(code string) ([]byte, error) {
	s := regexp.MustCompile(`(?i)^\s*AV2[-\s]*`).ReplaceAllString(code, "")
	s = strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(s))
	b, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(s)
	if len(s) != 26 || err != nil || len(b) < 16 {
		return nil, errors.New("not a pairing code (AV2-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XX)")
	}
	return b[:16], nil
}

// codeOf: K -> its pairing code (the test phone shows one).
func codeOf(k []byte) string {
	s := base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(k)
	var g []string
	for i := 0; i < len(s); i += 4 {
		j := i + 4
		if j > len(s) {
			j = len(s)
		}
		g = append(g, s[i:j])
	}
	return "AV2-" + strings.Join(g, "-")
}

// keyFor: the instance's Averato key for this pairing, as eagent derives it (eagent_averato:key_for/1).
func keyFor(k []byte) string { return "ak_" + hex.EncodeToString(mac(k, "eagent-averato-key")) }
