// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Package lan provides a local trust domain for OpenRemote. Only the TLS
// listener is reachable from the network. Native helpers talk to an authenticated
// loopback adapter; its capabilities never cross the LAN.
package lan

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/pepedd864/open-remote/internal/blindsignal"
	"github.com/pepedd864/open-remote/internal/devicetools"
	"github.com/pepedd864/open-remote/internal/rtc"
	"github.com/pepedd864/open-remote/internal/signal/proto"
)

const MobileOrigin = "openremote://local-network-v1"
const protocol = "openremote-lan/1"

var validID = regexp.MustCompile("^[a-f0-9]{32}$")
var validKey = regexp.MustCompile("^[a-f0-9]{64}$")
var errDenied = errors.New("untrusted LAN connection")
var errClosed = errors.New("host recently refused to pair")
var errDeclined = errors.New("pairing was not approved")

// A relayed overlay path can take more than 600 ms per round trip.
const localWait, routedWait = 5 * time.Second, 15 * time.Second

// A refused device may not prompt again for this long.
const refusalPause = 10 * time.Minute

type Device struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
	Pin      string `json:"pin,omitempty"`
}

type RevokedPeer struct {
	ID       string `json:"id"`
	Pin      string `json:"pin"`
	Platform string `json:"platform,omitempty"`
	Room     string `json:"blindRoom,omitempty"`
}

func (r RevokedPeer) valid() bool {
	return validID.MatchString(r.ID) && validKey.MatchString(r.Pin) && (r.Room == "" || validKey.MatchString(r.Room))
}

func (d Device) valid() bool {
	if !validID.MatchString(d.ID) || strings.TrimSpace(d.Name) == "" || len(d.Name) > 256 || strings.ContainsAny(d.Name, "\r\n\x00") {
		return false
	}
	switch d.Platform {
	case "macos", "windows", "linux", "ios", "android":
		return true
	}
	return false
}

type command struct {
	Ref       string                    `json:"ref"`
	Operation string                    `json:"operation"`
	Data      json.RawMessage           `json:"data"`
	Wake      devicetools.WakeInterface `json:"wake"`
	Kind      string                    `json:"kind"`
	Device    Device                    `json:"device"`
	Peers     []Device                  `json:"peers"`
	Revoked   []RevokedPeer             `json:"revoked,omitempty"`
	Seed      string                    `json:"seed"`
	Cert      []byte                    `json:"certificate"`
	Host      bool                      `json:"host"`
	Visible   bool                      `json:"visible"`
	Address   string                    `json:"address"`
	Addresses []string                  `json:"addresses,omitempty"`
	ID        string                    `json:"id"`
	Allow     bool                      `json:"allow"`
	Online    bool                      `json:"online"`
	Routed    bool                      `json:"routed"`
	Public    bool                      `json:"public"`
	Code      string                    `json:"code"`
	Temporary bool                      `json:"temporary"`
	Ticket    string                    `json:"ticket"`
	// BlindOrigin 是跨网信令站点地址，为空表示关闭。
	BlindOrigin      string            `json:"blindOrigin"`
	BlindRooms       map[string]string `json:"blindRooms"`
	SharePermissions *SharePermissions `json:"sharePermissions,omitempty"`
	AckUnpair        bool              `json:"ackUnpair,omitempty"`
}
type event map[string]any
type identity struct {
	Device
	token string
	gen   uint64
}
type revokedPeer struct {
	RevokedPeer
	ctx       context.Context
	cancel    context.CancelFunc
	runCtx    context.Context    // identity of the current blindRevoke goroutine
	runCancel context.CancelFunc // cancels only the current blindRevoke goroutine
	active    bool               // whether blindRevoke goroutine is currently attached for current blind session
}
type node struct {
	loginOnly  bool // Listener policy is immutable, even during pairing.
	replies    map[string]chan json.RawMessage
	ctx        context.Context
	self       Device
	cert       tls.Certificate
	hostToken  string
	mu         sync.Mutex
	address    map[string]string
	seenAt     map[string]time.Time
	peers       map[string]identity
	peerGen     uint64
	revoked     map[string]*revokedPeer
	visible     bool
	ackUnpair   bool
	refused     map[string]time.Time // by address, since a key is free to change
	active      map[net.Conn]string
	pending     map[string]chan bool
	pendingPeer map[string]string
	pairSlot   chan struct{}
	lastPrompt time.Time
	usage      string
	desktop    *desktopSession
	switching  bool
	workers    map[string]chan *worker
	terminals  map[string]chan *worker
	automatic  map[string]bool
	outMu      sync.Mutex
	send       func(event)
	allowed    func(net.IP) bool
	routable   func(net.IP) bool
	internet   func(net.IP) bool
	public     publicGate
	blind      blindState
}

func token() string          { b := make([]byte, 30); rand.Read(b); return "lan:" + hex.EncodeToString(b) }
func (n *node) emit(e event) { n.outMu.Lock(); defer n.outMu.Unlock(); n.send(e) }
func newNode(ctx context.Context, cmd command, send func(event)) (*node, error) {
	if cmd.Seed == "" && runtime.GOOS == "linux" && cmd.Device.valid() {
		saved, err := linuxSeed(cmd.Device.ID)
		if err != nil {
			return nil, err
		}
		cmd.Seed = saved
	}
	if !cmd.Device.valid() {
		return nil, errDenied
	}
	n := &node{
		self: cmd.Device, ctx: ctx, visible: cmd.Visible, ackUnpair: cmd.AckUnpair, hostToken: token(), send: send,
		address:     make(map[string]string),
		seenAt:      make(map[string]time.Time),
		peers:       make(map[string]identity),
		revoked:     make(map[string]*revokedPeer),
		active:      make(map[net.Conn]string),
		pending:     make(map[string]chan bool),
		pendingPeer: make(map[string]string),
		pairSlot: make(chan struct{}, 1),
		refused:  make(map[string]time.Time),
		allowed:  onLink,
		routable: routable,
		internet: publicAddress,
		public: publicGate{
			allowed: cmd.Public, inbound: make(map[net.Conn]string),
			pending: make(map[string]int), rejected: make(map[string]rejects),
		},
		workers:   make(map[string]chan *worker),
		replies:   make(map[string]chan json.RawMessage),
		automatic: make(map[string]bool),
		terminals: make(map[string]chan *worker),
	}
	if len(cmd.Cert) != 0 {
		if cmd.Seed != "" || cmd.Device.Platform != "macos" {
			return nil, errDenied
		}
		if err := n.useServiceCertificate(cmd.Cert); err != nil {
			return nil, err
		}
	} else {
		seed, e := hex.DecodeString(cmd.Seed)
		if e != nil || len(seed) != ed25519.SeedSize {
			return nil, errDenied
		}
		key := ed25519.NewKeyFromSeed(seed)
		template := &x509.Certificate{
			SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "OpenRemote"},
			NotBefore: time.Now().Add(-24 * time.Hour), NotAfter: time.Now().AddDate(10, 0, 0),
			KeyUsage: x509.KeyUsageDigitalSignature,
		}
		der, e := x509.CreateCertificate(rand.Reader, template, template, key.Public(), key)
		if e != nil {
			return nil, e
		}
		n.cert = tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
		n.self.Pin = hex.EncodeToString(key.Public().(ed25519.PublicKey))
	}
	sharePerms := defaultSharePermissions()
	if cmd.SharePermissions != nil {
		sharePerms = *cmd.SharePermissions
	}
	n.blind = blindState{links: make(map[string]*blindLink), host: cmd.Host && hostPlatform(n.self.Platform), sharePerms: sharePerms}
	for _, role := range []string{"host", "files", "terminal"} {
		n.workers[role] = make(chan *worker)
	}
	for _, d := range cmd.Peers {
		if d.valid() && d.ID != n.self.ID && validKey.MatchString(d.Pin) {
			n.peers[d.ID] = identity{Device: d, token: token(), gen: n.nextPeerGenLocked()}
			if room := cmd.BlindRooms[d.ID]; validKey.MatchString(room) {
				n.blind.links[d.ID] = &blindLink{room: room}
			}
		}
	}
	for _, r := range cmd.Revoked {
		if r.valid() && r.ID != n.self.ID && r.Pin != n.self.Pin {
			if _, paired := n.peers[r.ID]; !paired {
				ctx, cancel := context.WithCancel(n.ctx)
				n.revoked[r.ID] = &revokedPeer{RevokedPeer: r, ctx: ctx, cancel: cancel}
			}
		}
	}
	return n, nil
}
func onLink(ip net.IP) bool {
	if ip.To4() == nil || !(ip.IsPrivate() || ip.IsLinkLocalUnicast()) {
		return false
	}
	ifaces, _ := rtc.SystemInterfaces()
	for _, i := range ifaces {
		if i.Flags&net.FlagUp == 0 || i.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
			continue
		}
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if nw, ok := a.(*net.IPNet); ok && nw.Contains(ip) && !nw.IP.Equal(ip) {
				return true
			}
		}
	}
	return false
}

// routable covers peers behind Tailscale, ZeroTier, WireGuard and similar
// networks, including their subnet routes. Tailscale uses 100.64.0.0/10.
// Such a path is less trusted than the local link: see serve and dial.
func routable(ip net.IP) bool {
	v4 := ip.To4()
	return v4 != nil && (v4.IsPrivate() || v4[0] == 100 && v4[1]&0xc0 == 64)
}

// A device has no multicast discovery across a routed network, so its address
// must survive a restart. Derive the port from the installation key.
func listenLAN(pin string) (net.Listener, error) {
	if key, err := hex.DecodeString(pin); err == nil && len(key) >= 2 {
		port := lanPort(key)
		if l, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", port)); err == nil {
			return l, nil
		}
	}
	return net.Listen("tcp4", "0.0.0.0:0")
}
func (n *node) nextPeerGenLocked() uint64 {
	n.peerGen++
	return n.peerGen
}

func (n *node) peer(id string) (identity, bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	p, ok := n.peers[id]
	return p, ok
}

// open reports whether an unpaired device may ask this one to pair. The user
// still compares the numbers and approves every request.
func (n *node) open() bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.visible
}

func (n *node) refuse(w *wire) {
	host, _, _ := net.SplitHostPort(w.RemoteAddr().String())
	n.mu.Lock()
	defer n.mu.Unlock()
	for ip, at := range n.refused {
		if time.Since(at) >= refusalPause {
			delete(n.refused, ip)
		}
	}
	n.refused[host] = time.Now()
}
func (n *node) paused(host string) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	at, ok := n.refused[host]
	return ok && time.Since(at) < refusalPause
}
func (n *node) clearPeerLocked(id string, keep *wire) (peer identity, ok bool, addr string, link *blindLink, room string) {
	if s := n.blind.share; s != nil && s.peer.ID == id {
		s.cancel()
	}
	peer, ok = n.peers[id]
	addr = n.address[id]
	link = n.blind.links[id]
	if link != nil {
		room = link.room
	}
	delete(n.peers, id)
	delete(n.automatic, id)
	delete(n.terminals, id)
	delete(n.address, id)
	delete(n.seenAt, id)
	delete(n.blind.links, id)
	if link != nil {
		if keep != nil {
			if link.cancelSessions != nil {
				link.cancelSessions()
			}
			link.presence = nil
		} else {
			link.stop()
			link = nil
		}
	}
	for c, k := range n.active {
		if k == id && !(keep != nil && c == keep.Conn) {
			delete(n.active, c)
			c.Close()
		}
	}
	for cid, ch := range n.pending {
		if n.pendingPeer[cid] != id {
			continue
		}
		select {
		case ch <- false:
		default:
		}
	}
	return peer, ok, addr, link, room
}

func (n *node) forget(id string, addresses ...string) {
	n.mu.Lock()
	var presence *wire
	var unpairAck chan struct{}
	if l := n.blind.links[id]; l != nil {
		presence = l.presence
		unpairAck = l.unpairAck
	}
	p, ok, addr, link, room := n.clearPeerLocked(id, presence)
	var r *revokedPeer
	var addrs []string
	if ok {
		if old := n.revoked[id]; old != nil {
			old.cancel()
			delete(n.revoked, id)
		}
		ctx, cancel := context.WithCancel(n.ctx)
		r = &revokedPeer{
			RevokedPeer: RevokedPeer{ID: p.ID, Pin: p.Pin, Platform: p.Platform, Room: room},
			ctx:         ctx,
			cancel:      cancel,
		}
		n.revoked[id] = r
		seen := make(map[string]bool)
		addAddr := func(a string) {
			a = strings.TrimSpace(a)
			if a != "" && !seen[a] {
				seen[a] = true
				addrs = append(addrs, a)
			}
		}
		addAddr(addr)
		for _, a := range addresses {
			addAddr(a)
		}
	}
	n.mu.Unlock()
	n.emit(event{"kind": "forgot", "id": id})
	if ok {
		go n.notifyUnpair(r, presence, link, unpairAck, addrs)
	}
}

func (n *node) forgetRemote(id, pin, room string, expectedGen uint64, waitAck bool, keep *wire) (bool, *blindLink) {
	n.mu.Lock()
	p, ok := n.peers[id]
	if !ok || p.Pin != pin {
		n.mu.Unlock()
		return false, nil
	}
	if expectedGen != 0 && p.gen != expectedGen {
		n.mu.Unlock()
		return false, nil
	}
	if room != "" {
		if l := n.blind.links[id]; l != nil && l.room != "" && l.room != room {
			n.mu.Unlock()
			return false, nil
		}
	}
	_, _, _, link, _ := n.clearPeerLocked(id, keep)
	if r := n.revoked[id]; r != nil {
		r.cancel()
		delete(n.revoked, id)
	}
	if !waitAck || !n.ackUnpair {
		n.mu.Unlock()
		n.emit(event{"kind": "unpaired", "id": id, "token": p.token})
		return true, link
	}
	ref := token()
	ch := make(chan json.RawMessage, 1)
	n.replies[ref] = ch
	n.mu.Unlock()
	defer func() {
		n.mu.Lock()
		delete(n.replies, ref)
		n.mu.Unlock()
	}()
	n.emit(event{"kind": "unpaired", "id": id, "token": p.token, "ref": ref})
	timer := time.NewTimer(2500 * time.Millisecond)
	defer timer.Stop()
	select {
	case data := <-ch:
		var persisted bool
		ok := json.Unmarshal(data, &persisted) == nil && persisted
		return ok, link
	case <-n.ctx.Done():
		return false, link
	case <-timer.C:
		return false, link
	}
}

func (n *node) isRevoked(id, pin string) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	r := n.revoked[id]
	return r != nil && r.Pin == pin
}

func (n *node) finishRevoke(r *revokedPeer) {
	n.mu.Lock()
	if n.revoked[r.ID] != r {
		n.mu.Unlock()
		return
	}
	delete(n.revoked, r.ID)
	r.cancel()
	n.mu.Unlock()
	n.emit(event{"kind": "revoked-done", "id": r.ID, "pin": r.Pin})
}

func (n *node) markRevokedDelivered(id, pin string) {
	n.mu.Lock()
	r := n.revoked[id]
	if r == nil || r.Pin != pin {
		n.mu.Unlock()
		return
	}
	delete(n.revoked, id)
	r.cancel()
	n.mu.Unlock()
	n.emit(event{"kind": "revoked-done", "id": r.ID, "pin": r.Pin})
}

func (n *node) notifyUnpair(r *revokedPeer, presence *wire, link *blindLink, unpairAck chan struct{}, addrs []string) {
	delivered := false
	if presence != nil && link != nil {
		if presence.write(hello{Kind: "unpair", Device: n.self, Target: r.ID, Room: r.Room}) == nil && unpairAck != nil {
			timer := time.NewTimer(4 * time.Second)
			select {
			case <-unpairAck:
				delivered = true
			case <-r.ctx.Done():
			case <-timer.C:
			}
			timer.Stop()
		}
		n.stopLink(link)
		presence.Close()
	}
	if !delivered && r.ctx.Err() == nil {
		for _, addr := range addrs {
			if delivered || r.ctx.Err() != nil {
				break
			}
			_ = n.dial(addr, true, func(w *wire) error {
				if w.pin != r.Pin {
					return errDenied
				}
				if err := w.write(hello{Kind: "unpair", Device: n.self, Target: r.ID, Room: r.Room}); err != nil {
					return err
				}
				w.SetReadDeadline(time.Now().Add(3 * time.Second))
				var reply hello
				if err := w.read(&reply); err == nil && reply.Kind == "unpaired" {
					delivered = true
				}
				return nil
			})
		}
	}
	if delivered {
		n.finishRevoke(r)
		return
	}
	if r.ctx.Err() == nil && r.Room != "" {
		n.mu.Lock()
		if n.revoked[r.ID] == r && n.blind.site != nil {
			n.startRevokeLocked(r)
		}
		n.mu.Unlock()
	}
}
func (n *node) runConn(c *tls.Conn, wait time.Duration, fn func(*wire) error) error {
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	n.mu.Lock()
	if n.ctx.Err() != nil {
		n.mu.Unlock()
		return context.Canceled
	}
	n.active[c] = ""
	n.mu.Unlock()
	defer func() { n.mu.Lock(); delete(n.active, c); n.mu.Unlock() }()
	if err := c.HandshakeContext(n.ctx); err != nil {
		return err
	}
	st := c.ConnectionState()
	if st.NegotiatedProtocol != protocol || len(st.PeerCertificates) != 1 {
		return errDenied
	}
	public, ok := st.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
	if !ok {
		return errDenied
	}
	w := &wire{Conn: c, scan: bufio.NewScanner(c), pin: hex.EncodeToString(public)}
	w.scan.Buffer(nil, proto.MessageLimit)
	return fn(w)
}
func (n *node) track(w *wire, id string) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	p, ok := n.peers[id]
	if !ok || p.Pin != w.pin {
		return false
	}
	n.active[w.Conn] = id
	return true
}

// dial reaches a routed peer only for an address the user entered or a device
// that is already paired, never for one learned from discovery.
func (n *node) dial(address string, routed bool, fn func(*wire) error) error {
	addr, e := netip.ParseAddrPort(address)
	if e != nil || addr.Port() == 0 || !addr.Addr().Is4() {
		return errDenied
	}
	timeout, wait := 3*time.Second, localWait
	if ip := net.IP(addr.Addr().AsSlice()); !n.allowed(ip) {
		if !routed || !(n.routable(ip) || n.internet(ip)) {
			return errDenied
		}
		timeout, wait = 8*time.Second, routedWait
	}
	d := net.Dialer{Timeout: timeout, KeepAlive: 10 * time.Second}
	c, e := d.DialContext(n.ctx, "tcp4", addr.String())
	if e != nil {
		return e
	}
	// Discovery has no PKI. TLS proves key possession. A session must match
	// both pins before any signaling; first pairing requires a human check.
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, NextProtos: []string{protocol}, Certificates: []tls.Certificate{n.cert}, InsecureSkipVerify: true}
	return n.runConn(tls.Client(c, cfg), wait, fn)
}

type wire struct {
	*tls.Conn
	share      *oneTimeShare
	sharePerms *SharePermissions
	temporary  bool
	blindCtx   context.Context
	site       *blindsignal.Site
	writeMu    sync.Mutex
	scan       *bufio.Scanner
	pin        string
}

func (w *wire) read(dst any) error {
	if !w.scan.Scan() {
		if err := w.scan.Err(); err != nil {
			return err
		}
		return io.EOF
	}
	return json.Unmarshal(w.scan.Bytes(), dst)
}
func (w *wire) write(v any) error {
	w.writeMu.Lock()
	defer w.writeMu.Unlock()
	w.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return json.NewEncoder(w).Encode(v)
}

// waitClose waits briefly for the peer to observe our final reply and close
// the stream, avoiding racing an immediate CloseNow against in-flight frames.
func (w *wire) waitClose(wait time.Duration) {
	w.SetReadDeadline(time.Now().Add(wait))
	var sink json.RawMessage
	_ = w.read(&sink)
}

type hello struct {
	Kind    string `json:"kind"`
	Device  Device `json:"device"`
	Target  string `json:"target,omitempty"`
	Mode    string `json:"mode,omitempty"`
	Profile string `json:"profile,omitempty"`
	Trusted bool   `json:"trusted,omitempty"`
	Masked  bool   `json:"masked,omitempty"` // the name follows after approval
	Usage   string `json:"usage,omitempty"`
	Ticket  string `json:"ticket,omitempty"` // from the pairing code
	// 仅已配对设备的局域网探测可以同步会合标识。
	Room             string            `json:"room,omitempty"`
	SharePermissions *SharePermissions `json:"sharePermissions,omitempty"`
}

func (n *node) serve(c net.Conn) error {
	ip := c.RemoteAddr().(*net.TCPAddr).IP
	local := n.allowed(ip)
	wait := localWait
	known, public, accepted := func() {}, false, false
	if !local {
		if !n.routable(ip) {
			var enter func()
			var leave func(bool)
			ok := false
			if n.internet(ip) {
				enter, leave, ok = n.enterPublic(c, ip.String())
			}
			if !ok {
				c.Close()
				return errDenied
			}
			known, public = enter, true
			defer func() { leave(accepted) }()
		}
		wait = routedWait
	}
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, NextProtos: []string{protocol}, ClientAuth: tls.RequireAnyClientCert, Certificates: []tls.Certificate{n.cert}}
	return n.runConn(tls.Server(c, cfg), wait, func(w *wire) error {
		var h hello
		if w.read(&h) != nil || w.pin == n.self.Pin || !h.Device.valid() || h.Device.ID == n.self.ID || h.Device.Pin != w.pin {
			return errDenied
		}
		p, paired := n.peer(h.Device.ID)
		trusted := paired && p.Pin == w.pin
		if !trusted {
			if h.Kind == "unpair" && h.Target == n.self.ID && n.isRevoked(h.Device.ID, w.pin) {
				accepted = true
				known()
				if w.write(hello{Kind: "unpaired"}) == nil {
					w.waitClose(time.Second)
				}
				n.markRevokedDelivered(h.Device.ID, w.pin)
				return nil
			}
			if !n.open() || public && !n.checkTicket(h.Ticket, false) {
				if h.Kind == "probe" && h.Trusted && h.Target == n.self.ID && n.isRevoked(h.Device.ID, w.pin) {
					accepted = true
					known()
					if w.write(hello{Kind: "unpaired", Device: Device{ID: n.self.ID, Name: "OpenRemote", Platform: n.self.Platform, Pin: n.self.Pin}}) == nil {
						n.markRevokedDelivered(h.Device.ID, w.pin)
					}
					return nil
				}
				return errDenied
			}
		}
		accepted = true
		if trusted {
			known()
		}
		// A routed network may hold strangers. They learn the name of this
		// device only after the user approves the pairing.
		self := n.self
		if !local && !trusted {
			self.Name = "OpenRemote"
		}
		if n.loginOnly && !loginRequest(h, trusted, n.open()) {
			return errDenied
		}
		switch h.Kind {
		case "unpair":
			if !trusted || h.Target != n.self.ID || !n.track(w, p.ID) {
				return errDenied
			}
			acked, link := n.forgetRemote(p.ID, w.pin, h.Room, 0, true, w)
			if acked && w.write(hello{Kind: "unpaired"}) == nil {
				w.waitClose(time.Second)
			}
			n.stopLink(link)
			return nil
		case "probe", "pair":
			if h.Kind == "pair" && (!n.open() || h.Target != n.self.ID || paired && !trusted) {
				return errDenied
			}
			if h.Kind == "pair" && n.paused(ip.String()) {
				_ = w.write(hello{Kind: "closed"})
				return errClosed
			}
			if h.Kind == "pair" && public && !trusted && !n.checkTicket(h.Ticket, true) {
				return errDenied
			}
			reply := hello{Kind: h.Kind, Device: self, Masked: self != n.self, Trusted: trusted, Usage: n.usageFor(h.Device)}
			if trusted && h.Kind == "probe" && h.Target == n.self.ID && h.Trusted && n.track(w, p.ID) {
				reply.Room = n.syncRoom(w, p, h.Room)
			}
			if e := w.write(reply); e != nil {
				return e
			}
			if h.Kind == "probe" && !trusted && h.Trusted && h.Target == n.self.ID && n.isRevoked(h.Device.ID, w.pin) {
				n.markRevokedDelivered(h.Device.ID, w.pin)
			}
			if h.Kind == "pair" {
				return n.confirm(w, self, h.Device, true, self != n.self)
			}
			return nil
		case "service", "session":
			if !trusted || h.Target != n.self.ID || !n.track(w, p.ID) {
				return errDenied
			}
			if h.Kind == "service" {
				return n.handleService(w, p, h.Mode)
			}
			return n.incoming(w, p, h)
		}
		return errDenied
	})
}

// failure tells the user interface what the user can do about an address.
func failure(err error) string {
	var op *net.OpError
	var timeout net.Error
	switch {
	case errors.Is(err, errClosed):
		return "closed"
	case errors.Is(err, errDeclined):
		return "declined"
	case errors.As(err, &op) && op.Op == "dial":
		return "offline"
	case errors.As(err, &timeout) && timeout.Timeout():
		return "slow"
	}
	return "refused"
}
func (n *node) discover(cmd command) error {
	return n.dial(cmd.Address, cmd.Routed, func(w *wire) error {
		if w.pin == n.self.Pin || cmd.Kind == "pair" && w.pin != cmd.Device.Pin {
			return errDenied
		}
		paired := n.pairedPin(w.pin)
		// The pairing code names the host's key. Only that host may see the
		// ticket, and a public address may lead to nobody else.
		invited := cmd.Device.Pin != "" && w.pin == cmd.Device.Pin
		if cmd.Device.Pin != "" && !invited || !paired && !invited && n.publicTarget(cmd.Address) {
			return errDenied
		}
		self := n.self
		if cmd.Kind == "probe" && !paired {
			self.Name = "OpenRemote"
			self.ID = token()[4:36]
		}
		greeting := hello{Kind: cmd.Kind, Device: self, Target: cmd.Device.ID}
		var probedGen uint64
		var probedRoom string
		if paired && cmd.Kind == "probe" {
			n.mu.Lock()
			for id, peer := range n.peers {
				if peer.Pin == w.pin {
					greeting.Target, greeting.Trusted = id, true
					probedGen = peer.gen
					if link := n.blind.links[id]; link != nil {
						greeting.Room = link.room
						probedRoom = link.room
					}
					break
				}
			}
			n.mu.Unlock()
		}
		if invited {
			greeting.Ticket = cmd.Ticket
		}
		if e := w.write(greeting); e != nil {
			return e
		}
		var h hello
		if e := w.read(&h); e != nil {
			return e
		}
		if h.Kind == "closed" {
			return errClosed
		}
		if cmd.Kind == "probe" && h.Kind == "unpaired" {
			if greeting.Trusted && greeting.Target != "" {
				if p, known := n.peer(greeting.Target); known && p.Pin == w.pin {
					n.forgetRemote(p.ID, w.pin, probedRoom, probedGen, false, nil)
					return nil
				}
			}
			return errDenied
		}
		if h.Kind != cmd.Kind || !h.Device.valid() || h.Device.ID == n.self.ID || h.Device.Pin != w.pin {
			return errDenied
		}
		if cmd.Kind == "pair" {
			if h.Device.ID != cmd.Device.ID {
				return errDenied
			}
			if err := n.confirm(w, n.self, h.Device, false, h.Masked); err != nil {
				return err
			}
			n.mu.Lock()
			n.address[h.Device.ID], n.seenAt[h.Device.ID] = cmd.Address, time.Now()
			n.mu.Unlock()
			return nil
		}
		p, known := n.peer(h.Device.ID)
		if known && p.Pin != w.pin {
			return errDenied
		}
		address := cmd.Address
		if known && h.Trusted {
			if greeting.Target == p.ID && validKey.MatchString(h.Room) && n.track(w, p.ID) {
				n.syncRoom(w, p, h.Room)
			}
			address = n.remember(h.Device.ID, cmd.Address)
		} else if known && greeting.Trusted && greeting.Target == h.Device.ID {
			if p.gen != probedGen {
				return nil
			}
			n.forgetRemote(h.Device.ID, w.pin, probedRoom, probedGen, false, nil)
		}
		usage := ""
		if known && h.Trusted && (h.Usage == "lan" || h.Usage == "account") {
			usage = h.Usage
		}
		n.emit(event{"kind": "seen", "device": h.Device, "address": address, "probed": cmd.Address, "trusted": known && h.Trusted, "usage": usage})
		return nil
	})
}

// remember keeps a working local address when the same device also answers
// over a routed network, and returns the address in use.
func (n *node) remember(id, address string) string {
	local := func(s string) bool {
		a, err := netip.ParseAddrPort(s)
		return err == nil && n.allowed(net.IP(a.Addr().AsSlice()))
	}
	routed := !local(address)
	n.mu.Lock()
	defer n.mu.Unlock()
	old := n.address[id]
	if routed && old != "" && old != address && time.Since(n.seenAt[id]) < 25*time.Second && local(old) {
		return old
	}
	n.address[id], n.seenAt[id] = address, time.Now()
	return address
}
func (n *node) confirm(w *wire, self, d Device, incoming, masked bool) error {
	select {
	case n.pairSlot <- struct{}{}:
		defer func() { <-n.pairSlot }()
	default:
		return errDenied
	}
	if incoming {
		if time.Since(n.lastPrompt) < 5*time.Second {
			return errDenied
		}
		n.lastPrompt = time.Now()
	}
	if old, ok := n.peer(d.ID); ok && old.Pin != w.pin {
		return errDenied
	}
	st := w.ConnectionState()
	// Both certificates and the specific TLS handshake are bound to the
	// comparison. Neither side sends the number over the network.
	a, b := self, d
	if incoming {
		a, b = b, a
	}
	transcript, _ := json.Marshal([]Device{a, b})
	label := "EXPORTER-OpenRemote-pair-v1"
	if w.temporary {
		label = "EXPORTER-OpenRemote-share-v1"
	}
	material, e := st.ExportKeyingMaterial(label, transcript, 8)
	if e != nil {
		return e
	}
	code := fmt.Sprintf("%06d", binary.BigEndian.Uint64(material)%1000000)
	id := token()
	decision := make(chan bool, 1)
	n.mu.Lock()
	n.pending[id] = decision
	n.pendingPeer[id] = d.ID
	n.active[w.Conn] = d.ID
	n.mu.Unlock()
	defer func() {
		n.mu.Lock()
		delete(n.pending, id)
		delete(n.pendingPeer, id)
		n.mu.Unlock()
		n.emit(event{"kind": "dismiss", "id": id})
	}()
	w.SetDeadline(time.Now().Add(65 * time.Second))
	prompt := event{"kind": "confirm", "id": id, "device": d, "code": code, "incoming": incoming}
	if w.temporary {
		prompt["temporary"] = true
		if incoming && w.sharePerms == nil {
			n.mu.Lock()
			p := n.blind.sharePerms
			n.mu.Unlock()
			w.sharePerms = &p
		}
		if w.sharePerms != nil {
			prompt["permissions"] = *w.sharePerms
		}
	}
	n.emit(prompt)
	// A peer may decline while the local confirmation UI is still open.
	// Read the remote decision immediately so a closed connection dismisses
	// both dialogs. Neither decision is sufficient on its own.
	remote := make(chan bool, 1)
	go func() {
		var answer string
		remote <- w.read(&answer) == nil && answer == "approve"
	}()
	local := decision
	timeout := time.NewTimer(60 * time.Second)
	defer timeout.Stop()
	for local != nil || remote != nil {
		select {
		case ok := <-local:
			if !ok {
				if incoming {
					n.refuse(w)
				}
				return errDeclined
			}
			if w.write("approve") != nil {
				return errDeclined
			}
			local = nil
		case ok := <-remote:
			if !ok {
				return errDeclined
			}
			remote = nil
		case <-n.ctx.Done():
			return n.ctx.Err()
		case <-timeout.C:
			return errDeclined
		}
	}
	perms := defaultSharePermissions()
	if w.temporary && w.sharePerms != nil {
		perms = *w.sharePerms
	}
	if masked && incoming {
		reply := hello{Kind: "name", Device: n.self}
		if w.temporary {
			p := perms
			reply.SharePermissions = &p
		}
		if err := w.write(reply); err != nil {
			return err
		}
	} else if masked {
		var h hello
		if err := w.read(&h); err != nil {
			return err
		}
		if h.Kind != "name" || !h.Device.valid() || h.Device.ID != d.ID || h.Device.Pin != d.Pin || h.Device.Platform != d.Platform {
			return errDenied
		}
		d.Name = h.Device.Name
		if w.temporary && h.SharePermissions != nil {
			perms = *h.SharePermissions
		}
	}
	room, err := pairRoom(w)
	if err != nil {
		return err
	}
	n.mu.Lock()
	if n.active[w.Conn] != d.ID || incoming && !n.visible || w.blindCtx != nil && w.blindCtx.Err() != nil {
		n.mu.Unlock()
		return errDenied
	}
	p := identity{Device: d, token: token(), gen: n.nextPeerGenLocked()}
	if w.temporary {
		return n.startShareLocked(w, p, room, incoming, perms)
	}
	if old, ok := n.peers[d.ID]; ok {
		if old.Pin != d.Pin {
			n.mu.Unlock()
			return errDenied
		}
		p.token = old.token
	}
	delete(n.automatic, d.ID)
	if old := n.revoked[d.ID]; old != nil {
		old.cancel()
		delete(n.revoked, d.ID)
	}
	n.peers[d.ID] = p
	n.setRoomLocked(p, room)
	n.mu.Unlock()
	n.emit(event{"kind": "paired", "device": d, "token": p.token, "incoming": incoming, "blindRoom": room})
	return nil
}
func (n *node) close() {
	n.mu.Lock()
	defer n.mu.Unlock()
	for c := range n.active {
		c.Close()
	}
}

func Run(parent context.Context, in io.Reader, out io.Writer) error {
	return run(parent, in, out, true)
}

// RunController cannot be turned into a host by a mobile IPC command.
func RunController(parent context.Context, in io.Reader, out io.Writer) error {
	return run(parent, in, out, false)
}
func run(parent context.Context, in io.Reader, out io.Writer, allowHost bool) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	scan := bufio.NewScanner(in)
	scan.Buffer(nil, 1<<20)
	var init command
	if !scan.Scan() || json.Unmarshal(scan.Bytes(), &init) != nil || init.Kind != "init" {
		return errDenied
	}
	init.Host = allowHost && init.Host
	enc := json.NewEncoder(out)
	n, err := newNode(ctx, init, func(e event) {
		if enc.Encode(e) != nil {
			cancel()
		}
	})
	if err != nil {
		return err
	}
	local, origin, err := startLocalBridge(ctx, http.HandlerFunc(n.bridge), func(next string) {
		n.emit(event{"kind": "origin", "origin": next})
	})
	if err != nil {
		return err
	}
	defer local.close()
	port := 0
	slots := make(chan struct{}, 32)
	if allowHost && init.Host {
		l, err := listenLAN(n.self.Pin)
		if err != nil {
			return err
		}
		defer l.Close()
		port = l.Addr().(*net.TCPAddr).Port
		go func() {
			for {
				c, e := l.Accept()
				if e != nil {
					return
				}
				select {
				case slots <- struct{}{}:
					go func() { defer func() { <-slots }(); _ = n.serve(c) }()
				default:
					c.Close()
				}
			}
		}()
	}
	defer n.close()
	go func() { <-ctx.Done(); local.close(); n.close() }()
	bindings := map[string]string{}
	for _, d := range init.Peers {
		if p, ok := n.peer(d.ID); ok {
			bindings[d.ID] = p.token
		}
	}
	n.emit(event{"kind": "ready", "localPin": n.self.Pin, "port": port, "origin": origin, "token": n.hostToken, "bindings": bindings})
	if init.BlindOrigin != "" {
		n.configureBlind(init.BlindOrigin)
	}
	if allowHost && runtime.GOOS == "windows" {
		go n.browseLocal(slots)
	}
	for scan.Scan() {
		var cmd command
		if json.Unmarshal(scan.Bytes(), &cmd) != nil {
			continue
		}
		switch cmd.Kind {
		case "stop":
			return nil
		case "resume":
			go local.ensureAlive()
			n.refreshBlind(false)
		case "blind-refresh":
			n.refreshBlind(false)
		case "network-changed":
			n.networkChanged(cmd.Online)
		case "occupancy":
			n.reportUsage(cmd.Operation)
		case "visible":
			n.mu.Lock()
			n.visible = cmd.Visible
			n.mu.Unlock()
			if !cmd.Visible {
				n.showBlindCode(false, false)
				n.showBlindCode(false, true)
			}
		case "blind-config":
			n.configureBlind(cmd.BlindOrigin)
		case "blind-invite":
			n.showBlindCode(cmd.Allow, cmd.Temporary, cmd.BlindOrigin)
		case "blind-share-permissions":
			if cmd.SharePermissions != nil {
				n.mu.Lock()
				n.blind.sharePerms = *cmd.SharePermissions
				n.mu.Unlock()
			}
		case "blind-pair":
			n.blindPair(cmd)
		case "show-code":
			n.showCode(cmd.Allow)
		case "public":
			n.allowPublic(cmd.Allow)
		case "auto":
			n.mu.Lock()
			if _, ok := n.peers[cmd.ID]; ok {
				n.automatic[cmd.ID] = cmd.Allow
			}
			n.mu.Unlock()
		case "forget":
			n.forget(cmd.ID, cmd.Addresses...)
		case "reply":
			n.mu.Lock()
			if ch := n.replies[cmd.Ref]; ch != nil {
				select {
				case ch <- cmd.Data:
				default:
				}
			}
			n.mu.Unlock()
		case "call":
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); n.emit(n.call(cmd)) }()
			default:
				n.emit(event{"kind": "result", "ref": cmd.Ref, "id": cmd.ID})
			}
		case "answer":
			n.mu.Lock()
			if ch := n.pending[cmd.ID]; ch != nil {
				select {
				case ch <- cmd.Allow:
				default:
				}
			}
			n.mu.Unlock()
		case "probe", "pair":
			select {
			case slots <- struct{}{}:
				go func() {
					defer func() { <-slots }()
					err := n.discover(cmd)
					if err != nil && cmd.Kind == "pair" {
						n.emit(event{"kind": "failed", "id": cmd.Device.ID, "reason": failure(err)})
					} else if err != nil && cmd.Routed {
						n.emit(event{"kind": "unreachable", "address": cmd.Address, "reason": failure(err)})
					}
				}()
			default:
				if cmd.Kind == "pair" {
					n.emit(event{"kind": "failed", "id": cmd.Device.ID})
				}
			}
		}
	}
	return scan.Err()
}
