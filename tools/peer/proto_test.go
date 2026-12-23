package main

import (
	"encoding/hex"
	"testing"
	"time"
)

// Vectors from Averato's reference agent (agent-peer-sim.js), run in Node.
func TestProtocolMatchesTheReference(t *testing.T) {
	k, err := parseCode("AV2-ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ")
	if err != nil {
		t.Fatal(err)
	}
	if got := hex.EncodeToString(k); got != "00443214c74254b635cf84653a56d7c6" {
		t.Fatalf("K = %s", got)
	}
	if k2, _ := parseCode("av2 abcd efgh ijkl mnop qrst uvwx yz"); hex.EncodeToString(k2) != hex.EncodeToString(k) {
		t.Fatal("the code read differently with spaces and lower case")
	}
	if _, err := parseCode("AV2-ABCD"); err == nil {
		t.Fatal("a short code accepted")
	}
	if got := tag(k, "apm-meet|2026-11-29"); got != "JEYTqKwQIjEbbl9PHOcpQ98t" {
		t.Fatalf("meeting ID = %s", got)
	}
	if got := tag(k, "apm-wake|phone|2026-11-29"); got != "-2SzGiJUm2ZBqydrrqYtiJRs" {
		t.Fatalf("wake ID = %s", got)
	}
	if got := auth(k, "agent", "L1", "v=0\r\na=fingerprint:sha-256 ab:CD:01:23\r\n"); got != "oGk8q_fpboEC8sqqjAE_PmCDNQ3uh2tgECJG9UY-u3s" {
		t.Fatalf("auth = %s", got)
	}
	if codeOf(k) != "AV2-AAAE-IMQU-YRJE-WY24-HYIZ-HJSW-28" {
		if back, _ := parseCode(codeOf(k)); hex.EncodeToString(back) != hex.EncodeToString(k) {
			t.Fatalf("codeOf doesn't read back: %s", codeOf(k))
		}
	}
	// within an hour of midnight UTC, the neighbouring day's ID too
	if n := len(meetIDs(k, time.Date(2026, 11, 29, 0, 30, 0, 0, time.UTC))); n != 2 {
		t.Fatalf("%d IDs just after midnight", n)
	}
	if n := len(meetIDs(k, time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC))); n != 1 {
		t.Fatalf("%d IDs at noon", n)
	}
}

// The key the companion uses is the one eagent derives (eagent_averato:key_for/1).
func TestKeyForMatchesEagent(t *testing.T) {
	k, _ := hex.DecodeString("00443214c74254b635cf84653a56d7c6")
	if got := keyFor(k); got != "ak_7e202553388ab465c290bf99a1e6bde58d15423ba868359f3800266950227b1e" {
		t.Fatalf("key = %s", got)
	}
}
