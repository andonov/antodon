# eagent-peer: chat with eAgent's instances from your phone, with no public address

The companion for the Averato Messenger's peer protocol (version 2). It runs beside eAgent on the same computer and
carries each paired chat over a direct, encrypted WebRTC data channel to the person's phone. It needs no open
port, no domain and no certificate. Pair an instance first: `/averato pair <code>` in eAgent's prompt, with the
code the messenger shows under **On my computer**.

```sh
docker build -t eagent-peer tools/peer
docker run -d --network host -e EAGENT_URL=http://127.0.0.1:8080 -e EAGENT_API_TOKEN=... eagent-peer
```

or, with the quickstart: `docker compose --profile averato up -d`.

| setting | |
|---|---|
| `EAGENT_URL` | eAgent, default `http://127.0.0.1:8080` |
| `EAGENT_API_TOKEN` or `EAGENT_TOKEN_FILE` | the operator's token: it reads the pairings |
| `AVERATO_RV_URL` | the meeting point, default `wss://averato.com/ws/rv`; the test city: `wss://test-city.averato.com/ws/rv` |
| `WHISPER_URL` | an OpenAI-compatible speech-to-text server (such as `http://127.0.0.1:8093/v1`), to listen to calls; without it the agent hears group messages only |
| `WHISPER_MODEL`, `WHISPER_LANGUAGE` | its model (default `whisper-large-v3-turbo`), and the call's language (such as `en`; default detected) |

**How it works.**
- **Meeting:** for each pairing it joins Averato's meeting point under the day's meeting ID, computed from the
  pairing secret, as the phone does. It answers the phone's offer once the phone's fingerprint proof checks out,
  and proves its own.
- **Messages:** what the phone says goes to eAgent's Averato API on this computer, as the pairing's key. eAgent's
  answers, alerts and approval requests go back over the channel.
- **Away:** when the phone is away and a reply is waiting, it sends a wake.
- **Groups and calls (2.1):** it passes on the group's members, listening, and the owner's decisions, and shows the
  agent's proposals as cards. A call's audio comes over a second channel, `audio`, one stream per speaker. It is
  decoded as it arrives (ffmpeg), cut into sentences at pauses, and transcribed (`WHISPER_URL`). Each sentence's audio
  is dropped once it is transcribed.

Run it with `--network host`: the host's IPv6, and no extra NAT, give the phone its best chance of a direct
connection.

**Testing.**
- `go test ./...` checks the protocol against values from Averato's reference agent.
- `eagent-peer test-call <code> <speech.webm>` plays the owner's phone in a group call: members, a message not for the
  agent, a question to it, the speech as one speaker's audio, the proposal, the approval and the follow-up.
- `eagent-peer test-phone` plays the phone through a real meeting point: it shows a pairing code, waits for the
  agent, makes the offer, checks the agent's proof, and chats. Pair the code it prints with an instance, start the
  companion, and it ends with `PASSED`. With `PQ=1` it also runs the post-quantum layer (below): every frame after
  `pq.ct` sealed, both ways.

**The post-quantum layer** (protocol 2.2, `AGENT_PEER_PROTOCOL.md` §8.2; `pq.go`):
- **Why:** DTLS's key exchange is classical, so a recording of today's traffic could be broken later by a quantum
  computer.
- **The exchange:** when the phone sends `pq.hello` (an ML-KEM-768 encapsulation key), the companion answers `pq.ct`.
- **The keys:** both sides derive one AES-256-GCM key per direction and channel (`agent`, `audio`) with HKDF-SHA256,
  salted with the pairing secret, and bound to the link and both DTLS fingerprints.
- **The frames:** from then on, every frame is sealed and numbered. A frame out of order, repeated, altered or plain
  closes the connection.
- **Older phones:** a phone that doesn't send `pq.hello` gets version 2.1, unchanged.
- **The code:** Go's standard library, `crypto/mlkem`, `crypto/hkdf` and `crypto/aes`.
