package main

// test-call: the owner's phone in a group call (protocol 2.1), for testing the companion and eagent end to end
// through a real meeting point: the group's members, a message not for the agent (heard, no answer), a question to
// it (answered), listening to the call with a recording as one speaker's audio, the agent's proposal, and the
// owner's approval (confirmed).
//
//	eagent-peer test-call <code> <speech.webm>

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

func testCall(rv string, args []string) int {
	if len(args) < 2 {
		log.Print("test-call <code> <speech.webm>")
		return 2
	}
	k, err := parseCode(args[0])
	if err != nil {
		log.Print(err)
		return 2
	}
	speech, err := os.ReadFile(args[1])
	if err != nil {
		log.Print(err)
		return 2
	}
	ws, _, err := websocket.DefaultDialer.Dial(rv, nil)
	if err != nil {
		log.Printf("meeting point: %v", err)
		return 1
	}
	defer ws.Close()
	meet := todayID(k)
	send := func(f any) { _ = ws.WriteJSON(f) }
	signal := func(p map[string]any) { send(map[string]any{"type": "signal", "token": meet, "payload": p}) }
	send(map[string]any{"type": "join", "tokens": meetIDs(k, time.Now())})
	signal(map[string]any{"type": "agent.hello"})

	got := make(chan map[string]any, 64)
	var pc *webrtc.PeerConnection
	var dc *webrtc.DataChannel
	link := fmt.Sprintf("call-%d", time.Now().UnixNano())
	offered := false
	offer := func() {
		if offered {
			return
		}
		offered = true
		pc, _ = webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: stun})
		pc.OnICECandidate(func(c *webrtc.ICECandidate) {
			if c != nil {
				signal(map[string]any{"type": "agent.ice", "link": link, "candidate": c.ToJSON()})
			}
		})
		dc, _ = pc.CreateDataChannel("agent", nil)
		dc.OnMessage(func(m webrtc.DataChannelMessage) {
			var x map[string]any
			if json.Unmarshal(m.Data, &x) == nil {
				got <- x
			}
		})
		dc.OnOpen(func() { got <- map[string]any{"type": "_open"} })
		o, _ := pc.CreateOffer(nil)
		_ = pc.SetLocalDescription(o)
		sdp := pc.LocalDescription().SDP
		signal(map[string]any{"type": "agent.offer", "link": link, "sdp": sdp, "auth": auth(k, "phone", link, sdp)})
	}
	go func() {
		for {
			_, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			var f struct {
				Type    string `json:"type"`
				Payload setup  `json:"payload"`
			}
			if json.Unmarshal(data, &f) != nil {
				continue
			}
			switch {
			case f.Type == "here" || (f.Type == "signal" && f.Payload.Type == "agent.hello"):
				offer()
			case f.Type == "signal" && f.Payload.Type == "agent.answer" && f.Payload.Link == link:
				if f.Payload.Auth != auth(k, "agent", link, f.Payload.SDP) {
					fmt.Println("call: the agent's fingerprint proof is WRONG")
					os.Exit(1)
				}
				_ = pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: f.Payload.SDP})
			case f.Type == "signal" && f.Payload.Type == "agent.ice" && f.Payload.Link == link && f.Payload.Candidate != nil && pc != nil:
				_ = pc.AddICECandidate(*f.Payload.Candidate)
			}
		}
	}()

	deadline := time.After(14 * time.Minute)
	next := func(want string, quiet time.Duration) map[string]any {
		var q <-chan time.Time
		if quiet > 0 {
			q = time.After(quiet)
		}
		for {
			select {
			case x := <-got:
				if x["type"] == want {
					return x
				}
				if x["type"] == "reply" {
					fmt.Printf("call: (the agent says) %v\n", x["reply"].(map[string]any)["text"])
				}
			case <-q:
				return nil
			case <-deadline:
				fmt.Printf("call: no %q in time\n", want)
				os.Exit(1)
			}
		}
	}
	sendDC := func(o any) { b, _ := json.Marshal(o); _ = dc.SendText(string(b)) }
	conv := "g-reactor-room"
	peter := map[string]any{"id": "a1a1a1a1a1a1a1a1", "name": "Peter"}
	ivan := map[string]any{"id": "b2b2b2b2b2b2b2b2", "name": "Ivan"}
	msg := func(id, text string, from map[string]any) map[string]any {
		return map[string]any{"type": "message", "conversation": conv, "from": from,
			"message": map[string]any{"id": id, "text": text, "at": time.Now().UTC().Format(time.RFC3339)}}
	}

	next("_open", 0)
	next("agent", 0)
	fmt.Println("call: connected; the group: Peter (owner) and Ivan")
	sendDC(map[string]any{"type": "members", "conversation": conv, "group": map[string]any{"name": "Reactor room"},
		"members": []any{peter, ivan}, "owner": peter["id"]})
	sendDC(msg("m-1", "The switch is hanging. PT-101 is stuck at 0.55 and the pump sounds normal.", ivan))
	next("ack", 0)
	if x := next("reply", 20*time.Second); x != nil {
		fmt.Println("call: FAILED: the agent answered a message that wasn't for it")
		return 1
	}
	fmt.Println("call: Ivan's message heard, not answered (right)")
	sendDC(msg("m-2", "P-301, what's your state?", peter))
	next("ack", 0)
	r := next("reply", 0)
	fmt.Printf("call: Peter asked P-301; it answered: %v\n", r["reply"].(map[string]any)["text"])

	sendDC(map[string]any{"type": "listening", "conversation": conv, "on": true, "call": "call-1", "by": peter})
	audio, err := pc.CreateDataChannel("audio", nil)
	if err != nil {
		fmt.Printf("call: no audio channel: %v\n", err)
		return 1
	}
	opened := make(chan struct{})
	audio.OnOpen(func() { close(opened) })
	<-opened
	sendA := func(o any) { b, _ := json.Marshal(o); _ = audio.SendText(string(b)) }
	sendA(map[string]any{"type": "audio.start", "conversation": conv, "stream": "st-ivan", "speaker": ivan,
		"mime": "audio/webm;codecs=opus", "at": time.Now().UTC().Format(time.RFC3339)})
	const chunk = 4000 // about a second at 32 kbit/s
	for i, seq := 0, 0; i < len(speech); i, seq = i+chunk, seq+1 {
		j := i + chunk
		if j > len(speech) {
			j = len(speech)
		}
		sendA(map[string]any{"type": "audio.chunk", "stream": "st-ivan", "seq": seq,
			"data": base64.StdEncoding.EncodeToString(speech[i:j])})
		time.Sleep(time.Second)
	}
	sendA(map[string]any{"type": "audio.end", "stream": "st-ivan", "at": time.Now().UTC().Format(time.RFC3339)})
	fmt.Println("call: Ivan's speech sent over the audio channel; listening on")
	p := next("proposal", 0)
	prop := p["proposal"].(map[string]any)
	fmt.Printf("call: the agent proposes (%v): %v\n", prop["id"], prop["text"])
	sendDC(map[string]any{"type": "listening", "conversation": conv, "on": false, "call": "call-1", "by": peter})
	sendDC(map[string]any{"type": "decision", "conversation": conv, "proposal": prop["id"], "action": "approve",
		"by": peter, "at": time.Now().UTC().Format(time.RFC3339)})
	c := next("reply", 0)
	fmt.Printf("call: Peter approved; the agent: %v\n", c["reply"].(map[string]any)["text"])
	// the technician carries it out (the demo's simulator: demo.py fix); the agent checks the readings by itself
	if f := next("reply", 6*time.Minute); f != nil {
		fmt.Printf("call: the agent's follow-up: %v\n", f["reply"].(map[string]any)["text"])
	} else {
		fmt.Println("call: FAILED: no follow-up from the agent")
		return 1
	}
	fmt.Println("call: PASSED")
	return 0
}
