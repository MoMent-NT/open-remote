// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
package lan

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"github.com/pepedd864/open-remote/internal/blindsignal"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/pepedd864/open-remote/internal/rtc"
	sig "github.com/pepedd864/open-remote/internal/signal/client"
	"github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

// blindRelay 是只转发字节的会合站点。
type blindRelay struct {
	mu     sync.Mutex
	rooms  map[string][]*websocket.Conn
	slots  map[string]map[*websocket.Conn]string
	frozen map[*websocket.Conn]bool
	codes  map[string]blindsignal.Invitation
}

func newBlindRelay(t *testing.T) (*blindRelay, *httptest.Server) {
	r := &blindRelay{
		rooms:  map[string][]*websocket.Conn{},
		slots:  map[string]map[*websocket.Conn]string{},
		frozen: map[*websocket.Conn]bool{},
	}
	server := httptest.NewTLSServer(http.HandlerFunc(r.serve))
	t.Cleanup(server.Close)
	return r, server
}

func (r *blindRelay) freezeRoomConn(room, slot string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for c, s := range r.slots[room] {
		if s == slot {
			r.frozen[c] = true
		}
	}
}

func (r *blindRelay) others(room string, self *websocket.Conn) []*websocket.Conn {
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

func (r *blindRelay) closeRoom(room string, source *websocket.Conn) {
	r.mu.Lock()
	peers := r.rooms[room]
	if !slices.Contains(peers, source) {
		r.mu.Unlock()
		return
	}
	delete(r.rooms, room)
	delete(r.slots, room)
	r.mu.Unlock()
	for _, peer := range peers {
		if peer != source {
			_ = peer.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_left"}`))
		}
		peer.CloseNow()
	}
}

func (r *blindRelay) serve(w http.ResponseWriter, req *http.Request) {
	if strings.HasPrefix(req.URL.Path, "/v1/codes/") {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.codes == nil {
			r.codes = map[string]blindsignal.Invitation{}
		}
		var body struct {
			blindsignal.Invitation
			Code string
		}
		if json.NewDecoder(req.Body).Decode(&body) != nil {
			w.WriteHeader(400)
			return
		}
		if req.URL.Path == "/v1/codes/create" {
			code := "01234567"
			if body.Temporary {
				code += "8"
			}
			r.codes[code] = body.Invitation
			json.NewEncoder(w).Encode(map[string]string{"code": code})
			return
		}
		inv, ok := r.codes[body.Code]
		if !ok || req.URL.Path == "/v1/codes/cancel" && body.Ticket != inv.Ticket {
			w.WriteHeader(404)
			return
		}
		delete(r.codes, body.Code)
		json.NewEncoder(w).Encode(inv)
		return
	}
	if req.URL.Path == "/v1/bootstrap" {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"version":1,"iceServers":[{"urls":["stun:stun.cloudflare.com:3478"]}],"turnAvailable":false}`))
		return
	}
	room := strings.TrimPrefix(req.URL.Path, "/v1/room/")
	slot := req.Header.Get("X-OpenRemote-Slot")
	if slot != "0" && slot != "1" {
		slot = ""
	}
	var evicted []*websocket.Conn
	r.mu.Lock()
	if slot != "" {
		var victim *websocket.Conn
		for c, s := range r.slots[room] {
			if s == slot {
				victim = c
				break
			}
		}
		if victim != nil {
			evicted = append([]*websocket.Conn(nil), r.rooms[room]...)
			delete(r.rooms, room)
			delete(r.slots, room)
		}
	}
	full := len(r.rooms[room]) >= 2
	r.mu.Unlock()
	for _, peer := range evicted {
		_ = peer.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_left"}`))
		peer.CloseNow()
	}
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
	if slot != "" {
		if r.slots[room] == nil {
			r.slots[room] = map[*websocket.Conn]string{}
		}
		r.slots[room][conn] = slot
	}
	peers := append([]*websocket.Conn(nil), r.rooms[room]...)
	r.mu.Unlock()
	if len(peers) == 2 {
		for _, peer := range peers {
			_ = peer.Write(context.Background(), websocket.MessageText, []byte(`{"type":"peer_ready"}`))
		}
	}
	go func() {
		defer func() {
			r.mu.Lock()
			frozen := r.frozen[conn]
			delete(r.frozen, conn)
			r.mu.Unlock()
			if !frozen {
				r.closeRoom(room, conn)
			}
		}()
		for {
			typ, data, err := conn.Read(context.Background())
			if err != nil {
				return
			}
			r.mu.Lock()
			frozen := r.frozen[conn]
			r.mu.Unlock()
			if frozen || typ != websocket.MessageBinary {
				continue
			}
			for _, peer := range r.others(room, conn) {
				_ = peer.Write(context.Background(), websocket.MessageBinary, data)
			}
		}
	}()
}

func blindFixture(t *testing.T, id, platform string, host bool) fixture {
	t.Helper()
	events := make(chan event, 64)
	n, err := newNode(t.Context(), command{Device: Device{ID: strings.Repeat(id, 32), Name: "device " + id, Platform: platform}, Seed: hex.EncodeToString(randBytes()), Visible: true, Host: host}, func(e event) { events <- e })
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(n.bridge))
	t.Cleanup(func() { server.Close(); n.close() })
	return fixture{n, events, server.URL, ""}
}

func enableBlind(t *testing.T, f fixture, server *httptest.Server) {
	t.Helper()
	if err := f.startBlind(server.URL, server.Client()); err != nil {
		t.Fatal(err)
	}
}

func waitBlind(t *testing.T, f fixture, id, kind string) event {
	t.Helper()
	deadline := time.After(25 * time.Second)
	for {
		select {
		case e := <-f.events:
			if e["kind"] == "blind-error" && kind != "blind-error" {
				t.Fatalf("waiting for %s: %v", kind, e["reason"])
			}
			if e["kind"] == kind && (id == "" || e["id"] == id) {
				return e
			}
		case <-deadline:
			t.Fatal("missing", kind)
		}
	}
}

// blindInvitation 让 b 开启一次性邀请并返回邀请内容。
func blindInvitation(t *testing.T, b fixture) command {
	t.Helper()
	b.blindInviteShow(true)
	invite := waitBlind(t, b, "", "blind-invite")
	return command{Ticket: invite["ticket"].(string), Device: Device{Pin: invite["pin"].(string)}}
}

// blindPairWith 让 a 持邀请与 b 完成配对。
func blindPairWith(t *testing.T, a, b fixture, invitation command) {
	t.Helper()
	a.blindPair(invitation)
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")
	if x["code"] != y["code"] || len(x["code"].(string)) != 6 {
		t.Fatal("comparison mismatch")
	}
	a.mu.Lock()
	a.pending[x["id"].(string)] <- true
	a.mu.Unlock()
	b.mu.Lock()
	b.pending[y["id"].(string)] <- true
	b.mu.Unlock()
	waitBlind(t, a, "", "paired")
	waitBlind(t, b, "", "paired")
}

func blindPair(t *testing.T, a, b fixture) {
	t.Helper()
	blindPairWith(t, a, b, blindInvitation(t, b))
	requirePresence(t, a, b, true)
	requirePresence(t, b, a, hostPlatform(a.self.Platform))
}

func requirePresence(t *testing.T, f, peer fixture, online bool) {
	t.Helper()
	e := waitBlind(t, f, peer.self.ID, "blind-presence")
	f.mu.Lock()
	origin := f.blind.origin
	f.mu.Unlock()
	if e["online"] != online || e["origin"] != origin {
		t.Fatalf("unexpected presence for %s: %v", peer.self.ID, e["online"])
	}
}

func TestBlindRoomRequiresMutualTrust(t *testing.T) {
	a, b, c := fixtureFor(t, "a"), fixtureFor(t, "b"), fixtureFor(t, "c")
	pairFixtures(t, a, b, true)
	probe := func(from fixture) hello {
		t.Helper()
		var response hello
		err := from.dial(b.address, false, func(w *wire) error {
			if err := w.write(hello{Kind: "probe", Device: from.self, Target: b.self.ID, Trusted: true}); err != nil {
				return err
			}
			return w.read(&response)
		})
		if err != nil {
			t.Fatal(err)
		}
		return response
	}
	if got := probe(c); got.Room != "" || got.Trusted {
		t.Fatal("stranger learned a room")
	}
	if got := probe(a); !validKey.MatchString(got.Room) || !got.Trusted {
		t.Fatal("paired peer did not receive its room")
	}
	b.forget(a.self.ID)
	if got := probe(a); got.Room != "" || got.Trusted {
		t.Fatal("revoked peer learned a room")
	}
}

func TestBlindLegacyPairUpgradesOnAuthenticatedLAN(t *testing.T) {
	a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
	pairFixtures(t, a, b, true)
	for _, f := range []fixture{a, b} {
		f.mu.Lock()
		clear(f.blind.links)
		f.mu.Unlock()
	}
	if err := a.discover(command{Kind: "probe", Address: b.address}); err != nil {
		t.Fatal(err)
	}
	x, y := a.event(t, "blind-room"), b.event(t, "blind-room")
	if x["room"] != y["room"] || !validKey.MatchString(x["room"].(string)) {
		t.Fatal("legacy room mismatch")
	}
}

func TestBlindPairingCarriesKeysAndPresence(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)
	if !validKey.MatchString(a.blind.links[b.self.ID].room) || a.blind.links[b.self.ID].room != b.blind.links[a.self.ID].room {
		t.Fatal("pair binding mismatch")
	}
	b.forget(a.self.ID)
	requirePresence(t, a, b, false)
	if b.blind.links[a.self.ID] != nil {
		t.Fatal("revoked room remained active")
	}
}

func TestBlindPresenceSurvivesEitherMobilePinOrder(t *testing.T) {
	for _, platform := range []string{"ios", "android"} {
		t.Run(platform, func(t *testing.T) {
			_, server := newBlindRelay(t)
			phone, pc := blindFixture(t, "a", platform, false), blindFixture(t, "b", "windows", true)
			if (phone.self.Pin < pc.self.Pin) != (platform == "ios") {
				phone.cert, pc.cert = pc.cert, phone.cert
				phone.self.Pin, pc.self.Pin = pc.self.Pin, phone.self.Pin
			}
			enableBlind(t, phone, server)
			enableBlind(t, pc, server)
			phone.blindInviteShow(true)
			if phone.blind.invite != nil {
				t.Fatal("controller advertised an invitation")
			}
			blindPair(t, phone, pc)
			pc.configureBlind("")
			requirePresence(t, phone, pc, false)
			enableBlind(t, pc, server)
			requirePresence(t, phone, pc, true)
		})
	}
}

func TestBlindSessionRunsOverTheRendezvous(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	testBlindSession(t, a, b, false)
}

func TestBlindPairedSessionNetworkChange(t *testing.T) {
	for _, finish := range []string{"end", "disconnect", "forget"} {
		t.Run(finish, func(t *testing.T) {
			relay, server := newBlindRelay(t)
			a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
			enableBlind(t, a, server)
			enableBlind(t, b, server)
			blindPair(t, a, b)
			p, _ := a.peer(b.self.ID)
			exerciseDesktopChange(t, a, b, false, p.token, false, relay, finish)
		})
	}
}

func TestBlindLiveSite(t *testing.T) {
	origin := os.Getenv("OPENREMOTE_TEST_BLIND_ORIGIN")
	if origin == "" {
		t.Skip("未指定线上测试站点")
	}
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	for _, f := range []fixture{a, b} {
		if err := f.startBlind(origin); err != nil {
			t.Fatal(err)
		}
	}
	testBlindSession(t, a, b, true)
}

func TestBlindLiveTemporary(t *testing.T) {
	origin := os.Getenv("OPENREMOTE_TEST_BLIND_ORIGIN")
	if origin == "" {
		t.Skip("未指定线上测试站点")
	}
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	for _, f := range []fixture{a, b} {
		if err := f.startBlind(origin); err != nil {
			t.Fatal(err)
		}
	}
	testTemporaryDesktop(t, a, b, true)
}

func TestBlindShareDeclined(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	b.showBlindCode(true, true)
	e := waitBlind(t, b, "", "blind-invite")
	a.blindPair(command{Code: e["code"].(string)})
	y := waitBlind(t, b, "", "confirm")
	b.mu.Lock()
	b.pending[y["id"].(string)] <- false
	b.mu.Unlock()
	waitBlind(t, b, "", "blind-error")
	waitBlind(t, a, "", "blind-error")
	if _, err := a.blind.site.RedeemCode(t.Context(), e["code"].(string)); err != blindsignal.ErrInvalidCode {
		t.Fatal("replay", err)
	}
	for _, f := range []fixture{a, b} {
		f.mu.Lock()
		defer f.mu.Unlock()
		if len(f.peers) != 0 || f.blind.share != nil {
			t.Fatal("declined but authorized")
		}
	}
}

func TestBlindSharePrivileges(t *testing.T) {
	def := defaultSharePermissions()
	if !def.Clipboard || !def.Audio || def.Files || def.Microphone || def.Gamepad {
		t.Fatalf("unexpected default share permissions: %+v", def)
	}
	for _, m := range []message{{Mode: proto.ModeFiles, Files: true}, {Mode: proto.ModeTerminal}, {Mode: proto.ModeView}, {Mode: proto.ModeControl, Files: true}} {
		if shareGrant(m, def) {
			t.Fatalf("unexpected default share privilege for %+v", m)
		}
	}
	for _, m := range []message{{Mode: proto.ModeControl}, {Mode: proto.ModeControl, Audio: true}, {Mode: proto.ModeControl, Clipboard: true}, {Mode: proto.ModeControl, Audio: true, Clipboard: true}} {
		if !shareGrant(m, def) {
			t.Fatalf("default share should allow %+v", m)
		}
	}
	none := SharePermissions{}
	for _, m := range []message{{Mode: proto.ModeFiles, Files: true}, {Mode: proto.ModeTerminal}, {Mode: proto.ModeControl, Files: true}, {Mode: proto.ModeControl, Audio: true}, {Mode: proto.ModeControl, Clipboard: true}} {
		if shareGrant(m, none) {
			t.Fatalf("empty share perms should deny %+v", m)
		}
	}
	if !shareGrant(message{Mode: proto.ModeControl}, none) {
		t.Fatal("control should remain allowed when extra perms are off")
	}
	withFiles := SharePermissions{Files: true}
	if !shareGrant(message{Mode: proto.ModeFiles, Files: true}, withFiles) {
		t.Fatal("files should be allowed when perms.Files is true")
	}
	if shareGrant(message{Mode: proto.ModeFiles, Files: true, Audio: true}, withFiles) || shareGrant(message{Mode: proto.ModeControl, Files: true}, withFiles) {
		t.Fatal("files permission must not widen unrelated modes or flags")
	}
}

func TestBlindSharePermissionsSync(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	want := SharePermissions{Clipboard: false, Audio: true, Files: true, Microphone: true, Gamepad: false}
	b.mu.Lock()
	b.blind.sharePerms = want
	b.mu.Unlock()
	b.showBlindCode(true, true)
	e := waitBlind(t, b, "", "blind-invite")
	a.blindPair(command{Code: e["code"].(string)})
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")
	for i, f := range []fixture{a, b} {
		f.mu.Lock()
		f.pending[[]event{x, y}[i]["id"].(string)] <- true
		f.mu.Unlock()
	}
	sv := waitBlind(t, a, "", "blind-shared")
	sh := waitBlind(t, b, "", "blind-shared")
	if sv["permissions"] != want || sh["permissions"] != want {
		t.Fatalf("permissions mismatch: viewer=%+v host=%+v want=%+v", sv["permissions"], sh["permissions"], want)
	}
	a.configureBlind("")
	b.configureBlind("")
	a.mu.Lock()
	aShare := a.blind.share
	a.mu.Unlock()
	b.mu.Lock()
	bShare := b.blind.share
	b.mu.Unlock()
	if aShare == nil || bShare == nil || aShare.ctx.Err() != nil || bShare.ctx.Err() != nil {
		t.Fatal("configureBlind(\"\") interrupted active temporary share")
	}
	a.endShare(aShare)
	b.endShare(bShare)
	waitBlind(t, a, "", "blind-share-ended")
	waitBlind(t, b, "", "blind-share-ended")
}

func testBlindSession(t *testing.T, a, b fixture, live bool) {
	blindPair(t, a, b)
	p, _ := a.peer(b.self.ID)
	exerciseDesktop(t, a, b, live, p.token, false)
}

func TestBlindNumericBinding(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	b.showBlindCode(true, false)
	e := waitBlind(t, b, "", "blind-invite")
	if e["code"] != "01234567" || e["temporary"] != false {
		t.Fatal("bad pairing code")
	}
	blindPairWith(t, a, b, command{Code: e["code"].(string)})
	requirePresence(t, a, b, true)
}

func TestBlindTemporaryDesktop(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	testTemporaryDesktop(t, a, b, false)
}
func testTemporaryDesktop(t *testing.T, a, b fixture, live bool) {
	b.showBlindCode(true, true)
	e := waitBlind(t, b, "", "blind-invite")
	if len(e["code"].(string)) != 9 || e["temporary"] != true || e["ticket"] != nil {
		t.Fatal("bad share code")
	}
	a.blindPair(command{Code: e["code"].(string)})
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")
	if x["code"] != y["code"] || x["temporary"] != true || y["temporary"] != true {
		t.Fatal("share mismatch")
	}
	if _, err := a.blind.site.RedeemCode(t.Context(), e["code"].(string)); err != blindsignal.ErrInvalidCode {
		t.Fatal("replay", err)
	}
	for i, f := range []fixture{a, b} {
		f.mu.Lock()
		f.pending[[]event{x, y}[i]["id"].(string)] <- true
		f.mu.Unlock()
	}
	viewer := waitBlind(t, a, "", "blind-shared")
	waitBlind(t, b, "", "blind-shared")
	b.blindInviteShow(false)
	exerciseDesktop(t, a, b, live, viewer["token"].(string), true)
	for _, f := range []fixture{a, b} {
		waitBlind(t, f, "", "blind-share-ended")
		f.mu.Lock()
		defer f.mu.Unlock()
		if len(f.peers)+len(f.blind.links)+len(f.automatic) != 0 || f.blind.share != nil {
			t.Fatal("share persisted")
		}
	}
}
func exerciseDesktop(t *testing.T, a, b fixture, live bool, access string, temporary bool) {
	t.Helper()
	exerciseDesktopChange(t, a, b, live, access, temporary, nil, "")
}

func exerciseDesktopChange(t *testing.T, a, b fixture, live bool, access string, temporary bool, relay *blindRelay, finish string) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	host, err := sig.DialAuthorized(ctx, b.origin, "account/host", b.hostToken)
	if err != nil {
		t.Fatal(err)
	}
	defer host.CloseNow()
	viewer, err := sig.DialAuthorized(ctx, a.origin, "controller", access)
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.CloseNow()
	if temporary {
		if again, err := sig.DialAuthorized(ctx, a.origin, "controller", access); err == nil {
			again.CloseNow()
			t.Fatal("reused temporary token")
		}
	}
	if err = sig.Write(ctx, host, message{Kind: "register", Device: &proto.Device{ID: b.self.ID, Accepts: true}}); err != nil {
		t.Fatal(err)
	}
	must := func(which, kind string) message {
		t.Helper()
		ws := host
		if which == "viewer" {
			ws = viewer
		}
		m, err := sig.Read(ctx, ws)
		if err != nil || m.Kind != kind {
			t.Fatalf("%s waiting for %s got %s %v", which, kind, m.Kind, err)
		}
		return m
	}
	must("host", "ready")
	if err = sig.Write(ctx, viewer, message{Kind: "join", Mode: proto.ModeControl, Target: b.self.ID, Source: a.self.ID, Profile: "balanced"}); err != nil {
		t.Fatal(err)
	}
	must("viewer", "waiting")
	req := must("host", "request")
	if !req.LAN || !req.Blind || req.Account || req.Verified != temporary || req.Temporary != temporary {
		t.Fatal("request scope", req)
	}
	mode := proto.ModeView
	if temporary || relay != nil {
		mode = proto.ModeControl
	}
	if err = sig.Write(ctx, host, message{Kind: "approval", Mode: mode, Audio: !temporary}); err != nil {
		t.Fatal(err)
	}
	pc := func(m message) *webrtc.PeerConnection {
		t.Helper()
		if m.Mode != mode || temporary && !shareGrant(m, defaultSharePermissions()) || !m.LAN || !m.Blind || m.Account || m.RelayOnly || len(m.ICEServers) != 1 || m.LANIP != "" {
			t.Fatalf("grant %+v", m)
		}
		se := webrtc.SettingEngine{}
		rtc.RestrictLAN(&se, m)
		cfg := rtc.PeerConfig(m)
		if !live {
			cfg.ICEServers = nil
		}
		conn, err := webrtc.NewAPI(webrtc.WithSettingEngine(se)).NewPeerConnection(cfg)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	h, v := pc(must("host", "accepted")), pc(must("viewer", "accepted"))
	opened := make(chan struct{})
	afterChange := make(chan struct{})
	dc, err := h.CreateDataChannel("check", nil)
	if err != nil {
		t.Fatal(err)
	}
	v.OnDataChannel(func(remote *webrtc.DataChannel) {
		remote.OnMessage(func(m webrtc.DataChannelMessage) {
			switch string(m.Data) {
			case "openremote-test":
				close(opened)
			case "after-change":
				close(afterChange)
			}
		})
	})
	dc.OnOpen(func() { _ = dc.SendText("openremote-test") })
	offer, err := h.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err = rtc.Gather(ctx, h, offer, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	if err = sig.Write(ctx, host, message{Kind: "offer", SDP: h.LocalDescription().SDP}); err != nil {
		t.Fatal(err)
	}
	if err = v.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: must("viewer", "offer").SDP}); err != nil {
		t.Fatal(err)
	}
	answer, err := v.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err = rtc.Gather(ctx, v, answer, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	if err = sig.Write(ctx, viewer, message{Kind: "answer", SDP: v.LocalDescription().SDP}); err != nil {
		t.Fatal(err)
	}
	if err = h.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: must("host", "answer").SDP}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-opened:
	case <-ctx.Done():
		t.Fatal("no channel over the rendezvous")
	}
	if relay != nil {
		// 分别重建主控端和被控端的在线状态。
		for _, pair := range [][2]fixture{{a, b}, {b, a}} {
			f, peer := pair[0], pair[1]
			f.networkChanged(true)
			requirePresence(t, f, peer, false)
			requirePresence(t, f, peer, true)
			f.refreshBlind(false)
		}
		if err := dc.SendText("after-change"); err != nil {
			t.Fatal(err)
		}
		select {
		case <-afterChange:
		case <-time.After(3 * time.Second):
			t.Fatal("网络变化后数据通道不再传输")
		}
		// 独立检查会话信令，数据通道本身不会随测试助手自动关闭。
		relay.mu.Lock()
		var session []*websocket.Conn
		for room, conns := range relay.rooms {
			if len(relay.slots[room]) == 0 && len(conns) == 2 {
				session = slices.Clone(conns)
			}
		}
		relay.mu.Unlock()
		if len(session) != 2 {
			t.Fatal("会话信令连接已断开")
		}
		endCtx, endCancel := context.WithTimeout(ctx, 3*time.Second)
		defer endCancel()
		switch finish {
		case "end":
			if err := sig.Write(endCtx, host, message{Kind: "end", ErrorCode: proto.ErrTakenOver}); err != nil {
				t.Fatal(err)
			}
		case "disconnect":
			session[0].CloseNow()
		case "forget":
			b.forget(a.self.ID)
		}
		m, err := sig.Read(endCtx, viewer)
		if err != nil || m.Kind != "end" || finish == "end" && m.ErrorCode != proto.ErrTakenOver {
			t.Fatalf("会话未正确结束: %+v %v", m, err)
		}
		return
	}
	if temporary {
		b.mu.Lock()
		s := b.blind.share
		b.mu.Unlock()
		if s == nil {
			t.Fatal("missing temporary share on host")
		}
		b.endShare(s)
	} else {
		b.forget(a.self.ID)
	}
	must("viewer", "end")
}

func TestBlindInviteIsSingleUseAndExpires(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	invitation := blindInvitation(t, b)
	blindPairWith(t, a, b, invitation)
	if b.spendTicket(invitation.Ticket, false) {
		t.Fatal("ticket was accepted twice")
	}

	c, d := blindFixture(t, "c", "windows", true), blindFixture(t, "d", "windows", true)
	enableBlind(t, c, server)
	enableBlind(t, d, server)
	stale := blindInvitation(t, d)
	d.blindInviteShow(false)
	if d.spendTicket(stale.Ticket, false) {
		t.Fatal("cancelled ticket was accepted")
	}
	old := blindInvitation(t, d)
	d.mu.Lock()
	d.blind.invite.cancel()
	d.mu.Unlock()
	if d.spendTicket(old.Ticket, false) {
		t.Fatal("expired ticket was accepted")
	}
}

func blindSDP(candidates ...string) string {
	return "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n" +
		"m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n" +
		strings.Join(candidates, "") + "\r\n"
}

func TestBlindFallbackOnlyWhenTheLocalDialFails(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)
	a.mu.Lock()
	a.node.address[b.self.ID], a.seenAt[b.self.ID] = "127.0.0.1:1", time.Now()
	a.mu.Unlock()
	p, _ := a.peer(b.self.ID)
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	defer cancel()
	host, err := sig.DialAuthorized(ctx, b.origin, "account/host", b.hostToken)
	if err != nil {
		t.Fatal(err)
	}
	defer host.CloseNow()
	if err = sig.Write(ctx, host, message{Kind: "register", Device: &proto.Device{ID: b.self.ID, Accepts: true}}); err != nil {
		t.Fatal(err)
	}
	if m, e := sig.Read(ctx, host); e != nil || m.Kind != "ready" {
		t.Fatal("host not ready", e)
	}
	viewer, err := sig.DialAuthorized(ctx, a.origin, "controller", p.token)
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.CloseNow()
	if err = sig.Write(ctx, viewer, message{Kind: "join", Mode: proto.ModeView, Target: b.self.ID, Source: a.self.ID, Profile: "balanced"}); err != nil {
		t.Fatal(err)
	}
	seen := 0
	for {
		m, err := sig.Read(ctx, viewer)
		if err != nil {
			t.Fatal(err)
		}
		if m.Kind == "waiting" {
			seen++
			if seen > 1 {
				t.Fatal("the session request was sent twice")
			}
			if req, e := sig.Read(ctx, host); e != nil || req.Kind != "request" || !req.Blind {
				t.Fatal("no blind request", e)
			}
			if e := sig.Write(ctx, host, message{Kind: "approval", Mode: proto.ModeView}); e != nil {
				t.Fatal(e)
			}
			continue
		}
		if m.Kind == "accepted" {
			if !m.LAN || !m.Blind || len(m.ICEServers) != 1 {
				t.Fatalf("grant %+v", m)
			}
			break
		}
		t.Fatalf("expected successful fallback, got %s", m.Kind)
	}
	if seen != 1 {
		t.Fatalf("waiting messages: %d", seen)
	}
}

func TestBlindDescriptionRejectsForeignServers(t *testing.T) {
	host := "a=candidate:1 1 udp 2130706431 192.0.2.1 1234 typ host\r\n"
	good, err := blindDescription(message{Kind: "offer", SDP: blindSDP(host), ICEServers: []proto.ICEServer{{URLs: []string{"turn:evil.example:3478"}}}}, "offer")
	if err != nil || good.SDP != blindSDP(host) || len(good.ICEServers) != 0 || good.LANIP != "" {
		t.Fatalf("kept %+v %v", good, err)
	}
	for _, bad := range []message{
		{Kind: "offer", SDP: blindSDP("a=candidate:1 1 tcp 2130706431 192.0.2.1 1234 typ host\r\n")},
		{Kind: "offer", SDP: blindSDP("a=candidate:1 1 udp 2130706431 not-an-ip 1234 typ host\r\n")},
		{Kind: "offer", SDP: blindSDP("a=candidate:1 1 udp 2130706431 192.0.2.1 1234 typ unknown\r\n")},
		{Kind: "offer", SDP: blindSDP()},
		{Kind: "answer", SDP: blindSDP(host)},
		{Kind: "offer", SDP: "not sdp"},
	} {
		if _, err := blindDescription(bad, "offer"); err == nil {
			t.Fatalf("accepted %+v", bad)
		}
	}
	ice := []proto.ICEServer{{URLs: []string{"stun:stun.cloudflare.com:3478"}}}
	got := acceptBlind(message{Kind: "approval", Mode: proto.ModeControl, Audio: true, Clipboard: true}, "balanced", ice)
	if !got.LAN || !got.Blind || got.LANIP != "" || len(got.ICEServers) != 1 || got.Mode != proto.ModeControl {
		t.Fatalf("grant %+v", got)
	}
}

func TestBlindConfigRejectsAPlainOrigin(t *testing.T) {
	f := blindFixture(t, "a", "windows", true)
	if err := f.startBlind("http://sig.example.test"); err == nil {
		t.Fatal("accepted a plain origin")
	}
	if f.blind.site != nil {
		t.Fatal("site was set")
	}
	f.configureBlind("http://sig.example.test")
	if e := waitBlind(t, f, "", "blind-error"); e["reason"] != "unavailable" || e["origin"] != "http://sig.example.test" {
		t.Fatal(e)
	}
	f.blindPair(command{Ticket: strings.Repeat("a", 64), Device: Device{Pin: strings.Repeat("b", 64)}})
	if e := waitBlind(t, f, "", "blind-error"); e["reason"] != "invalid" || e["origin"] != "http://sig.example.test" {
		t.Fatal(e)
	}
}

func TestBlindDisabledKeepsSessionsLocal(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)
	a.configureBlind("")
	a.mu.Lock()
	active := a.blind.site != nil || a.blind.links[b.self.ID].presence != nil
	a.mu.Unlock()
	if active {
		t.Fatal("site survived disabling")
	}
	b.configureBlind("")
}

func TestBlindMutualUnpairOnline(t *testing.T) {
	for _, initiatorIsHost := range []bool{true, false} {
		name := "mobile-initiates"
		if initiatorIsHost {
			name = "host-initiates"
		}
		t.Run(name, func(t *testing.T) {
			_, server := newBlindRelay(t)
			mobile, host := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
			enableBlind(t, mobile, server)
			enableBlind(t, host, server)
			blindPair(t, mobile, host)

			initiator, other := mobile, host
			if initiatorIsHost {
				initiator, other = host, mobile
			}
			initiator.forget(other.self.ID)
			initiator.event(t, "forgot")
			if e := waitBlind(t, other, initiator.self.ID, "unpaired"); e["id"] != initiator.self.ID {
				t.Fatalf("unexpected unpaired event: %v", e)
			}
			if e := waitBlind(t, initiator, other.self.ID, "revoked-done"); e["id"] != other.self.ID {
				t.Fatalf("unexpected revoked-done event: %v", e)
			}
			if _, ok := other.peer(initiator.self.ID); ok {
				t.Fatal("other peer kept binding")
			}
			other.mu.Lock()
			hasLink := other.blind.links[initiator.self.ID] != nil
			other.mu.Unlock()
			if hasLink {
				t.Fatal("other peer kept blind link")
			}
			if initiatorIsHost {
				// Host was online to mobile, so mobile must also have seen online: false.
				mobile.mu.Lock()
				hasRev := mobile.revoked[host.self.ID] != nil
				mobile.mu.Unlock()
				if hasRev {
					t.Fatal("mobile should not queue revocation when unpaired remotely")
				}
			}
		})
	}
}

func TestBlindMutualUnpairOfflineSyncsOnReconnect(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)

	b.configureBlind("")
	requirePresence(t, a, b, false)

	a.forget(b.self.ID)
	a.event(t, "forgot")
	if !a.isRevoked(b.self.ID, b.self.Pin) {
		t.Fatal("expected pending revocation while peer offline")
	}

	enableBlind(t, b, server)
	waitBlind(t, b, a.self.ID, "unpaired")
	waitBlind(t, a, b.self.ID, "revoked-done")
	if _, ok := b.peer(a.self.ID); ok {
		t.Fatal("b remained paired after reconnecting")
	}
	if a.isRevoked(b.self.ID, b.self.Pin) {
		t.Fatal("a retained revocation after delivery")
	}
}

func TestBlindMutualUnpairBothOffline(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "windows", true), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)

	a.configureBlind("")
	b.configureBlind("")

	a.forget(b.self.ID)
	b.forget(a.self.ID)
	a.event(t, "forgot")
	b.event(t, "forgot")

	enableBlind(t, a, server)
	enableBlind(t, b, server)
	waitBlind(t, a, b.self.ID, "revoked-done")
	waitBlind(t, b, a.self.ID, "revoked-done")
	if a.isRevoked(b.self.ID, b.self.Pin) || b.isRevoked(a.self.ID, a.self.Pin) {
		t.Fatal("revocations remained pending after both reconnected")
	}
}

func TestBlindRepairAfterUnpairClearsRevocation(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
	a.mu.Lock()
	a.blind.host = true
	a.mu.Unlock()
	b.mu.Lock()
	b.blind.host = true
	b.mu.Unlock()
	enableBlind(t, a, server)
	enableBlind(t, b, server)
	blindPair(t, a, b)

	b.configureBlind("")
	requirePresence(t, a, b, false)
	a.forget(b.self.ID)
	a.event(t, "forgot")
	if !a.isRevoked(b.self.ID, b.self.Pin) {
		t.Fatal("expected pending revocation")
	}

	// Re-pair over LAN before b reconnects to blind.
	b.mu.Lock()
	b.lastPrompt = time.Time{}
	b.mu.Unlock()
	pairFixtures(t, a, b, true)
	if a.isRevoked(b.self.ID, b.self.Pin) {
		t.Fatal("re-pairing did not clear pending revocation")
	}
	enableBlind(t, b, server)
	requirePresence(t, a, b, true)
	if _, ok := a.peer(b.self.ID); !ok {
		t.Fatal("new pairing was dropped by stale revocation")
	}
	if _, ok := b.peer(a.self.ID); !ok {
		t.Fatal("b dropped new pairing")
	}
}

func TestBlindSharePreConfirmPermissionsAndIsolation(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, a, server)
	enableBlind(t, b, server)

	// Host configures custom permissions BEFORE confirmation.
	chosen := SharePermissions{Clipboard: false, Audio: true, Files: true, Microphone: true, Gamepad: false}
	b.mu.Lock()
	b.blind.sharePerms = chosen
	b.mu.Unlock()
	b.showBlindCode(true, true)
	e := waitBlind(t, b, "", "blind-invite")
	a.blindPair(command{Code: e["code"].(string)})
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")

	// Both sides must see the exact same frozen permissions BEFORE approving.
	if x["permissions"] != chosen || y["permissions"] != chosen {
		t.Fatalf("pre-confirm permissions mismatch: viewer=%+v host=%+v want=%+v", x["permissions"], y["permissions"], chosen)
	}

	// Mutating host defaults while confirmation is open MUST NOT widen the granted session!
	b.mu.Lock()
	b.blind.sharePerms = SharePermissions{Clipboard: true, Audio: true, Files: true, Microphone: true, Gamepad: true}
	b.mu.Unlock()

	for i, f := range []fixture{a, b} {
		f.mu.Lock()
		f.pending[[]event{x, y}[i]["id"].(string)] <- true
		f.mu.Unlock()
	}
	sv := waitBlind(t, a, "", "blind-shared")
	sh := waitBlind(t, b, "", "blind-shared")
	if sv["permissions"] != chosen || sh["permissions"] != chosen {
		t.Fatalf("default mutation widened in-flight share: viewer=%+v host=%+v want=%+v", sv["permissions"], sh["permissions"], chosen)
	}
	a.mu.Lock()
	aShare := a.blind.share
	a.mu.Unlock()
	b.mu.Lock()
	bShare := b.blind.share
	b.mu.Unlock()
	if aShare == nil || bShare == nil || aShare.perms != chosen || bShare.perms != chosen {
		t.Fatalf("oneTimeShare perms mismatch: a=%+v b=%+v want=%+v", aShare, bShare, chosen)
	}
	a.endShare(aShare)
	b.endShare(bShare)
	waitBlind(t, a, "", "blind-share-ended")
	waitBlind(t, b, "", "blind-share-ended")

	// Long-term cross-network origin remains intact after temporary share ends.
	b.mu.Lock()
	origin := b.blind.origin
	b.mu.Unlock()
	if origin != server.URL {
		t.Fatalf("ending temporary share cleared long-term origin: %q", origin)
	}
}

func TestBlindAssistSiteWorksWithoutLongTermOrigin(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)

	// Pre-seed independent assistSite using httptest TLS client while keeping blind.origin empty!
	for _, f := range []fixture{a, b} {
		site, err := blindsignal.NewSite(server.URL, server.Client())
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		f.mu.Lock()
		f.blind.assistOrigin = server.URL
		f.blind.assistSite = site
		f.blind.assistCtx = ctx
		f.blind.assistCancel = cancel
		f.mu.Unlock()
	}

	b.showBlindCode(true, true, server.URL)
	e := waitBlind(t, b, "", "blind-invite")
	if e["temporary"] != true || e["origin"] != server.URL {
		t.Fatalf("unexpected assist invite: %+v", e)
	}
	a.blindPair(command{Code: e["code"].(string), Temporary: true, BlindOrigin: server.URL})
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")
	for i, f := range []fixture{a, b} {
		f.mu.Lock()
		f.pending[[]event{x, y}[i]["id"].(string)] <- true
		f.mu.Unlock()
	}
	waitBlind(t, a, "", "blind-shared")
	waitBlind(t, b, "", "blind-shared")

	for _, f := range []fixture{a, b} {
		f.mu.Lock()
		s := f.blind.share
		if f.blind.origin != "" || f.blind.site != nil {
			f.mu.Unlock()
			t.Fatalf("temporary assist leaked into long-term blind state: origin=%q", f.blind.origin)
		}
		f.mu.Unlock()
		if s != nil {
			f.endShare(s)
		}
	}
	waitBlind(t, a, "", "blind-share-ended")
	waitBlind(t, b, "", "blind-share-ended")

	// After temporary share ends, assist resources must be cleaned up once invite/pair goroutines unwind.
	for _, f := range []fixture{a, b} {
		deadline := time.Now().Add(2 * time.Second)
		for {
			f.mu.Lock()
			cleaned := f.blind.assistSite == nil && f.blind.assistOrigin == ""
			origin := f.blind.assistOrigin
			f.mu.Unlock()
			if cleaned {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("assist resources not cleaned up: origin=%q", origin)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
}

func TestBlindAssistCancelDuringSiteInit(t *testing.T) {
	_, server := newBlindRelay(t)
	h := blindFixture(t, "b", "windows", true)
	entered := make(chan struct{})
	release := make(chan struct{})

	h.mu.Lock()
	h.blind.newAssistSite = func(origin string) (*blindsignal.Site, error) {
		close(entered)
		<-release
		return blindsignal.NewSite(origin, server.Client())
	}
	h.mu.Unlock()

	h.showBlindCode(true, true, server.URL)
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for assist site init to start")
	}

	// Cancel while site initialization is still in flight.
	h.showBlindCode(false, true)
	close(release)

	deadline := time.Now().Add(2 * time.Second)
	for {
		h.mu.Lock()
		done := h.blind.assistPending == 0 && h.blind.assistInvite == nil && h.blind.assistSite == nil && h.blind.assistOrigin == ""
		h.mu.Unlock()
		if done {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("canceled assist site init did not clean up")
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Ensure no stale blind-invite event was emitted.
	select {
	case e := <-h.events:
		if e["kind"] == "blind-invite" {
			t.Fatalf("unexpected blind-invite emitted after cancellation: %+v", e)
		}
	case <-time.After(100 * time.Millisecond):
	}
}

func TestBlindConfigureDoesNotInterruptActiveAssist(t *testing.T) {
	_, server := newBlindRelay(t)
	a, b := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)

	for _, f := range []fixture{a, b} {
		site, err := blindsignal.NewSite(server.URL, server.Client())
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		f.mu.Lock()
		f.blind.assistOrigin = server.URL
		f.blind.assistSite = site
		f.blind.assistCtx = ctx
		f.blind.assistCancel = cancel
		f.mu.Unlock()
	}

	b.showBlindCode(true, true, server.URL)
	e := waitBlind(t, b, "", "blind-invite")
	a.blindPair(command{Code: e["code"].(string), Temporary: true, BlindOrigin: server.URL})
	x, y := waitBlind(t, a, "", "confirm"), waitBlind(t, b, "", "confirm")
	for i, f := range []fixture{a, b} {
		f.mu.Lock()
		f.pending[[]event{x, y}[i]["id"].(string)] <- true
		f.mu.Unlock()
	}
	waitBlind(t, a, "", "blind-shared")
	waitBlind(t, b, "", "blind-shared")

	// Resetting long-term cross-network config must NOT interrupt active temporary assist.
	b.configureBlind("")
	b.mu.Lock()
	bShare := b.blind.share
	bAlive := bShare != nil && bShare.ctx.Err() == nil && b.blind.assistSite != nil
	b.mu.Unlock()
	if !bAlive {
		t.Fatal("configureBlind(\"\") interrupted active temporary assist")
	}

	a.configureBlind("")
	a.mu.Lock()
	aShare := a.blind.share
	aAlive := aShare != nil && aShare.ctx.Err() == nil && a.blind.assistSite != nil
	a.mu.Unlock()
	if !aAlive {
		t.Fatal("configureBlind(\"\") interrupted active viewer temporary assist")
	}

	// Verify shareGrant strictly enforces Microphone and Gamepad bounds.
	perms := SharePermissions{Clipboard: true, Audio: true, Files: false, Microphone: false, Gamepad: false}
	if shareGrant(message{Mode: "control", Microphone: true}, perms) {
		t.Fatal("shareGrant allowed unauthorized microphone")
	}
	if shareGrant(message{Mode: "control", Gamepad: true}, perms) {
		t.Fatal("shareGrant allowed unauthorized gamepad")
	}
	if shareGrant(message{Mode: "files", Files: true, Microphone: true}, SharePermissions{Files: true, Microphone: true}) {
		t.Fatal("shareGrant allowed microphone on files mode")
	}
	if !shareGrant(message{Mode: "control", Audio: true, Microphone: true, Gamepad: true}, SharePermissions{Audio: true, Microphone: true, Gamepad: true}) {
		t.Fatal("shareGrant rejected authorized microphone/gamepad")
	}
	if !validGrant("control", message{Mode: "control", Microphone: true, Gamepad: true}) {
		t.Fatal("validGrant rejected control with mic/gamepad")
	}
	if validGrant("view", message{Mode: "view", Microphone: true}) || validGrant("view", message{Mode: "view", Gamepad: true}) {
		t.Fatal("validGrant allowed mic/gamepad in view mode")
	}

	a.endShare(aShare)
	b.endShare(bShare)
	waitBlind(t, a, "", "blind-share-ended")
	waitBlind(t, b, "", "blind-share-ended")
}

func TestBlindNetworkChangedReplacesZombieSlotAndClearsLANFreshness(t *testing.T) {
	relay, server := newBlindRelay(t)
	phone, pc := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, phone, server)
	enableBlind(t, pc, server)
	blindPair(t, phone, pc)

	// Start an active temporary assist origin check to confirm networkChanged never cancels it.
	assistCtx, assistCancel := context.WithCancel(t.Context())
	defer assistCancel()
	phone.mu.Lock()
	phone.blind.assistCtx = assistCtx
	phone.blind.assistCancel = assistCancel
	phone.blind.assistOrigin = server.URL
	phone.seenAt[pc.self.ID] = time.Now()
	pairRoomKey := phone.blind.links[pc.self.ID].room
	phone.mu.Unlock()

	room := blindsignal.Room("presence:"+server.URL, pairRoomKey, pairPins(phone.self.Pin, pc.self.Pin))
	phoneSlot := blindSlot(phone.self.Pin, pc.self.Pin)
	// Simulate Wi-Fi drop without FIN: relay keeps old phone socket frozen in the room.
	relay.freezeRoomConn(room, phoneSlot)

	start := time.Now()
	phone.networkChanged(true)

	phone.mu.Lock()
	seenAfter := len(phone.seenAt)
	assistErr := phone.blind.assistCtx.Err()
	phone.mu.Unlock()
	if seenAfter != 0 {
		t.Fatalf("expected seenAt to be cleared on networkChanged, got %d entries", seenAfter)
	}
	if assistErr != nil {
		t.Fatal("networkChanged interrupted assistCtx")
	}

	// Drain until online: true arrives after offline transition.
	requirePresence(t, phone, pc, false)
	requirePresence(t, phone, pc, true)
	if elapsed := time.Since(start); elapsed > 6*time.Second {
		t.Fatalf("zombie slot recovery took too long: %v", elapsed)
	}
}

func TestBlindNetworkChangedOfflineThenOnline(t *testing.T) {
	_, server := newBlindRelay(t)
	phone, pc := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, phone, server)
	enableBlind(t, pc, server)
	blindPair(t, phone, pc)

	phone.mu.Lock()
	phone.seenAt[pc.self.ID] = time.Now()
	phone.mu.Unlock()

	phone.networkChanged(false)
	phone.mu.Lock()
	seenAfter := len(phone.seenAt)
	phone.mu.Unlock()
	if seenAfter != 0 {
		t.Fatal("networkChanged(false) did not clear seenAt")
	}
	requirePresence(t, phone, pc, false)

	phone.networkChanged(true)
	requirePresence(t, phone, pc, true)
}

type dnsTransport struct {
	http.RoundTripper
	offline atomic.Bool
	failed  chan struct{}
}

func (d *dnsTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if d.offline.Load() {
		select {
		case d.failed <- struct{}{}:
		default:
		}
		return nil, &net.DNSError{Err: "no DNS", Name: req.URL.Hostname(), IsTemporary: true}
	}
	return d.RoundTripper.RoundTrip(req)
}

func TestBlindLateDNSWakesFailedPresence(t *testing.T) {
	for _, offline := range []bool{false, true} {
		_, server := newBlindRelay(t)
		phone, pc := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
		dns := &dnsTransport{RoundTripper: server.Client().Transport, failed: make(chan struct{}, 1)}
		if err := phone.startBlind(server.URL, &http.Client{Transport: dns}); err != nil {
			t.Fatal(err)
		}
		enableBlind(t, pc, server)
		blindPair(t, phone, pc)
		if offline {
			phone.networkChanged(false)
			requirePresence(t, phone, pc, false)
		}
		dns.offline.Store(true)
		phone.networkChanged(true)
		if !offline {
			requirePresence(t, phone, pc, false)
		}
		select {
		case <-dns.failed:
		case <-time.After(3 * time.Second):
			t.Fatal("未触发 DNS 失败")
		}
		phone.mu.Lock()
		old := phone.blind.links[pc.self.ID].ctx
		phone.seenAt[pc.self.ID] = time.Now()
		phone.mu.Unlock()
		dns.offline.Store(false)
		phone.refreshBlind(false)
		if old.Err() == nil {
			t.Fatal("未唤醒正在等待重试的连接")
		}
		requirePresence(t, phone, pc, true)
		phone.mu.Lock()
		healthy := phone.blind.links[pc.self.ID].ctx
		phone.mu.Unlock()
		phone.refreshBlind(false)
		phone.mu.Lock()
		_, fresh := phone.seenAt[pc.self.ID]
		phone.mu.Unlock()
		if healthy.Err() != nil || !fresh {
			t.Fatal("DNS 补报中断了健康连接或清除了局域网状态")
		}
	}
}

func TestBlindRefreshProbesHealthyAndWakesOffline(t *testing.T) {
	_, server := newBlindRelay(t)
	phone, pc := blindFixture(t, "a", "android", false), blindFixture(t, "b", "windows", true)
	enableBlind(t, phone, server)
	enableBlind(t, pc, server)
	blindPair(t, phone, pc)

	// Healthy link: refreshBlind(false) must NOT flap to offline.
	phone.refreshBlind(false)
	select {
	case e := <-phone.events:
		if e["kind"] == "blind-presence" && e["online"] == false {
			t.Fatalf("healthy refresh flapped offline: %+v", e)
		}
	case <-time.After(250 * time.Millisecond):
	}

	// Offline link stuck in backoff: stop presence and confirm refresh wakes it.
	pc.configureBlind("")
	requirePresence(t, phone, pc, false)
	enableBlind(t, pc, server)
	phone.refreshBlind(false)
	requirePresence(t, phone, pc, true)
}
