// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
package blindsignal

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/pepedd864/open-remote/internal/signal/proto"
)

type relay struct {
	mu    sync.Mutex
	rooms map[string][]*websocket.Conn
}

func newRelay(t *testing.T) (*relay, *httptest.Server) {
	r := &relay{rooms: map[string][]*websocket.Conn{}}
	server := httptest.NewTLSServer(http.HandlerFunc(r.serve))
	t.Cleanup(server.Close)
	return r, server
}

func (r *relay) others(room string, self *websocket.Conn) []*websocket.Conn {
	r.mu.Lock()
	defer r.mu.Unlock()
	var out []*websocket.Conn
	for _, c := range r.rooms[room] {
		if c != self {
			out = append(out, c)
		}
	}
	return out
}

// leave 关闭房间内所有连接，与真实站点一侧离开即断开另一侧一致。
func (r *relay) leave(room string, conn *websocket.Conn) {
	r.mu.Lock()
	peers := r.rooms[room]
	delete(r.rooms, room)
	r.mu.Unlock()
	conn.CloseNow()
	for _, peer := range peers {
		if peer != conn {
			peer.CloseNow()
		}
	}
}

func (r *relay) serve(w http.ResponseWriter, req *http.Request) {
	switch req.URL.Path {
	case "/v1/bootstrap":
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"version":1,"iceServers":[{"urls":["stun:stun.cloudflare.com:3478"]}],"turnAvailable":true}`))
		return
	case "/v1/turn":
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"iceServers":[{"urls":["turn:turn.cloudflare.com:3478?transport=udp","turn:evil.example:3478?transport=udp"],"username":"u","credential":"c"}]}`))
		return
	}
	room := strings.TrimPrefix(req.URL.Path, "/v1/room/")
	r.mu.Lock()
	full := len(r.rooms[room]) >= 2
	r.mu.Unlock()
	if full {
		http.Error(w, "room full", http.StatusTooManyRequests)
		return
	}
	conn, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	r.mu.Lock()
	r.rooms[room] = append(r.rooms[room], conn)
	peers := append([]*websocket.Conn(nil), r.rooms[room]...)
	r.mu.Unlock()
	if len(peers) == 2 {
		for _, peer := range peers {
			_ = peer.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_ready"}`))
		}
	}
	go func() {
		defer r.leave(room, conn)
		for {
			typ, data, err := conn.Read(context.Background())
			if err != nil {
				return
			}
			if typ != websocket.MessageBinary {
				continue
			}
			for _, peer := range r.others(room, conn) {
				_ = peer.Write(context.Background(), websocket.MessageBinary, data)
			}
		}
	}()
}

func siteFor(t *testing.T, server *httptest.Server) *Site {
	t.Helper()
	site, err := NewSite(server.URL, server.Client())
	if err != nil {
		t.Fatal(err)
	}
	return site
}

// joinPair 让两端同时进入房间。先进房间的一方要等对端到齐。
func joinPair(t *testing.T, ctx context.Context, server *httptest.Server, room string) (net.Conn, net.Conn) {
	t.Helper()
	type result struct {
		conn net.Conn
		err  error
	}
	first := make(chan result, 1)
	go func() {
		conn, err := siteFor(t, server).Join(ctx, room)
		first <- result{conn, err}
	}()
	a, err := siteFor(t, server).Join(ctx, room)
	if err != nil {
		t.Fatal(err)
	}
	r := <-first
	if r.err != nil {
		t.Fatal(r.err)
	}
	t.Cleanup(func() { a.Close(); r.conn.Close() })
	return a, r.conn
}

func TestRoomSeparatesKindsAndPairs(t *testing.T) {
	a, b := strings.Repeat("a", 64), strings.Repeat("b", 64)
	room := Room("session", a, b)
	if len(room) != 64 || room != Room("session", b, a) || room == Room("presence", a, b) {
		t.Fatal("room name")
	}
	if Room("presence", a, b) == Inbox("presence", a) || Inbox("session", a+"\x00"+b) == Inbox("session", a) {
		t.Fatal("inbox and pair rooms collide")
	}
}

func TestSiteRequiresHTTPSOrigin(t *testing.T) {
	room := Room("session", "a", "b")
	for _, origin := range []string{"http://sig.example.test", "https://sig.example.test/room", "https://user@sig.example.test", "https://sig.example.test?x=1", "https://sig.example.test#x", "https://sig.example.test:"} {
		if _, err := Endpoint(origin, room); err == nil {
			t.Fatalf("accepted %s", origin)
		}
	}
	if got, err := Endpoint("https://sig.example.test:8443", room); err != nil || got != "wss://sig.example.test:8443/v1/room/"+room {
		t.Fatal(got, err)
	}
	if _, err := NewSite("http://sig.example.test"); err == nil {
		t.Fatal("accepted a plain origin")
	}
	if got, err := Normalize(" HTTPS://Sig.Example.Test:443/ "); err != nil || got != "https://sig.example.test" {
		t.Fatal(got, err)
	}
	if got, err := Normalize("https://[::1]:8443"); err != nil || got != "https://[::1]:8443" {
		t.Fatal(got, err)
	}
}

func TestICEKeepsOnlyCloudflareServers(t *testing.T) {
	_, server := newRelay(t)
	t.Setenv("OPENREMOTE_BLIND_ORIGIN", server.URL)
	t.Setenv("OPENREMOTE_BLIND_TOKEN", "token")
	servers, err := siteFor(t, server).ICE(t.Context())
	if err != nil || len(servers) != 2 || len(servers[0].URLs) != 1 || servers[0].URLs[0] != stunURL {
		t.Fatal(servers, err)
	}
	if len(servers[1].URLs) != 1 || servers[1].URLs[0] != "turn:turn.cloudflare.com:3478?transport=udp" || servers[1].Username != "u" || servers[1].Credential != "c" {
		t.Fatal(servers)
	}
}

func TestICEStaysDirectWithoutToken(t *testing.T) {
	_, server := newRelay(t)
	servers, err := siteFor(t, server).ICE(t.Context())
	if err != nil || len(servers) != 1 || proto.HasTURN(servers) {
		t.Fatal(servers, err)
	}
}

func TestSanitizeDropsForeignAndCredentialFreeServers(t *testing.T) {
	for _, entry := range []proto.ICEServer{
		{URLs: []string{"stun:evil.example:3478"}},
		{URLs: []string{"turn:turn.cloudflare.com:3478?transport=udp"}},
		{URLs: []string{stunURL}, Username: "u", Credential: "c"},
	} {
		if got := Sanitize([]proto.ICEServer{entry}); len(got) != 0 {
			t.Fatalf("kept %v", entry)
		}
	}
	mixed := Sanitize([]proto.ICEServer{{URLs: []string{stunURL, "turn:turn.cloudflare.com:3478?transport=udp"}, Username: "u", Credential: "c"}})
	if len(mixed) != 1 || len(mixed[0].URLs) != 1 || mixed[0].URLs[0] != "turn:turn.cloudflare.com:3478?transport=udp" {
		t.Fatalf("credentialed record: %v", mixed)
	}
	if got := Sanitize([]proto.ICEServer{{URLs: []string{stunURL}}}); len(got) != 1 || got[0].URLs[0] != stunURL {
		t.Fatal(got)
	}
}

func TestJoinCarriesOneStream(t *testing.T) {
	_, server := newRelay(t)
	ctx := t.Context()
	room := Room("session", "a", "b")
	a, b := joinPair(t, ctx, server, room)
	third := make(chan error, 1)
	go func() {
		_, err := siteFor(t, server).Join(ctx, room)
		third <- err
	}()
	select {
	case err := <-third:
		if !errors.Is(err, ErrRoomFull) {
			t.Fatalf("third device: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("third device was neither refused nor answered")
	}
	if _, err := a.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 5)
	if _, err := io.ReadFull(b, buf); err != nil || string(buf) != "hello" {
		t.Fatal(string(buf), err)
	}
	if _, err := b.Write([]byte("world")); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(a, buf); err != nil || string(buf) != "world" {
		t.Fatal(string(buf), err)
	}
	if _, err := a.Write(make([]byte, MaxFrame+1)); err == nil {
		t.Fatal("accepted an oversized message")
	}
	a.Close()
	if _, err := io.ReadFull(b, buf); err == nil {
		t.Fatal("stream survived the peer")
	}
}

func TestDeadlinesKeepTheStream(t *testing.T) {
	_, server := newRelay(t)
	ctx := t.Context()
	alone, other := joinPair(t, ctx, server, Room("session", "a", "b"))
	_ = alone.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	var timeout net.Error
	if _, err := alone.Read(make([]byte, 4)); !errors.As(err, &timeout) || !timeout.Timeout() {
		t.Fatalf("want timeout, got %v", err)
	}
	if _, err := other.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	_ = alone.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 1)
	if _, err := io.ReadFull(alone, buf); err != nil || string(buf) != "x" {
		t.Fatal("a read timeout closed the stream", string(buf), err)
	}
	if _, err := alone.Write([]byte("y")); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(other, buf); err != nil || string(buf) != "y" {
		t.Fatal(string(buf), err)
	}
	other.Close()
	_ = alone.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := alone.Read(buf); err == nil {
		t.Fatal("stream survived the peer")
	}
	short, cancel := context.WithTimeout(ctx, 100*time.Millisecond)
	defer cancel()
	if _, err := siteFor(t, server).Join(short, Room("presence", "a", "b")); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want deadline, got %v", err)
	}
}

func TestJoinRefusesUntrustedCertificates(t *testing.T) {
	_, server := newRelay(t)
	site, err := NewSite(server.URL, http.DefaultClient)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := site.ICE(t.Context()); err == nil {
		t.Fatal("accepted an untrusted certificate")
	}
	if _, err := site.Join(t.Context(), Room("session", "a", "b")); err == nil || errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(err)
	}
}

func TestBootstrapMustNameTheExpectedServers(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"version":1,"iceServers":[{"urls":["stun:evil.example:3478"]}]}`))
	}))
	defer server.Close()
	if _, err := siteFor(t, server).ICE(t.Context()); err == nil {
		t.Fatal("accepted an unexpected STUN server")
	}
}

func TestNoticeMustBePeerReady(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_left"}`))
	}))
	defer server.Close()
	if _, err := siteFor(t, server).Join(t.Context(), Room("session", "a", "b")); !errors.Is(err, ErrNoPeer) {
		t.Fatal(err)
	}
}

func TestSiteRejectsAPeerThatLeavesBeforeReady(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		conn.CloseNow()
	}))
	defer server.Close()
	if _, err := siteFor(t, server).Join(t.Context(), Room("session", "a", "b")); !errors.Is(err, ErrNoPeer) {
		t.Fatal(err)
	}
}

func TestPeerLeftNoticeEndsTheStream(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_ready"}`))
		_, _, _ = conn.Read(context.Background())
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_left"}`))
		time.Sleep(time.Second)
	}))
	defer server.Close()
	conn, err := siteFor(t, server).Join(t.Context(), Room("session", "a", "b"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Read(make([]byte, 4)); !errors.Is(err, io.EOF) {
		t.Fatalf("want EOF, got %v", err)
	}
}

func TestUnknownNoticeIsAProtocolError(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_ready"}`))
		_, _, _ = conn.Read(context.Background())
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"other"}`))
		time.Sleep(time.Second)
	}))
	defer server.Close()
	conn, err := siteFor(t, server).Join(t.Context(), Room("session", "a", "b"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Read(make([]byte, 4)); err == nil || errors.Is(err, io.EOF) {
		t.Fatalf("want a protocol error, got %v", err)
	}
}

func TestSiteRefusesAnUnauthorizedRoom(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))
	defer server.Close()
	if _, err := siteFor(t, server).Join(t.Context(), Room("session", "a", "b")); !errors.Is(err, ErrRefused) {
		t.Fatal(err)
	}
}

func TestJoinSlotHeaderAndCloseIdleConnections(t *testing.T) {
	var nilSite *Site
	nilSite.CloseIdleConnections()

	seen := make(chan string, 4)
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		seen <- req.Header.Get("X-OpenRemote-Slot")
		conn, err := websocket.Accept(w, req, nil)
		if err != nil {
			return
		}
		_ = conn.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_ready"}`))
		time.Sleep(time.Second)
	}))
	defer server.Close()

	site := siteFor(t, server)
	site.CloseIdleConnections()
	for _, tc := range []struct{ in, want string }{
		{"0", "0"},
		{"1", "1"},
		{"", ""},
		{"2", ""},
	} {
		c, err := site.JoinSlot(t.Context(), Room("session", "a", "b"), tc.in)
		if err != nil {
			t.Fatalf("slot %q: %v", tc.in, err)
		}
		c.Close()
		if got := <-seen; got != tc.want {
			t.Fatalf("slot %q: header=%q want=%q", tc.in, got, tc.want)
		}
	}
}

func TestStreamPingLiveAndClosed(t *testing.T) {
	_, server := newRelay(t)
	a, b := joinPair(t, t.Context(), server, Room("presence", "a", "b"))
	pinger, ok := a.(interface{ Ping(context.Context) error })
	if !ok {
		t.Fatal("stream does not implement Ping")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if err := pinger.Ping(ctx); err != nil {
		t.Fatalf("ping live stream failed: %v", err)
	}
	a.Close()
	b.Close()
	if err := pinger.Ping(ctx); !errors.Is(err, net.ErrClosed) {
		t.Fatalf("ping closed stream: want net.ErrClosed, got %v", err)
	}
}

func TestStreamReadRespondsToUpdatedDeadline(t *testing.T) {
	_, server := newRelay(t)
	a, b := joinPair(t, t.Context(), server, Room("deadline", "a", "b"))
	defer a.Close()
	defer b.Close()

	result := make(chan error, 1)
	go func() {
		_, err := a.Read(make([]byte, 1))
		result <- err
	}()
	time.Sleep(40 * time.Millisecond)
	_ = a.SetReadDeadline(time.Now().Add(20 * time.Millisecond))

	select {
	case err := <-result:
		var ne net.Error
		if !errors.As(err, &ne) || !ne.Timeout() {
			t.Fatalf("expected timeout error, got %v", err)
		}
	case <-time.After(200 * time.Millisecond):
		t.Fatal("blocked Read did not wake on updated read deadline")
	}

	// Past deadline via SetDeadline returns immediately.
	_ = a.SetDeadline(time.Now().Add(-time.Millisecond))
	if _, err := a.Read(make([]byte, 1)); err == nil {
		t.Fatal("expected immediate timeout error for past deadline")
	} else if ne, ok := err.(net.Error); !ok || !ne.Timeout() {
		t.Fatalf("expected timeout error, got %v", err)
	}
}
