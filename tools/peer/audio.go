package main

// Listening to a call (protocol 2.1, section 7.2): the owner's phone sends each speaker's audio over a second data
// channel, labelled "audio", as one media file per speaker in chunks. Each stream is decoded as it arrives (ffmpeg,
// to 16 kHz mono PCM), cut into sentences at pauses, and each sentence is transcribed (WHISPER_URL, an
// OpenAI-compatible /audio/transcriptions) and given to eagent as a transcript segment. The audio itself is never
// kept: each sentence lives in memory only until it is transcribed.

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math"
	"mime/multipart"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/pion/webrtc/v4"
)

const (
	rate        = 16000 // samples a second, mono, 16 bit
	frameMs     = 30    // the voice detector's frame
	silenceEnd  = 700 * time.Millisecond
	maxSentence = 15 * time.Second
	minSpeech   = 600 * time.Millisecond
)

type stream struct {
	conv    string
	speaker map[string]any
	ffmpeg  *exec.Cmd
	in      io.WriteCloser
	next    int // the chunk seq expected next
	n       int // sentences so far
}

func (s *session) wireAudio(dc *webrtc.DataChannel) {
	if os.Getenv("WHISPER_URL") == "" {
		log.Printf("pairing %s: a call's audio, but no WHISPER_URL: not transcribed", s.id)
	}
	var mu sync.Mutex
	streams := map[string]*stream{}
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		// version 2.2: sealed audio frames once the post-quantum layer is on
		data, ok := s.inbound("audio", m.Data)
		if !ok {
			return
		}
		m.Data = data
		var a struct {
			Type         string         `json:"type"`
			Conversation string         `json:"conversation"`
			Stream       string         `json:"stream"`
			Speaker      map[string]any `json:"speaker"`
			Seq          int            `json:"seq"`
			Data         string         `json:"data"`
		}
		if json.Unmarshal(m.Data, &a) != nil || a.Stream == "" {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		switch a.Type {
		case "audio.start":
			if old := streams[a.Stream]; old != nil {
				old.in.Close()
			}
			st, err := s.startStream(a.Conversation, a.Stream, a.Speaker)
			if err != nil {
				log.Printf("pairing %s: audio %s: %v", s.id, a.Stream, err)
				return
			}
			streams[a.Stream] = st
		case "audio.chunk":
			st := streams[a.Stream]
			if st == nil {
				return
			}
			b, err := base64.StdEncoding.DecodeString(a.Data)
			if err != nil {
				return
			}
			if a.Seq != st.next {
				// the phone drops chunks on a slow link; the decoder carries on from the next one
				log.Printf("pairing %s: audio %s: chunks %d to %d missing", s.id, a.Stream, st.next, a.Seq-1)
			}
			st.next = a.Seq + 1
			_, _ = st.in.Write(b)
		case "audio.end":
			if st := streams[a.Stream]; st != nil {
				st.in.Close()
				delete(streams, a.Stream)
			}
		}
	})
	dc.OnClose(func() {
		mu.Lock()
		for k, st := range streams {
			st.in.Close()
			delete(streams, k)
		}
		mu.Unlock()
	})
}

// startStream: ffmpeg decoding this speaker's media file as it arrives, and a reader cutting its PCM into sentences.
func (s *session) startStream(conv, id string, speaker map[string]any) (*stream, error) {
	cmd := exec.Command("ffmpeg", "-hide_banner", "-loglevel", "error", "-i", "pipe:0",
		"-f", "s16le", "-ac", "1", "-ar", fmt.Sprint(rate), "pipe:1")
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("ffmpeg: %w", err)
	}
	st := &stream{conv: conv, speaker: speaker, ffmpeg: cmd, in: in}
	go func() {
		s.sentences(st, id, out)
		_ = cmd.Wait()
	}()
	return st, nil
}

// cut: the detector over a whole recording, for tests.
func cut(pcm []byte) [][]byte {
	var out [][]byte
	detect(bytes.NewReader(pcm), func(seg []byte) { out = append(out, seg) })
	return out
}

// sentences: each sentence of the stream transcribed as it ends.
func (s *session) sentences(st *stream, id string, pcm io.Reader) {
	detect(pcm, func(seg []byte) {
		st.n++
		go s.transcribe(st, fmt.Sprintf("%s-%d", id, st.n), seg)
	})
}

// detect: an energy voice detector over 30 ms frames; a sentence ends after 0.7 s of quiet, or at 15 s; one
// with less than 0.6 s of speech is dropped.
func detect(pcm io.Reader, sentence func([]byte)) {
	frame := make([]byte, rate*frameMs/1000*2)
	var cur []byte
	var speech, quiet time.Duration
	noise := 300.0 // the background level, adapted as it goes
	flush := func() {
		if speech >= minSpeech {
			sentence(cur)
		}
		cur, speech, quiet = nil, 0, 0
	}
	for {
		if _, err := io.ReadFull(pcm, frame); err != nil {
			flush()
			return
		}
		e := rms(frame)
		voiced := e > noise*3 && e > 500
		if !voiced {
			noise = 0.95*noise + 0.05*e
		}
		if voiced || len(cur) > 0 {
			cur = append(cur, frame...)
		}
		switch {
		case voiced:
			speech += frameMs * time.Millisecond
			quiet = 0
		case len(cur) > 0:
			quiet += frameMs * time.Millisecond
		}
		d := time.Duration(len(cur)/2) * time.Second / rate
		if len(cur) > 0 && (quiet >= silenceEnd || d >= maxSentence) {
			flush()
		}
	}
}

func rms(frame []byte) float64 {
	var sum float64
	n := len(frame) / 2
	for i := 0; i < n; i++ {
		v := float64(int16(binary.LittleEndian.Uint16(frame[2*i:])))
		sum += v * v
	}
	return math.Sqrt(sum / float64(n))
}

// transcribe: one sentence to text (WHISPER_URL), then to eagent as a transcript segment; the audio is dropped.
func (s *session) transcribe(st *stream, segID string, pcm []byte) {
	base := strings.TrimRight(os.Getenv("WHISPER_URL"), "/")
	if base == "" {
		return
	}
	text, err := whisper(base, wav(pcm))
	if err != nil {
		log.Printf("pairing %s: transcribing: %v", s.id, err)
		return
	}
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	body := map[string]any{"type": "transcript", "conversation": st.conv,
		"segment": map[string]any{"id": segID, "from": st.speaker, "text": text, "at": time.Now().UTC().Format(time.RFC3339)}}
	if err := s.c.eagent.do("POST", agentPath(s.instance)+"/messages", s.key, body, nil); err != nil {
		log.Printf("pairing %s: a transcript to eagent: %v", s.id, err)
	}
}

func whisper(base string, audio []byte) (string, error) {
	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	f, _ := w.CreateFormFile("file", "sentence.wav")
	_, _ = f.Write(audio)
	_ = w.WriteField("model", env("WHISPER_MODEL", "whisper-large-v3-turbo"))
	if lang := os.Getenv("WHISPER_LANGUAGE"); lang != "" {
		_ = w.WriteField("language", lang)
	}
	_ = w.WriteField("response_format", "json")
	_ = w.Close()
	req, _ := http.NewRequest("POST", base+"/audio/transcriptions", &buf)
	req.Header.Set("content-type", w.FormDataContentType())
	if k := os.Getenv("WHISPER_API_KEY"); k != "" {
		req.Header.Set("authorization", "Bearer "+k)
	}
	resp, err := (&http.Client{Timeout: 60 * time.Second}).Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return "", fmt.Errorf("%d %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}
	var x struct {
		Text string `json:"text"`
	}
	if err := json.Unmarshal(b, &x); err != nil {
		return "", err
	}
	return x.Text, nil
}

// wav: 16 kHz mono 16-bit PCM with its header.
func wav(pcm []byte) []byte {
	var b bytes.Buffer
	le := func(v any) { _ = binary.Write(&b, binary.LittleEndian, v) }
	b.WriteString("RIFF")
	le(uint32(36 + len(pcm)))
	b.WriteString("WAVEfmt ")
	le(uint32(16))
	le(uint16(1))
	le(uint16(1))
	le(uint32(rate))
	le(uint32(rate * 2))
	le(uint16(2))
	le(uint16(16))
	b.WriteString("data")
	le(uint32(len(pcm)))
	b.Write(pcm)
	return b.Bytes()
}
