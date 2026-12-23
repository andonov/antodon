# eagent-peer: build the companion (Go, pion WebRTC) into a small image.
FROM golang:1.24-alpine AS build
WORKDIR /src
COPY go.mod go.sum* ./
COPY *.go ./
RUN go mod tidy && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /eagent-peer .

FROM alpine:3.20
# ffmpeg decodes a call's audio (protocol 2.1) for transcription
RUN apk add --no-cache ffmpeg && adduser -D -u 10001 peer
COPY --from=build /eagent-peer /usr/local/bin/eagent-peer
USER peer
ENTRYPOINT ["/usr/local/bin/eagent-peer"]
