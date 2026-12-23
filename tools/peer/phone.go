package main

// test-phone: the messenger's side of the protocol, for testing the companion end to end through the real
// meeting point. It shows a pairing code (or takes one), waits for the agent, makes the offer, checks the
// agent's proof, and then chats: the agent's card, a message (ack and answer), the same message again (ack,
// no second answer), and a sync.
//
//	eagent-peer test-phone [code] [message]
//
// PHONE_SCRIPT=1: for end-to-end tests driven by another program. Every frame the phone receives from the agent
// is printed as one line, "frame: <json>"; once the channel (and, with PQ=1, the post-quantum layer) is up, it
// prints "phone: ready" and sends every JSON line it reads on stdin to the agent as a frame.

import (
	"bufio"
	"crypto/mlkem"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

func testPhone(rv string, args []string) int {
	var k []byte
	if len(args) > 0 && args[0] != "" {
		var err error
		if k, err = parseCode(args[0]); err != nil {
			log.Print(err)
			return 2
		}
	} else {
		k = make([]byte, 16)
		_, _ = rand.Read(k)
	}
	text := "Hello from the test phone. What are you?"
	if len(args) > 1 {
		text = args[1]
	}
	fmt.Printf("pairing code: %s\n", codeOf(k))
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

	got := make(chan map[string]any, 256)
	script := os.Getenv("PHONE_SCRIPT") == "1"
	var outMu sync.Mutex
	printFrame := func(x map[string]any) {
		if !script {
			return
		}
		b, _ := json.Marshal(x)
		outMu.Lock()
		fmt.Printf("frame: %s\n", b)
		outMu.Unlock()
	}
	// PQ=1: the phone's side of the post-quantum layer (version 2.2, pq.go)
	usePQ := os.Getenv("PQ") == "1"
	var pqMu sync.Mutex
	var pqDK *mlkem.DecapsulationKey768
	var pqK *pqKeys
	var phoneFp, agentFp string
	var pc *webrtc.PeerConnection
	var dc *webrtc.DataChannel
	link := fmt.Sprintf("link-%d", time.Now().UnixNano())
	offer := func() {
		if pc != nil {
			return
		}
		pc, _ = webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: stun})
		pc.OnICECandidate(func(c *webrtc.ICECandidate) {
			if c != nil {
				signal(map[string]any{"type": "agent.ice", "link": link, "candidate": c.ToJSON()})
			}
		})
		ordered := true
		dc, _ = pc.CreateDataChannel("agent", &webrtc.DataChannelInit{Ordered: &ordered})
		dc.OnMessage(func(m webrtc.DataChannelMessage) {
			pqMu.Lock()
			pk := pqK
			pqMu.Unlock()
			data := m.Data
			if pk != nil {
				text, err := pk.open(data)
				if err != nil {
					got <- map[string]any{"type": "_pq_refused"}
					return
				}
				data = text
			}
			var x map[string]any
			if json.Unmarshal(data, &x) != nil {
				return
			}
			if pk == nil && x["type"] == "pq.ct" && pqDK != nil {
				ct, _ := base64.StdEncoding.DecodeString(fmt.Sprint(x["ct"]))
				shared, err := pqDK.Decapsulate(ct)
				if err != nil {
					got <- map[string]any{"type": "_pq_refused"}
					return
				}
				ks, _ := pqChannelKeys(shared, k, link, phoneFp, agentFp, "phone", "agent")
				pqMu.Lock()
				pqK = ks
				pqMu.Unlock()
				got <- map[string]any{"type": "_pq_on"}
				return
			}
			if pk == nil && usePQ && x["type"] != "agent" && x["type"] != "membership" {
				got <- map[string]any{"type": "_plain_after_hello", "frame": x}
			}
			printFrame(x)
			got <- x
		})
		dc.OnOpen(func() { got <- map[string]any{"type": "_open"} })
		o, _ := pc.CreateOffer(nil)
		_ = pc.SetLocalDescription(o)
		sdp := pc.LocalDescription().SDP
		phoneFp = fingerprint(sdp)
		signal(map[string]any{"type": "agent.offer", "link": link, "sdp": sdp, "auth": auth(k, "phone", link, sdp)})
		fmt.Println("phone: offer sent")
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
					fmt.Println("phone: the agent's fingerprint proof is WRONG")
					os.Exit(1)
				}
				fmt.Println("phone: the agent's answer, its fingerprint proved")
				agentFp = fingerprint(f.Payload.SDP)
				_ = pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: f.Payload.SDP})
			case f.Type == "signal" && f.Payload.Type == "agent.ice" && f.Payload.Link == link && f.Payload.Candidate != nil:
				if pc != nil {
					_ = pc.AddICECandidate(*f.Payload.Candidate)
				}
			}
		}
	}()
	go func() {
		for range time.Tick(25 * time.Second) {
			_ = ws.WriteMessage(websocket.TextMessage, []byte("ping"))
		}
	}()

	deadline := time.After(5 * time.Minute)
	next := func(want string) map[string]any {
		for {
			select {
			case x := <-got:
				if x["type"] == want {
					return x
				}
				if x["type"] == "error" {
					fmt.Printf("phone: an error from the agent: %v\n", x)
				}
			case <-deadline:
				fmt.Printf("phone: no %q in time\n", want)
				os.Exit(1)
			}
		}
	}
	sendDC := func(o any) {
		b, _ := json.Marshal(o)
		pqMu.Lock()
		pk := pqK
		pqMu.Unlock()
		if pk != nil {
			b = pk.seal(b)
		}
		_ = dc.SendText(string(b))
	}

	next("_open")
	fmt.Println("phone: data channel open")
	var card map[string]any
	if usePQ {
		dk, _ := mlkem.GenerateKey768()
		pqDK = dk
		sendDC(map[string]any{"type": "pq.hello", "ek": base64.StdEncoding.EncodeToString(dk.EncapsulationKey().Bytes())})
		// the card may come before pq.ct (plain), or after it (sealed)
		for card == nil || pqK == nil {
			select {
			case x := <-got:
				switch x["type"] {
				case "agent":
					card = x
				case "_pq_on":
					fmt.Println("phone: post-quantum layer on (ML-KEM-768, AES-256-GCM)")
				case "_pq_refused", "_plain_after_hello":
					fmt.Printf("phone: FAILED: %v\n", x)
					return 1
				}
			case <-deadline:
				fmt.Println("phone: FAILED: no pq.ct in time")
				return 1
			}
		}
	} else {
		card = next("agent")
	}
	fmt.Printf("phone: the agent: %v (%v)\n", card["name"], card["title"])
	if script {
		fmt.Println("phone: ready")
		in := bufio.NewScanner(os.Stdin)
		in.Buffer(make([]byte, 1<<20), 4<<20)
		go func() {
			for range got { // the frames are printed as they come; drain the channel
			}
		}()
		for in.Scan() {
			var f map[string]any
			if json.Unmarshal(in.Bytes(), &f) != nil {
				fmt.Println("phone: not a JSON frame on stdin")
				continue
			}
			sendDC(f)
		}
		return 0
	}
	msg := map[string]any{"type": "message", "conversation": "c-phone-test",
		"message": map[string]any{"id": "m-1", "text": text, "at": time.Now().UTC().Format(time.RFC3339)},
		"from":    map[string]any{"name": "Test phone"}}
	sendDC(msg)
	ack := next("ack")
	fmt.Printf("phone: ack for %v\n", ack["id"])
	r := next("reply")
	fmt.Printf("phone: reply: %v\n", r["reply"].(map[string]any)["text"])
	sendDC(msg) // the same id again: acknowledged, not answered twice
	next("ack")
	sendDC(map[string]any{"type": "sync", "conversation": "c-phone-test"})
	rs := next("replies")
	n := len(rs["replies"].([]any))
	fmt.Printf("phone: sync: %d repl(ies)\n", n)
	if n != 1 {
		fmt.Println("phone: FAILED: the repeated message was answered again")
		return 1
	}
	fmt.Println("phone: PASSED")
	return 0
}
