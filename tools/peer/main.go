// eagent-peer: eagent's instances as chats in the Averato Messenger, from a computer with no public address
// (the messenger's peer protocol, version 2: AGENT_PEER_PROTOCOL.md).
//
// It runs beside eagent. For each pairing (made in eagent: /averato pair <code>) it waits at Averato's
// meeting point under the IDs only that phone and this pairing can compute, answers the phone's offer
// (each side proving its DTLS fingerprint with the pairing secret), and carries the chat over a WebRTC
// data channel, directly: no inbound port, no domain, no certificate. What the phone says goes to eagent's
// Averato API (version 1) on this machine, as the pairing's key; eagent's answers, and its alerts and
// approval requests, go back over the channel, or wake the phone when it is away.
//
//	EAGENT_URL           eagent (default http://127.0.0.1:8080)
//	EAGENT_API_TOKEN     the operator's token, or EAGENT_TOKEN_FILE: a file holding it
//	AVERATO_RV_URL       the meeting point (default wss://averato.com/ws/rv; the test city:
//	                     wss://test-city.averato.com/ws/rv)
//	WHISPER_URL          an OpenAI-compatible speech-to-text server (e.g. http://127.0.0.1:8093/v1), for listening
//	                     to calls (version 2.1); without it the agent hears group messages only
//	WHISPER_MODEL        its model (default whisper-large-v3-turbo); WHISPER_LANGUAGE: e.g. en (default: detected)
//
//	eagent-peer                     the companion
//	eagent-peer test-phone          a phone, for testing: prints a pairing code, then chats with the agent
//	eagent-peer test-call <code> <speech.webm>   the owner's phone in a group call (2.1), for testing
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

var stun = stunServers()

// stunServers: the Messenger's STUN server; PEER_STUN=none for none (tests on one host: host candidates suffice,
// nothing goes to the internet).
func stunServers() []webrtc.ICEServer {
	if os.Getenv("PEER_STUN") == "none" {
		return nil
	}
	return []webrtc.ICEServer{{URLs: []string{"stun:messenger.averato.com:3478", "stun:[2a01:4f9:c011:933d::1]:3478"}}}
}

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func main() {
	log.SetFlags(log.LstdFlags | log.LUTC)
	rv := env("AVERATO_RV_URL", "wss://averato.com/ws/rv")
	if len(os.Args) > 1 && os.Args[1] == "test-phone" {
		os.Exit(testPhone(rv, os.Args[2:]))
	}
	if len(os.Args) > 1 && os.Args[1] == "test-call" {
		os.Exit(testCall(rv, os.Args[2:]))
	}
	token := os.Getenv("EAGENT_API_TOKEN")
	if token == "" {
		if f := os.Getenv("EAGENT_TOKEN_FILE"); f != "" {
			b, err := os.ReadFile(f)
			if err != nil {
				log.Fatalf("EAGENT_TOKEN_FILE: %v", err)
			}
			token = strings.TrimSpace(string(b))
		}
	}
	if token == "" {
		log.Fatal("set EAGENT_API_TOKEN or EAGENT_TOKEN_FILE (the operator's token)")
	}
	c := &companion{eagent: &eagent{base: strings.TrimRight(env("EAGENT_URL", "http://127.0.0.1:8080"), "/"), token: token},
		rv: rv, sessions: map[string]*session{}}
	c.run()
}

// -- eagent's API ------------------------------------------------------------------------------------

type eagent struct{ base, token string }

type reply struct {
	ID       string `json:"id"`
	Text     string `json:"text"`
	At       string `json:"at"`
	Kind     string `json:"kind,omitempty"`     // "proposal": shown as a proposal card (version 2.1)
	Proposal string `json:"proposal,omitempty"` // its id, which the owner's decision names
	// the proposal signed by the agent (version 2.2 §8.3), when it is a member: the phone checks it, and only
	// the grant's approvers may decide, with a signed decision item that is passed back to eagent as it is
	Item json.RawMessage `json:"item,omitempty"`
	// kind "frame": a frame for the phone, sent as it is (2.3 §9.2: market.purchase, market.step, ...)
	Frame json.RawMessage `json:"frame,omitempty"`
}

type replies struct {
	Replies []reply `json:"replies"`
	Cursor  string  `json:"cursor"`
	// frames eagent asks to send back as they are (2.3: market.signed)
	Frames []json.RawMessage `json:"frames,omitempty"`
}

func (e *eagent) do(method, path, bearer string, body any, out any) error {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, e.base+path, rd)
	req.Header.Set("authorization", "Bearer "+bearer)
	req.Header.Set("content-type", "application/json")
	cl := &http.Client{Timeout: 60 * time.Second}
	resp, err := cl.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		return fmt.Errorf("%s %s: %d %s", method, path, resp.StatusCode, strings.TrimSpace(string(b)))
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

type pairing struct {
	ID       string `json:"id"`
	Instance string `json:"instance"`
	Secret   string `json:"secret"`
}

func (e *eagent) pairings() ([]pairing, error) {
	var x struct {
		Pairings []pairing `json:"pairings"`
	}
	err := e.do("GET", "/api/v1/averato/pairings", e.token, nil, &x)
	return x.Pairings, err
}

func agentPath(inst string) string { return "/averato-agent/v1/agents/" + url.PathEscape(inst) }

// -- the companion: one connection to the meeting point for every pairing ---------------------------

type companion struct {
	eagent   *eagent
	rv       string
	mu       sync.Mutex
	sessions map[string]*session // pairing id -> its session
	ws       *websocket.Conn
	wsMu     sync.Mutex
	joined   string
}

func (c *companion) run() {
	go func() {
		for {
			c.refresh()
			time.Sleep(30 * time.Second)
		}
	}()
	go c.watchReplies()
	backoff := time.Second
	for {
		err := c.connect()
		log.Printf("meeting point: %v; again in %s", err, backoff)
		time.Sleep(backoff)
		if backoff < time.Minute {
			backoff *= 2
		}
	}
}

// refresh: the pairings from eagent; new ones get a session, removed ones are closed.
func (c *companion) refresh() {
	ps, err := c.eagent.pairings()
	if err != nil {
		log.Printf("pairings: %v", err)
		return
	}
	c.mu.Lock()
	seen := map[string]bool{}
	for _, p := range ps {
		seen[p.ID] = true
		if _, ok := c.sessions[p.ID]; ok {
			continue
		}
		k, err := b64u.DecodeString(p.Secret)
		if err != nil || len(k) != 16 {
			log.Printf("pairing %s: a bad secret", p.ID)
			continue
		}
		c.sessions[p.ID] = &session{c: c, id: p.ID, instance: p.Instance, k: k, key: keyFor(k), convs: map[string]string{}}
		log.Printf("pairing %s: instance %s", p.ID, p.Instance)
	}
	for id, s := range c.sessions {
		if !seen[id] {
			s.close()
			delete(c.sessions, id)
			log.Printf("pairing %s: removed", id)
		}
	}
	c.mu.Unlock()
	c.join()
}

// join: tell the meeting point every pairing's IDs now (each join replaces the last), and say hello at
// today's. Called on (re)connecting, when the pairings change, and when the day turns.
func (c *companion) join() {
	c.mu.Lock()
	var ids []string
	var hellos []string
	for _, s := range c.sessions {
		ids = append(ids, meetIDs(s.k, time.Now())...)
		hellos = append(hellos, todayID(s.k))
	}
	c.mu.Unlock()
	sort.Strings(ids)
	key := strings.Join(ids, ",")
	c.wsMu.Lock()
	ws, same := c.ws, key == c.joined
	c.wsMu.Unlock()
	if ws == nil || same {
		return
	}
	if err := c.send(map[string]any{"type": "join", "tokens": ids}); err != nil {
		return
	}
	c.wsMu.Lock()
	c.joined = key
	c.wsMu.Unlock()
	for _, h := range hellos {
		_ = c.send(map[string]any{"type": "signal", "token": h, "payload": map[string]any{"type": "agent.hello"}})
	}
}

// A connection to the meeting point that stops reading or answering must not hang the companion: every
// write has a deadline, and a read with nothing for readWait (pings go every 25 s, each answered with
// "pong") ends the connection, which is then made again and joined with every pairing. Without them a
// half-dead connection blocked a write while holding wsMu, and with it join and the pairings refresh, so
// pairings added later were never joined (17 December 2026, until the companion was restarted).
const (
	writeWait = 10 * time.Second
	readWait  = 90 * time.Second
)

func (c *companion) send(frame any) error {
	c.wsMu.Lock()
	defer c.wsMu.Unlock()
	if c.ws == nil {
		return fmt.Errorf("not connected")
	}
	_ = c.ws.SetWriteDeadline(time.Now().Add(writeWait))
	return c.ws.WriteJSON(frame)
}

func (c *companion) connect() error {
	ws, _, err := websocket.DefaultDialer.Dial(c.rv, nil)
	if err != nil {
		return err
	}
	c.wsMu.Lock()
	c.ws, c.joined = ws, ""
	c.wsMu.Unlock()
	log.Printf("meeting point: connected (%s)", c.rv)
	defer func() {
		c.wsMu.Lock()
		c.ws = nil
		c.wsMu.Unlock()
		ws.Close()
	}()
	c.join()
	stop := make(chan struct{})
	defer close(stop)
	go func() { // ping every 25 s; join again when the day turns
		t := time.NewTicker(25 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				c.wsMu.Lock()
				_ = ws.SetWriteDeadline(time.Now().Add(writeWait))
				_ = ws.WriteMessage(websocket.TextMessage, []byte("ping"))
				c.wsMu.Unlock()
				c.join()
			}
		}
	}()
	for {
		_ = ws.SetReadDeadline(time.Now().Add(readWait))
		_, data, err := ws.ReadMessage()
		if err != nil {
			return err
		}
		if string(data) == "pong" {
			continue
		}
		var f struct {
			Type    string          `json:"type"`
			Token   string          `json:"token"`
			Payload json.RawMessage `json:"payload"`
			Error   string          `json:"error"`
		}
		if json.Unmarshal(data, &f) != nil {
			continue
		}
		switch f.Type {
		case "error":
			log.Printf("meeting point: error %s", f.Error)
		case "here":
			if s := c.byToken(f.Token); s != nil {
				s.signal(map[string]any{"type": "agent.hello"})
			}
		case "signal":
			if s := c.byToken(f.Token); s != nil {
				go s.onSignal(f.Payload)
			}
		}
	}
}

// byToken: the session whose meeting ID this is (today's, yesterday's or tomorrow's).
func (c *companion) byToken(tok string) *session {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, s := range c.sessions {
		for _, id := range meetIDs(s.k, time.Now()) {
			if id == tok {
				return s
			}
		}
		for _, d := range []time.Duration{-24 * time.Hour, 24 * time.Hour} {
			if tag(s.k, "apm-meet|"+day(time.Now().Add(d))) == tok {
				return s
			}
		}
	}
	return nil
}

// watchReplies: every few seconds, the replies eagent has for each known conversation that the phone hasn't
// had yet: sent over an open channel, or, the phone being away, a wake (at most one per 10 minutes is
// delivered).
func (c *companion) watchReplies() {
	for {
		time.Sleep(3 * time.Second)
		c.mu.Lock()
		ss := make([]*session, 0, len(c.sessions))
		for _, s := range c.sessions {
			ss = append(ss, s)
		}
		c.mu.Unlock()
		for _, s := range ss {
			s.pushNew()
		}
	}
}

// -- one pairing: its peer connection, its data channel, its conversations ---------------------------

type session struct {
	c        *companion
	id       string
	instance string
	k        []byte
	key      string

	mu       sync.Mutex
	pc       *webrtc.PeerConnection
	link     string
	dc       *webrtc.DataChannel
	pending  []webrtc.ICECandidateInit
	convs    map[string]string // conversation -> the cursor of the last reply the phone has
	lastWake time.Time

	// version 2.2: the post-quantum layer (pq.go), keyed by channel, once the
	// phone's pq.hello is answered; and this connection's DTLS fingerprints.
	sendMu           sync.Mutex
	pq               map[string]*pqKeys
	phoneFp, agentFp string
}

func (s *session) signal(payload map[string]any) {
	_ = s.c.send(map[string]any{"type": "signal", "token": todayID(s.k), "payload": payload})
}

func (s *session) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.pc != nil {
		s.pc.Close()
		s.pc, s.dc = nil, nil
	}
}

type setup struct {
	Type      string                   `json:"type"`
	Link      string                   `json:"link"`
	SDP       string                   `json:"sdp"`
	Auth      string                   `json:"auth"`
	Candidate *webrtc.ICECandidateInit `json:"candidate"`
}

func (s *session) onSignal(raw json.RawMessage) {
	var p setup
	if json.Unmarshal(raw, &p) != nil {
		return
	}
	switch p.Type {
	case "agent.hello":
		// the phone is here and will make the offer
	case "agent.offer":
		if p.Auth != auth(s.k, "phone", p.Link, p.SDP) {
			log.Printf("pairing %s: an offer whose fingerprint proof is wrong: dropped", s.id)
			return
		}
		if err := s.answer(p); err != nil {
			log.Printf("pairing %s: answering: %v", s.id, err)
		}
	case "agent.ice":
		s.mu.Lock()
		if p.Link == s.link && p.Candidate != nil {
			if s.pc != nil && s.pc.RemoteDescription() != nil {
				_ = s.pc.AddICECandidate(*p.Candidate)
			} else {
				s.pending = append(s.pending, *p.Candidate)
			}
		}
		s.mu.Unlock()
	case "agent.close":
		s.mu.Lock()
		if p.Link == s.link && s.pc != nil {
			s.pc.Close()
			s.pc, s.dc = nil, nil
		}
		s.mu.Unlock()
	}
}

func (s *session) answer(p setup) error {
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: stun})
	if err != nil {
		return err
	}
	s.mu.Lock()
	if s.pc != nil {
		s.pc.Close()
	}
	s.pc, s.link, s.dc, s.pending = pc, p.Link, nil, nil
	s.pq, s.phoneFp, s.agentFp = nil, fingerprint(p.SDP), ""
	s.mu.Unlock()
	link := p.Link
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c != nil {
			s.signal(map[string]any{"type": "agent.ice", "link": link, "candidate": c.ToJSON()})
		}
	})
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		if dc.Label() == "audio" {
			s.wireAudio(dc)
			return
		}
		s.wire(dc)
	})
	pc.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
		log.Printf("pairing %s: connection %s", s.id, st)
	})
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: p.SDP}); err != nil {
		return err
	}
	s.mu.Lock()
	for _, c := range s.pending {
		_ = pc.AddICECandidate(c)
	}
	s.pending = nil
	s.mu.Unlock()
	ans, err := pc.CreateAnswer(nil)
	if err != nil {
		return err
	}
	if err := pc.SetLocalDescription(ans); err != nil {
		return err
	}
	sdp := pc.LocalDescription().SDP
	s.mu.Lock()
	s.agentFp = fingerprint(sdp)
	s.mu.Unlock()
	s.signal(map[string]any{"type": "agent.answer", "link": link, "sdp": sdp, "auth": auth(s.k, "agent", link, sdp)})
	log.Printf("pairing %s: answered the phone's offer", s.id)
	return nil
}

type phoneMsg struct {
	Type         string          `json:"type"`
	Conversation string          `json:"conversation"`
	Cursor       string          `json:"cursor"`
	Raw          json.RawMessage `json:"-"`
	Message      *struct {
		ID   string `json:"id"`
		Text string `json:"text"`
		At   string `json:"at"`
	} `json:"message"`
	From *struct {
		Name string `json:"name"`
	} `json:"from"`
}

func (s *session) wire(dc *webrtc.DataChannel) {
	s.mu.Lock()
	s.dc = dc
	s.mu.Unlock()
	dc.OnOpen(func() {
		var info map[string]any
		if err := s.c.eagent.do("GET", agentPath(s.instance), s.key, nil, &info); err != nil {
			log.Printf("pairing %s: the agent: %v", s.id, err)
			info = map[string]any{"name": s.instance}
		}
		info["type"] = "agent"
		s.send(info)
		log.Printf("pairing %s: the phone is connected", s.id)
		go s.sendMembership()
		go s.followMarket()
	})
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		data, ok := s.inbound("agent", m.Data)
		if !ok {
			return
		}
		m.Data = data
		var pm phoneMsg
		if err := json.Unmarshal(m.Data, &pm); err != nil {
			// a frame that doesn't fit: say so (the type, if it can be read) rather than drop it silently
			var t struct {
				Type string `json:"type"`
			}
			_ = json.Unmarshal(m.Data, &t)
			log.Printf("pairing %s: a %q frame from the phone not read: %v", s.id, t.Type, err)
			return
		}
		if pm.Conversation == "" && strings.HasPrefix(pm.Type, "market.") {
			pm.Conversation = "market" // 2.3 §9: the market's frames carry no conversation
		}
		if pm.Conversation == "" || len(pm.Conversation) > 128 {
			return
		}
		pm.Raw = m.Data
		if strings.HasPrefix(pm.Type, "market.") {
			log.Printf("pairing %s: %s from the phone", s.id, pm.Type)
			// 2.3 §9.1: every market frame (market.offer, market.purchase-in, market.answer, market.deal,
			// market.sign) goes to eagent, which checks it; market.signed and queued frames come back
			s.know(pm.Conversation)
			go s.event(pm)
			return
		}
		switch pm.Type {
		case "members", "listening", "decision":
			// version 2.1: passed to eagent as they are; a decision's confirmation comes back as replies.
			// 2.3 §9.3: market.sign, answered by eagent with a market.signed frame (or nothing, if refused)
			s.know(pm.Conversation)
			go s.event(pm)
		case "message":
			if pm.Message == nil || pm.Message.ID == "" {
				return
			}
			s.send(map[string]any{"type": "ack", "conversation": pm.Conversation, "id": pm.Message.ID})
			s.know(pm.Conversation)
			go s.forward(pm)
		case "sync":
			s.know(pm.Conversation)
			s.syncTo(pm.Conversation, pm.Cursor)
		}
	})
}

func (s *session) send(o any) {
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	s.mu.Lock()
	dc, pq := s.dc, s.pq
	s.mu.Unlock()
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	b, _ := json.Marshal(o)
	if pq != nil {
		b = pq["agent"].seal(b)
	}
	_ = dc.SendText(string(b))
}

// inbound: a frame received on channel ch, as the JSON text to handle.
//   - Once the post-quantum layer is on, only sealed frames, in order, are
//     taken; anything else closes the connection (the phone does the same).
//   - The phone's pq.hello is answered here (pq.ct, plain), and the layer is on
//     from the next frame. Both happen under sendMu, so no reply goes out plain
//     after pq.ct.
//   - Before that, frames are plain (version 2.1).
func (s *session) inbound(ch string, raw []byte) ([]byte, bool) {
	s.mu.Lock()
	pq := s.pq
	s.mu.Unlock()
	if pq != nil {
		text, err := pq[ch].open(raw)
		if err != nil {
			log.Printf("pairing %s: a %s frame refused (%v): closing the connection", s.id, ch, err)
			go s.close()
			return nil, false
		}
		return text, true
	}
	var h struct {
		Type string `json:"type"`
		EK   string `json:"ek"`
	}
	if ch == "agent" && json.Unmarshal(raw, &h) == nil && h.Type == "pq.hello" {
		s.sendMu.Lock()
		defer s.sendMu.Unlock()
		s.mu.Lock()
		link, pfp, afp, dc := s.link, s.phoneFp, s.agentFp, s.dc
		s.mu.Unlock()
		ct, keys, err := pqAnswer(h.EK, s.k, link, pfp, afp)
		if err != nil || dc == nil {
			log.Printf("pairing %s: pq.hello refused: %v", s.id, err)
			return nil, false
		}
		b, _ := json.Marshal(ct)
		if err := dc.SendText(string(b)); err != nil {
			return nil, false
		}
		s.mu.Lock()
		s.pq = keys
		s.mu.Unlock()
		log.Printf("pairing %s: post-quantum layer on (ML-KEM-768, AES-256-GCM)", s.id)
		return nil, false
	}
	return raw, true
}

func (s *session) open() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.dc != nil && s.dc.ReadyState() == webrtc.DataChannelStateOpen
}

// know: a conversation of this pairing, whose replies are watched from now on.
func (s *session) know(conv string) {
	s.mu.Lock()
	if _, ok := s.convs[conv]; !ok {
		s.convs[conv] = ""
	}
	s.mu.Unlock()
}

// event: a version 2.1 message from the phone (members, listening, decision), passed to eagent.
func (s *session) event(pm phoneMsg) {
	var body map[string]any
	if json.Unmarshal(pm.Raw, &body) != nil {
		return
	}
	if _, ok := body["conversation"]; !ok {
		body["conversation"] = pm.Conversation
	}
	var r replies
	if err := s.c.eagent.do("POST", agentPath(s.instance)+"/messages", s.key, body, &r); err != nil {
		log.Printf("pairing %s: %s to eagent failed: %v", s.id, pm.Type, err)
		if pm.Type == "decision" {
			// a member agent acts only on a signed decision by its approver (2.2 §8.3)
			s.send(map[string]any{"type": "error", "error": "decision_refused",
				"message": "The agent didn't accept this decision: it needs one signed by its approver."})
		}
		return
	}
	for _, f := range r.Frames {
		var m map[string]any
		if json.Unmarshal(f, &m) == nil && m["type"] == "market.signed" {
			s.send(m)
			log.Printf("pairing %s: market.signed to the phone", s.id)
		}
	}
	s.deliver(pm.Conversation, r)
}

// forward: a message from the phone to eagent; the answers ready within eagent's wait go back at once.
func (s *session) forward(pm phoneMsg) {
	body := map[string]any{"conversation": pm.Conversation, "message": pm.Message}
	if pm.From != nil {
		body["from"] = pm.From
	}
	var r replies
	if err := s.c.eagent.do("POST", agentPath(s.instance)+"/messages", s.key, body, &r); err != nil {
		log.Printf("pairing %s: a message to eagent: %v", s.id, err)
		s.send(map[string]any{"type": "error", "error": "agent_unavailable", "message": "The agent couldn't take the message now; try again."})
		return
	}
	s.deliver(pm.Conversation, r)
}

// syncTo: the phone asks for the replies after its cursor.
func (s *session) syncTo(conv, cursor string) {
	q := "?conversation=" + url.QueryEscape(conv)
	if cursor != "" {
		q += "&cursor=" + url.QueryEscape(cursor)
	}
	var r replies
	if err := s.c.eagent.do("GET", agentPath(s.instance)+"/messages"+q, s.key, nil, &r); err != nil {
		log.Printf("pairing %s: sync: %v", s.id, err)
		return
	}
	if r.Replies == nil {
		r.Replies = []reply{}
	}
	s.send(map[string]any{"type": "replies", "conversation": conv, "replies": r.Replies, "cursor": r.Cursor})
	s.mu.Lock()
	s.convs[conv] = r.Cursor
	s.mu.Unlock()
}

// deliver: replies over the channel, each as it is, with the cursor after it.
func (s *session) deliver(conv string, r replies) {
	if len(r.Replies) == 0 {
		return
	}
	for _, x := range r.Replies {
		if x.Kind == "frame" && len(x.Frame) > 0 {
			var m map[string]any
			if json.Unmarshal(x.Frame, &m) == nil {
				if t, _ := m["type"].(string); strings.HasPrefix(t, "market.") {
					s.send(m)
				}
			}
			continue
		}
		if x.Kind == "proposal" && x.Proposal != "" {
			f := map[string]any{"type": "proposal", "conversation": conv,
				"proposal": map[string]any{"id": x.Proposal, "text": x.Text, "actions": []string{"approve", "reject"}}}
			if len(x.Item) > 0 {
				f["item"] = x.Item
			}
			s.send(f)
			continue
		}
		s.send(map[string]any{"type": "reply", "conversation": conv,
			"reply": map[string]any{"id": x.ID, "text": x.Text, "at": x.At}, "cursor": x.ID})
	}
	s.mu.Lock()
	s.convs[conv] = r.Cursor
	s.mu.Unlock()
}

// pushNew: replies eagent made since the phone's cursor (a long answer, an alert): sent if the phone is
// connected, else the phone is woken.
func (s *session) pushNew() {
	s.mu.Lock()
	convs := map[string]string{}
	for k, v := range s.convs {
		convs[k] = v
	}
	s.mu.Unlock()
	for conv, cur := range convs {
		q := "?conversation=" + url.QueryEscape(conv)
		if cur != "" {
			q += "&cursor=" + url.QueryEscape(cur)
		}
		var r replies
		if err := s.c.eagent.do("GET", agentPath(s.instance)+"/messages"+q, s.key, nil, &r); err != nil || len(r.Replies) == 0 {
			continue
		}
		if s.open() {
			s.deliver(conv, r)
		} else {
			s.wake()
		}
	}
}

func (s *session) wake() {
	s.mu.Lock()
	if time.Since(s.lastWake) < 10*time.Minute {
		s.mu.Unlock()
		return
	}
	s.lastWake = time.Now()
	s.mu.Unlock()
	_ = s.c.send(map[string]any{"type": "wake", "token": todayID(s.k), "wake": wakeID(s.k)})
	log.Printf("pairing %s: a reply waits; the phone is woken", s.id)
}

// sendMembership: version 2.2 §8.1. If the agent is a member of the agent
// network, its bundle, and a proof that binds it to this connection (the
// phone's link and both DTLS fingerprints), signed by eagent with the
// instance's key. The phone checks both locally. An agent that isn't a member
// sends nothing, as in 2.1.
func (s *session) sendMembership() {
	var m struct {
		Bundle  json.RawMessage `json:"bundle"`
		Witness json.RawMessage `json:"witness"`
	}
	if err := s.c.eagent.do("GET", agentPath(s.instance)+"/membership", s.key, nil, &m); err != nil || len(m.Bundle) == 0 {
		return
	}
	s.mu.Lock()
	body := map[string]string{"link": s.link, "phone_fp": s.phoneFp, "agent_fp": s.agentFp}
	s.mu.Unlock()
	var p struct {
		Proof json.RawMessage `json:"proof"`
	}
	if err := s.c.eagent.do("POST", agentPath(s.instance)+"/membership/proof", s.key, body, &p); err != nil || len(p.Proof) == 0 {
		log.Printf("pairing %s: no membership proof: %v", s.id, err)
		return
	}
	s.send(map[string]any{"type": "membership", "bundle": m.Bundle, "proof": p.Proof})
	log.Printf("pairing %s: membership sent", s.id)
	// 2.3 §8.5: the operator's delegation naming the owner's phone as witness of its revocation feed,
	// and where to put its statements; the phone keeps it only if it names that phone's own account
	var w struct {
		Delegation json.RawMessage `json:"delegation"`
		Mirrors    []string        `json:"mirrors"`
	}
	if len(m.Witness) > 0 && string(m.Witness) != "null" && json.Unmarshal(m.Witness, &w) == nil && len(w.Delegation) > 0 {
		s.send(map[string]any{"type": "feed.witness", "delegation": w.Delegation, "mirrors": w.Mirrors})
		log.Printf("pairing %s: witness delegation sent", s.id)
	}
}

// followMarket: version 2.3 §9. eagent queues market frames (market.purchase,
// market.step, ...) in the conversation "market"; the companion follows it
// from where it stands when the phone connects, so frames already sent on an
// earlier connection aren't sent again, and pushNew sends the new ones.
func (s *session) followMarket() {
	var r replies
	if err := s.c.eagent.do("GET", agentPath(s.instance)+"/messages?conversation=market", s.key, nil, &r); err != nil {
		return
	}
	s.mu.Lock()
	if _, ok := s.convs["market"]; !ok {
		s.convs["market"] = r.Cursor
	}
	s.mu.Unlock()
}
