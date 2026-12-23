package main

import (
	"encoding/binary"
	"math"
	"testing"
	"time"
)

// tone: d of a 440 Hz tone at amplitude amp (speech stands in), as 16 kHz PCM.
func tone(d time.Duration, amp float64) []byte {
	n := int(d.Seconds() * rate)
	b := make([]byte, 2*n)
	for i := 0; i < n; i++ {
		binary.LittleEndian.PutUint16(b[2*i:], uint16(int16(amp*math.Sin(2*math.Pi*440*float64(i)/rate))))
	}
	return b
}

// The voice detector cuts sentences at pauses, drops what's too short, and splits a long one at 15 s.
func TestSentencesAtPauses(t *testing.T) {
	var pcm []byte
	pcm = append(pcm, tone(time.Second, 0)...)              // quiet
	pcm = append(pcm, tone(2*time.Second, 8000)...)         // a sentence
	pcm = append(pcm, tone(time.Second, 0)...)              // a pause
	pcm = append(pcm, tone(200*time.Millisecond, 8000)...)  // a click: too short
	pcm = append(pcm, tone(time.Second, 0)...)
	pcm = append(pcm, tone(3*time.Second, 8000)...)         // another sentence, at the end
	got := cut(pcm)
	if len(got) != 2 {
		t.Fatalf("%d sentences, want 2", len(got))
	}
	for i, want := range []time.Duration{2 * time.Second, 3 * time.Second} {
		d := time.Duration(len(got[i])/2) * time.Second / rate
		if d < want || d > want+time.Second {
			t.Fatalf("sentence %d lasts %s, want about %s", i, d, want)
		}
	}
	long := append(tone(500*time.Millisecond, 0), tone(20*time.Second, 8000)...)
	if n := len(cut(long)); n != 2 {
		t.Fatalf("a 20 s sentence in %d pieces, want 2", n)
	}
}

func TestWavHeader(t *testing.T) {
	w := wav(make([]byte, 3200))
	if string(w[:4]) != "RIFF" || string(w[8:16]) != "WAVEfmt " || len(w) != 44+3200 {
		t.Fatalf("a bad header: %q", w[:16])
	}
}
