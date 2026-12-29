// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"context"
	"errors"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/pepedd864/open-remote/internal/blindsignal"
	sig "github.com/pepedd864/open-remote/internal/signal/client"
	"github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/sdp/v3"
)

type message = proto.Message
type worker struct {
	ws   *websocket.Conn
	in   chan message
	done chan struct{}
}

func (w *worker) next(ctx context.Context, kind string, timeout time.Duration) (message, bool) {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-ctx.Done():
	case <-timer.C:
	case m, ok := <-w.in:
		return m, ok && m.Kind == kind
	}
	return message{}, false
}
func (w *worker) write(ctx context.Context, m message) error {
	c, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return sig.Write(c, w.ws, m)
}
func (n *node) bridge(rw http.ResponseWriter, r *http.Request) {
	role := strings.TrimPrefix(r.URL.Path, "/api/account/")
	hosts := n.workers[role]
	viewer := r.URL.Path == "/api/controller"
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || r.Header.Get("Origin") != "" || len(token) != 64 || (!viewer && (hosts == nil || token != n.hostToken)) {
		http.Error(rw, "forbidden", http.StatusForbidden)
		return
	}
	var dest identity
	var share *oneTimeShare
	var shareFiles bool
	if viewer {
		n.mu.Lock()
		if s := n.blind.share; s != nil && !s.incoming && s.ctx.Err() == nil && s.peer.token == token {
			if !s.claimed {
				s.claimed = true
				share = s
				shareFiles = false
				dest = s.peer
				defer n.endShare(s)
			} else if s.perms.Files {
				share = s
				shareFiles = true
				dest = s.peer
			}
		}
		for _, p := range n.peers {
			if p.token == token {
				dest = p
				break
			}
		}
		n.mu.Unlock()
		if dest.ID == "" {
			http.Error(rw, "forbidden", http.StatusForbidden)
			return
		}
	}
	ws, err := websocket.Accept(rw, r, nil)
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(proto.MessageLimit)
	ctx, cancel := context.WithCancel(n.ctx)
	defer cancel()
	w := &worker{ws: ws, in: make(chan message, 4), done: make(chan struct{})}
	go func() {
		defer close(w.in)
		defer cancel()
		for {
			m, e := sig.Read(ctx, ws)
			if e != nil {
				return
			}
			select {
			case w.in <- m:
			case <-ctx.Done():
				return
			default:
				return
			}
		}
	}()
	if viewer {
		if share != nil {
			err = n.outgoingShare(ctx, w, share, shareFiles)
		} else {
			err = n.outgoing(ctx, w, dest)
		}
		if err != nil {
			var dial *net.OpError
			reason := message{Kind: "error", ErrorCode: proto.ErrLANNoAnswer, Error: "对方设备没有响应，请稍后重试"}
			if errors.Is(err, errBlindUnavailable) {
				reason.ErrorCode, reason.Error = proto.ErrLANUnreachable, "找不到设备，请确认对方已开启跨网信令"
			} else if errors.As(err, &dial) && dial.Op == "dial" {
				reason.ErrorCode, reason.Error = proto.ErrLANUnreachable, "找不到设备，请确认两端在同一局域网或组网内"
			}
			_ = w.write(ctx, reason)
		}
		return
	}
	reg, ok := w.next(ctx, "register", 6*time.Second)
	if !ok || reg.Device == nil || reg.Device.ID != n.self.ID || !reg.Device.Accepts {
		return
	}
	if role == "terminal" {
		hosts = n.term(reg.Source)
		if hosts == nil {
			return
		}
	}
	if w.write(ctx, message{Kind: "ready", LAN: true}) != nil {
		return
	}
	select {
	case <-ctx.Done():
		return
	case hosts <- w:
	}
	select {
	case <-n.ctx.Done():
	case <-w.done:
	}
}
func (n *node) term(id string) chan *worker {
	n.mu.Lock()
	defer n.mu.Unlock()
	if _, ok := n.peers[id]; !ok {
		return nil
	}
	if n.terminals[id] == nil {
		n.terminals[id] = make(chan *worker)
	}
	return n.terminals[id]
}
func roleFor(mode string) string {
	switch mode {
	case proto.ModeView, proto.ModeControl:
		return "host"
	case proto.ModeTerminal:
		return "terminal"
	case proto.ModeFiles:
		return "files"
	}
	return ""
}
func validGrant(mode string, m message) bool {
	if m.Mode != mode && !(mode == proto.ModeControl && m.Mode == proto.ModeView) {
		return false
	}
	switch m.Mode {
	case proto.ModeControl:
		return true
	case proto.ModeView:
		return !m.Clipboard && !m.Microphone && !m.Gamepad
	case proto.ModeTerminal:
		return !m.Files && !m.Audio && !m.Clipboard && !m.Microphone && !m.Gamepad
	case proto.ModeFiles:
		return m.Files && !m.Audio && !m.Clipboard && !m.Microphone && !m.Gamepad
	}
	return false
}
func accept(m message, profile string) message {
	return message{
		Kind:       "accepted",
		Mode:       m.Mode,
		Profile:    profile,
		Audio:      m.Audio,
		Clipboard:  m.Clipboard,
		Files:      m.Files,
		Microphone: m.Microphone,
		Gamepad:    m.Gamepad,
		LAN:        true,
	}
}
func (n *node) outgoing(ctx context.Context, w *worker, p identity) error {
	join, ok := w.next(ctx, "join", 8*time.Second)
	if !ok || join.Target != p.ID || join.Source != n.self.ID || roleFor(join.Mode) == "" || join.RelayOnly || join.AssistTarget != "" || join.Code != "" {
		return errDenied
	}
	n.mu.Lock()
	address := n.address[p.ID]
	fresh := time.Since(n.seenAt[p.ID]) < blindLanFresh
	link := n.blind.links[p.ID]
	var remote *wire
	var scope context.Context
	if link != nil {
		remote, scope = link.presence, link.sessionCtx
	}
	n.mu.Unlock()
	if remote == nil || (address != "" && fresh) {
		reached := false
		err := n.dial(address, true, func(c *wire) error {
			reached = true
			return n.sessionOn(ctx, w, p, join, c, "")
		})
		if err == nil || reached || remote == nil || ctx.Err() != nil {
			return err
		}
	}
	ticket := newBlindKey()
	if scope.Err() != nil || remote.write(hello{Kind: "connect", Ticket: ticket}) != nil {
		return errBlindUnavailable
	}
	attempt, cancel := context.WithCancel(scope)
	defer cancel()
	stop := context.AfterFunc(ctx, cancel)
	defer stop()
	return n.blindStream(attempt, remote.site, blindsignal.Inbox("session", ticket), false, p.Pin, blindJoin, func(c *wire) error {
		return n.sessionOn(ctx, w, p, join, c, ticket)
	})
}

// sessionOn 在已认证的连接上请求会话。
func (n *node) sessionOn(ctx context.Context, w *worker, p identity, join message, c *wire, ticket string) error {
	if !n.trackSession(c, p) || c.pin != p.Pin {
		return errDenied
	}
	cancel := context.AfterFunc(ctx, func() { c.Close() })
	defer cancel()
	if c.write(hello{Kind: "session", Device: n.self, Target: p.ID, Mode: join.Mode, Profile: join.Profile, Ticket: ticket}) != nil || w.write(ctx, message{Kind: "waiting"}) != nil {
		return errDenied
	}
	c.SetReadDeadline(time.Now().Add(60 * time.Second))
	var grant message
	if c.read(&grant) != nil {
		return errDenied
	}
	if grant.Kind == "handoff" && roleFor(join.Mode) == "host" {
		if ctx.Err() != nil || c.write(message{Kind: "handoff-ready"}) != nil {
			return errDenied
		}
		grant = message{}
		if c.read(&grant) != nil {
			return errDenied
		}
	}
	if grant.Kind == "busy" || grant.Kind == "denied" {
		code, desc := proto.ErrIncomingSession, "其他设备正在控制这台电脑"
		if grant.Kind == "denied" {
			code, desc = proto.ErrDeclined, "对方未同意连接"
		}
		return w.write(ctx, message{Kind: "error", ErrorCode: code, Error: desc})
	}
	if grant.Kind != "accepted" || !validGrant(join.Mode, grant) || c.share != nil && !c.share.allows(grant) {
		return errDenied
	}
	return n.exchange(w, c, accept(grant, join.Profile), false, nil)
}

func (n *node) incoming(c *wire, p identity, h hello) error {
	return n.incomingOn(c, p, h, false)
}

func (n *node) incomingOn(c *wire, p identity, h hello, blind bool) error {
	role := roleFor(h.Mode)
	if role == "" {
		return errDenied
	}
	if c.share != nil && role == "files" && !c.share.perms.Files {
		return errDenied
	}
	if _, ok := proto.VideoProfile(h.Profile); !ok && role == "host" {
		return errDenied
	}
	var slot *desktopSession
	var approved string
	if role == "host" {
		var err error
		slot, approved, err = n.reserveDesktop(c, p, h.Mode)
		if err != nil {
			return err
		}
		defer n.releaseDesktop(slot)
		if approved != "" {
			h.Mode = approved
		}
	}
	prepare := event{"kind": "prepare", "role": role, "id": p.ID}
	if c.share != nil {
		prepare["temporary"] = true
	}
	n.emit(prepare)
	hosts := n.workers[role]
	if role == "terminal" {
		hosts = n.term(p.ID)
	}
	var w *worker
	select {
	case <-n.ctx.Done():
		return n.ctx.Err()
	case w = <-hosts:
	case <-time.After(7 * time.Second):
		return errDenied
	}
	defer close(w.done)
	if !n.trackSession(c, p) {
		return errDenied
	}
	n.mu.Lock()
	auto := n.automatic[p.ID]
	n.mu.Unlock()
	req := message{Kind: "request", LAN: true, Blind: blind, Temporary: c.share != nil, Verified: c.share != nil || auto || approved != "", Mode: h.Mode, Profile: h.Profile, Source: p.ID, Requester: &proto.DeviceLabel{Name: p.Name, Platform: p.Platform}}
	if c.share != nil {
		if role == "host" {
			req.Audio = c.share.perms.Audio
			req.Clipboard = c.share.perms.Clipboard
			req.Microphone = c.share.perms.Microphone
			req.Gamepad = c.share.perms.Gamepad
		} else if role == "files" {
			req.Files = true
		}
	}
	if w.write(n.ctx, req) != nil {
		return errDenied
	}
	approval, ok := w.next(n.ctx, "approval", 46*time.Second)
	if !n.trackSession(c, p) {
		return errDenied
	}
	if !ok || approval.Mode == "deny" {
		_ = c.write(message{Kind: "denied"})
		return errDenied
	}
	if !validGrant(h.Mode, approval) || c.share != nil && !c.share.allows(approval) {
		return errDenied
	}
	grant := accept(approval, h.Profile)
	if c.write(grant) != nil {
		return errDenied
	}
	return n.exchange(w, c, grant, true, slot)
}

// Accept only UDP host candidates on the authenticated TCP path, including
// on multi-homed computers. Never forward arbitrary URLs or TURN credentials.
//
// A subnet router may translate the viewer's address, so the host sees the
// router instead. With translated set, drop those private candidates: the
// viewer still reaches the host, which learns the return path from its checks.
func description(m message, kind string, ip net.IP, translated bool) (message, error) {
	if m.Kind != kind || len(m.SDP) > 64<<10 {
		return message{}, errDenied
	}
	var desc sdp.SessionDescription
	if desc.Unmarshal([]byte(m.SDP)) != nil {
		return message{}, errDenied
	}
	found, dropped := false, false
	check := func(attrs *[]sdp.Attribute) bool {
		kept := make([]sdp.Attribute, 0, len(*attrs))
		for _, a := range *attrs {
			if !strings.EqualFold(a.Key, "candidate") {
				kept = append(kept, a)
				continue
			}
			f := strings.Fields(a.Value)
			if len(f) < 8 || !strings.EqualFold(f[2], "udp") || f[6] != "typ" || f[7] != "host" {
				return false
			}
			found = true
			if addr := net.ParseIP(f[4]); !ip.Equal(addr) {
				if !translated || !routable(addr) {
					return false
				}
				dropped = true
				continue
			}
			kept = append(kept, a)
		}
		*attrs = kept
		return true
	}
	if !check(&desc.Attributes) {
		return message{}, errDenied
	}
	for _, d := range desc.MediaDescriptions {
		if !check(&d.Attributes) {
			return message{}, errDenied
		}
	}
	if !found {
		return message{}, errDenied
	}
	if dropped {
		out, err := desc.Marshal()
		if err != nil {
			return message{}, err
		}
		m.SDP = string(out)
	}
	return message{Kind: kind, SDP: m.SDP}, nil
}
func (n *node) exchange(w *worker, c *wire, grant message, host bool, slot *desktopSession) error {
	ctx := n.ctx
	var local, remote net.IP
	if c.site != nil {
		ctx = c.blindCtx
		ice, err := c.blindICE()
		if err != nil {
			return errBlindUnavailable
		}
		grant = acceptBlind(grant, grant.Profile, ice)
	} else {
		local = c.LocalAddr().(*net.TCPAddr).IP
		remote = c.RemoteAddr().(*net.TCPAddr).IP
		grant.LANIP = local.String()
	}
	validate := func(m message, kind string, ip net.IP, translated bool) (message, error) {
		if c.site != nil {
			return blindDescription(m, kind)
		}
		return description(m, kind, ip, translated)
	}
	if e := w.write(ctx, grant); e != nil {
		return e
	}
	for _, kind := range []string{"offer", "answer"} {
		if (kind == "offer") == host {
			m, ok := w.next(ctx, kind, 25*time.Second)
			if !ok {
				return errDenied
			}
			msg, err := validate(m, kind, local, false)
			if err != nil {
				return err
			}
			if err := c.write(msg); err != nil {
				return err
			}
		} else {
			c.SetReadDeadline(time.Now().Add(25 * time.Second))
			var m message
			if err := c.read(&m); err != nil {
				return err
			}
			msg, err := validate(m, kind, remote, host)
			if err != nil {
				return err
			}
			if err := w.write(ctx, msg); err != nil {
				return err
			}
		}
	}
	var replace <-chan struct{}
	if slot != nil {
		n.mu.Lock()
		slot.ready = true
		replace = slot.replace
		n.mu.Unlock()
	}
	// Hold authorization for the entire session, including after ICE succeeds.
	// A revoked peer closes the socket and both helpers immediately.
	end := make(chan message, 1)
	go func() {
		var m message
		c.SetReadDeadline(time.Now().Add(25 * time.Second))
		for c.read(&m) == nil && m.Kind == "ping" {
			m = message{}
			c.SetReadDeadline(time.Now().Add(25 * time.Second))
		}
		end <- m
	}()
	ticker := time.NewTicker(8 * time.Second)
	defer ticker.Stop()
	// 解绑取消跨网会话后仍向本地助手发送结束通知。
	for {
		select {
		case <-ctx.Done():
			_ = w.write(n.ctx, message{Kind: "end"})
			return nil
		case <-replace:
			end := message{Kind: "end", ErrorCode: proto.ErrTakenOver}
			_ = w.write(ctx, end)
			_ = c.write(end)
			return nil
		case m := <-w.in:
			_ = c.write(message{Kind: "end", ErrorCode: m.ErrorCode})
			return nil
		case m := <-end:
			_ = w.write(n.ctx, message{Kind: "end", ErrorCode: m.ErrorCode})
			return nil
		case <-ticker.C:
			if c.write(message{Kind: "ping"}) != nil {
				_ = w.write(n.ctx, message{Kind: "end"})
				return nil
			}
		}
	}
}

// localBridge owns the 127.0.0.1 HTTP signaling server used by local viewers
// and hosts. On iOS, background suspension reclaims listening TCP sockets; the
// supervisor re-binds automatically and notifies Flutter whenever the origin
// changes, and ensureAlive probes/rebinds immediately on foreground resume.
type localBridge struct {
	mu       sync.Mutex
	ctx      context.Context
	handler  http.Handler
	onOrigin func(string)
	addr     string
	ln       net.Listener
	srv      *http.Server
	wake     chan struct{}
	probing  bool
	closed   bool
}

func newLocalHTTPServer(handler http.Handler) *http.Server {
	return &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		MaxHeaderBytes:    8192,
	}
}

func startLocalBridge(ctx context.Context, handler http.Handler, onOrigin func(string)) (*localBridge, string, error) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, "", err
	}
	b := &localBridge{
		ctx:      ctx,
		handler:  handler,
		onOrigin: onOrigin,
		addr:     ln.Addr().String(),
		ln:       ln,
		srv:      newLocalHTTPServer(handler),
		wake:     make(chan struct{}, 1),
	}
	go b.supervise()
	return b, "http://" + b.addr, nil
}

func (b *localBridge) supervise() {
	for {
		b.mu.Lock()
		ln, srv, closed := b.ln, b.srv, b.closed
		b.mu.Unlock()
		if closed || b.ctx.Err() != nil {
			return
		}
		if ln != nil && srv != nil {
			_ = srv.Serve(ln)
			_ = ln.Close()
			_ = srv.Close()
			b.mu.Lock()
			if b.ln == ln {
				b.ln = nil
				b.srv = nil
			}
			closed = b.closed
			b.mu.Unlock()
			if closed || b.ctx.Err() != nil {
				return
			}
		}
		if b.rebind() {
			continue
		}
		timer := time.NewTimer(250 * time.Millisecond)
		select {
		case <-b.ctx.Done():
			timer.Stop()
			return
		case <-b.wake:
			timer.Stop()
		case <-timer.C:
		}
	}
}

func (b *localBridge) rebind() bool {
	b.mu.Lock()
	if b.closed || b.ctx.Err() != nil {
		b.mu.Unlock()
		return false
	}
	if b.ln != nil {
		b.mu.Unlock()
		return true
	}
	prev := b.addr
	b.mu.Unlock()

	ln, err := net.Listen("tcp4", prev)
	if err != nil {
		ln, err = net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return false
		}
	}
	srv := newLocalHTTPServer(b.handler)
	addr := ln.Addr().String()

	b.mu.Lock()
	if b.closed || b.ctx.Err() != nil {
		b.mu.Unlock()
		_ = ln.Close()
		return false
	}
	if b.ln != nil {
		b.mu.Unlock()
		_ = ln.Close()
		return true
	}
	b.ln = ln
	b.srv = srv
	b.addr = addr
	b.mu.Unlock()

	if b.onOrigin != nil {
		b.onOrigin("http://" + addr)
	}
	return true
}

func (b *localBridge) ensureAlive() {
	b.mu.Lock()
	if b.closed || b.ctx.Err() != nil || b.probing {
		b.mu.Unlock()
		return
	}
	b.probing = true
	ln, addr := b.ln, b.addr
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		b.probing = false
		b.mu.Unlock()
	}()

	if ln != nil && addr != "" {
		conn, err := net.DialTimeout("tcp4", addr, 250*time.Millisecond)
		if err == nil {
			_ = conn.Close()
			return
		}
		var oldSrv *http.Server
		b.mu.Lock()
		if b.ln == ln {
			oldSrv = b.srv
			b.ln = nil
			b.srv = nil
		}
		b.mu.Unlock()
		_ = ln.Close()
		if oldSrv != nil {
			_ = oldSrv.Close()
		}
	}
	b.rebind()
	b.signalWake()
}

func (b *localBridge) signalWake() {
	select {
	case b.wake <- struct{}{}:
	default:
	}
}

func (b *localBridge) close() {
	b.mu.Lock()
	b.closed = true
	ln, srv := b.ln, b.srv
	b.ln = nil
	b.srv = nil
	b.mu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
	if srv != nil {
		_ = srv.Close()
	}
	b.signalWake()
}
