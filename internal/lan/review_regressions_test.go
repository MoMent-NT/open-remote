// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestReviewLateProbePreservesNewPairing(t *testing.T) {
	for _, replyKind := range []string{"probe", "unpaired"} {
		t.Run(replyKind, func(t *testing.T) {
			a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
			pairFixtures(t, a, b, true)
			b.forget(a.self.ID)

			ln, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			old := make(chan hello, 1)
			resume := make(chan struct{})
			res := make(chan error, 1)
			go func() {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				cfg := &tls.Config{
					MinVersion:     tls.VersionTLS13,
					NextProtos:     []string{protocol},
					ClientAuth:     tls.RequireAnyClientCert,
					Certificates:   []tls.Certificate{b.cert},
				}
				_ = b.runConn(tls.Server(c, cfg), localWait, func(w *wire) error {
					var h hello
					if err := w.read(&h); err != nil {
						return err
					}
					old <- h
					<-resume
					if replyKind == "unpaired" {
						return w.write(hello{Kind: "unpaired"})
					}
					return w.write(hello{Kind: "probe", Device: b.self, Trusted: false})
				})
			}()
			go func() { res <- a.discover(command{Kind: "probe", Address: ln.Addr().String()}) }()
			select {
			case g := <-old:
				pairFixtures(t, b, a, true)
				a.mu.Lock()
				l := a.blind.links[b.self.ID]
				a.mu.Unlock()
				if l == nil || l.room == g.Room || !g.Trusted {
					t.Fatal("new room expected")
				}
				close(resume)
				<-res
				if _, paired := a.peer(b.self.ID); !paired {
					t.Fatalf("late %s probe removed A's new pairing", replyKind)
				}
				if _, back := b.peer(a.self.ID); !back {
					t.Fatalf("late %s probe removed B's new pairing", replyKind)
				}
			case <-time.After(4 * time.Second):
				t.Fatal("timeout waiting for old probe")
			}
		})
	}
}

func TestReviewUnpairDoesNotCancelUnrelatedConfirmation(t *testing.T) {
	a, b, c := fixtureFor(t, "a"), fixtureFor(t, "b"), fixtureFor(t, "c")
	pairFixtures(t, a, b, true)

	result := make(chan error, 1)
	go func() { result <- a.discover(command{Kind: "pair", Device: c.self, Address: c.address}) }()
	x, y := a.event(t, "confirm"), c.event(t, "confirm")

	b.forget(a.self.ID, a.address)
	a.event(t, "unpaired")

	for f, e := range map[fixture]event{a: x, c: y} {
		f.mu.Lock()
		if ch := f.pending[e["id"].(string)]; ch != nil {
			ch <- true
		}
		f.mu.Unlock()
	}
	select {
	case err := <-result:
		if err != nil {
			t.Fatalf("pair A-C failed after B forgot A: %v", err)
		}
	case <-time.After(4 * time.Second):
		t.Fatal("timed out waiting for A-C pairing")
	}
	if _, ok := a.peer(c.self.ID); !ok {
		t.Fatal("expected A to remain paired with C")
	}
	if _, ok := c.peer(a.self.ID); !ok {
		t.Fatal("expected C to remain paired with A")
	}
}

func fixtureWithAck(t *testing.T, id string) fixture {
	t.Helper()
	events := make(chan event, 64)
	n, err := newNode(t.Context(), command{
		Device:    Device{ID: strings.Repeat(id, 32), Name: "desktop " + id, Platform: "windows"},
		Seed:      hex.EncodeToString(randBytes()),
		Visible:   true,
		AckUnpair: true,
	}, func(e event) { events <- e })
	if err != nil {
		t.Fatal(err)
	}
	n.allowed, n.routable = net.IP.IsLoopback, routable
	server := httptest.NewServer(http.HandlerFunc(n.bridge))
	t.Cleanup(server.Close)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close(); n.close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go n.serve(c)
		}
	}()
	return fixture{n, events, server.URL, ln.Addr().String()}
}

func TestReviewRemoteUnpairWaitsForPersistenceAck(t *testing.T) {
	t.Run("persisted_true_acknowledges", func(t *testing.T) {
		a, b := fixtureFor(t, "a"), fixtureWithAck(t, "b")
		pairFixtures(t, a, b, true)

		a.forget(b.self.ID, b.address)
		ev := b.event(t, "unpaired")
		ref, ok := ev["ref"].(string)
		if !ok || ref == "" {
			t.Fatalf("expected unpaired event with ref, got %+v", ev)
		}
		select {
		case e := <-a.events:
			if e["kind"] == "revoked-done" {
				t.Fatal("sender marked revoked-done before persistence ack")
			}
		case <-time.After(150 * time.Millisecond):
		}
		b.mu.Lock()
		ch := b.replies[ref]
		b.mu.Unlock()
		if ch == nil {
			t.Fatalf("missing reply channel for %s", ref)
		}
		ch <- json.RawMessage("true")
		a.event(t, "revoked-done")
	})

	t.Run("persisted_false_does_not_acknowledge", func(t *testing.T) {
		a, b := fixtureFor(t, "a"), fixtureWithAck(t, "b")
		pairFixtures(t, a, b, true)

		a.forget(b.self.ID, b.address)
		ev := b.event(t, "unpaired")
		ref, _ := ev["ref"].(string)
		b.mu.Lock()
		ch := b.replies[ref]
		b.mu.Unlock()
		if ch == nil {
			t.Fatalf("missing reply channel for %s", ref)
		}
		ch <- json.RawMessage("false")

		deadline := time.After(300 * time.Millisecond)
		for {
			select {
			case e := <-a.events:
				if e["kind"] == "revoked-done" {
					t.Fatal("sender must not receive revoked-done when persistence failed")
				}
			case <-deadline:
				a.mu.Lock()
				_, stillRevoked := a.revoked[b.self.ID]
				a.mu.Unlock()
				if !stillRevoked {
					t.Fatal("expected sender to retain revoked entry when persistence failed")
				}
				return
			}
		}
	})
}

func TestReviewStopLinkConcurrentSafe(t *testing.T) {
	a := fixtureFor(t, "a")
	l := &blindLink{room: strings.Repeat("1", 64)}
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 100 {
				a.stopLink(l)
			}
		}()
	}
	wg.Wait()
}
