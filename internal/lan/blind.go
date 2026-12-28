// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/pepedd864/open-remote/internal/blindsignal"
	sig "github.com/pepedd864/open-remote/internal/signal/client"
	"github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/ice/v4"
	"github.com/pion/sdp/v3"
)

const (
	blindHandshake = 15 * time.Second
	blindJoin      = 20 * time.Second
	blindTicketTTL = 5 * time.Minute
	blindLanFresh  = 26 * time.Second
	blindPulse     = 30 * time.Second
	// 房间被对端旧连接占满时的重试间隔与连续次数上限。
	blindRoomRetry   = 750 * time.Millisecond
	blindRoomRetries = 8
)

var errBlindUnavailable = errors.New("跨网连接失败，请确认对方已开启跨网信令")

// 跨网站点与配对通道的状态由 node.mu 保护。
type blindState struct {
	host       bool
	origin     string
	site       *blindsignal.Site
	ctx        context.Context
	cancel     context.CancelFunc
	links      map[string]*blindLink
	invite     *blindInvitationState
	share      *oneTimeShare
	sharePerms SharePermissions
}

type blindInvitationState struct {
	ticket string
	cancel context.CancelFunc
	ctx    context.Context
}

type blindLink struct {
	room      string
	ctx       context.Context
	cancel    context.CancelFunc
	presence  *wire
	pending   chan struct{}
	unpairAck chan struct{}
}

func (l *blindLink) stop() {
	if l.cancel != nil {
		l.cancel()
	}
	l.ctx, l.cancel, l.presence = nil, nil, nil
}

func hostPlatform(platform string) bool {
	return platform == "windows" || platform == "macos" || platform == "linux"
}

func newBlindKey() string { var buf [32]byte; rand.Read(buf[:]); return hex.EncodeToString(buf[:]) }

// pairRoom 在双方确认后生成这对设备独有的会合标识。
func pairRoom(w *wire) (string, error) {
	st := w.ConnectionState()
	material, err := st.ExportKeyingMaterial("EXPORTER-OpenRemote-rendezvous-v1", nil, 32)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(material), nil
}

// syncRoom 给旧版已配对设备补齐会合标识。
func (n *node) syncRoom(w *wire, p identity, remote string) string {
	n.mu.Lock()
	if n.peers[p.ID].token != p.token || n.active[w.Conn] != p.ID || p.Pin != w.pin {
		n.mu.Unlock()
		return ""
	}
	link := n.blind.links[p.ID]
	if link != nil && (remote == "" || remote == link.room || n.self.Pin < p.Pin) {
		n.mu.Unlock()
		return link.room
	}
	if remote == "" {
		remote, _ = pairRoom(w)
	}
	if !validKey.MatchString(remote) {
		n.mu.Unlock()
		return ""
	}
	n.setRoomLocked(p, remote)
	n.mu.Unlock()
	n.emit(event{"kind": "blind-room", "id": p.ID, "token": p.token, "room": remote})
	return remote
}

func (n *node) setRoomLocked(p identity, room string) {
	if old := n.blind.links[p.ID]; old != nil {
		old.stop()
	}
	l := &blindLink{room: room}
	n.blind.links[p.ID] = l
	n.startLinkLocked(p, l)
}

func (n *node) startLinkLocked(p identity, l *blindLink) {
	b := &n.blind
	if b.site == nil || p.Pin == n.self.Pin || !b.host && !hostPlatform(p.Platform) {
		return
	}
	l.ctx, l.cancel = context.WithCancel(b.ctx)
	l.pending = make(chan struct{}, 4)
	l.unpairAck = make(chan struct{}, 1)
	go n.blindPresence(l.ctx, b.site, l, p)
}

func (n *node) startRevokeLocked(r *revokedPeer) {
	b := &n.blind
	if b.site == nil || r.Room == "" || r.Pin == n.self.Pin || r.active || (r.Platform != "" && !b.host && !hostPlatform(r.Platform)) {
		return
	}
	r.active = true
	go n.blindRevoke(r, b.site, b.ctx)
}

func (n *node) blindRevoke(r *revokedPeer, site *blindsignal.Site, blindCtx context.Context) {
	ctx, cancel := context.WithCancel(blindCtx)
	stop := context.AfterFunc(r.ctx, cancel)
	defer stop()
	defer cancel()
	defer func() {
		n.mu.Lock()
		if n.revoked[r.ID] == r {
			r.active = false
		}
		n.mu.Unlock()
	}()
	room := blindsignal.Room("presence:"+site.Origin, r.Room, pairPins(n.self.Pin, r.Pin))
	retry := time.Second
	full := 0
	for ctx.Err() == nil {
		delivered := false
		err := n.blindStream(ctx, site, room, n.self.Pin < r.Pin, r.Pin, 10*time.Minute, func(w *wire) error {
			if err := w.write(hello{Kind: "unpair", Device: n.self, Target: r.ID, Room: r.Room}); err != nil {
				return err
			}
			for range 2 {
				w.SetReadDeadline(time.Now().Add(10 * time.Second))
				var m hello
				if err := w.read(&m); err != nil {
					return err
				}
				switch m.Kind {
				case "online":
					continue
				case "unpaired":
					delivered = true
					return nil
				case "unpair":
					if m.Device.ID != r.ID || m.Device.Pin != w.pin || m.Target != n.self.ID {
						return errDenied
					}
					if w.write(hello{Kind: "unpaired"}) == nil {
						w.waitClose(time.Second)
					}
					delivered = true
					return nil
				default:
					return errDenied
				}
			}
			return errDenied
		})
		if delivered {
			n.finishRevoke(r)
			return
		}
		if ctx.Err() != nil {
			return
		}
		wait := retry
		if errors.Is(err, blindsignal.ErrRoomFull) {
			full++
			if full <= blindRoomRetries {
				wait = blindRoomRetry
			} else {
				retry = min(60*time.Second, 2*retry)
			}
		} else {
			full = 0
			retry = min(60*time.Second, 2*retry)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

func (n *node) configureBlind(origin string) {
	n.mu.Lock()
	b := &n.blind
	if b.cancel != nil {
		b.cancel()
	}
	for _, l := range b.links {
		l.stop()
	}
	for _, r := range n.revoked {
		r.active = false
	}
	b.share = nil
	b.site, b.ctx, b.cancel, b.invite, b.origin = nil, nil, nil, nil, origin
	n.mu.Unlock()
	if origin == "" {
		return
	}
	clients, err := sig.Clients()
	if err != nil || n.startBlind(origin, clients...) != nil {
		n.blindError(origin, "unavailable")
	}
}

func (n *node) startBlind(origin string, clients ...*http.Client) error {
	site, err := blindsignal.NewSite(origin, clients...)
	if err != nil {
		return err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	b := &n.blind
	b.origin, b.site = site.Origin, site
	b.ctx, b.cancel = context.WithCancel(n.ctx)
	for id, l := range b.links {
		n.startLinkLocked(n.peers[id], l)
	}
	for _, r := range n.revoked {
		n.startRevokeLocked(r)
	}
	return nil
}

func (n *node) blindError(origin, reason string) {
	n.emit(event{"kind": "blind-error", "reason": reason, "origin": origin})
}

// blindStream 在 WSS 字节流上建立双方认证的 TLS 通道。
func (n *node) blindStream(ctx context.Context, site *blindsignal.Site, room string, server bool, pin string, wait time.Duration, handle func(*wire) error) error {
	session, cancel := context.WithCancel(ctx)
	defer cancel()
	timer := time.AfterFunc(wait, cancel)
	defer timer.Stop()
	raw, err := site.Join(session, room)
	if err != nil {
		if ctx.Err() == nil && session.Err() != nil {
			return context.DeadlineExceeded
		}
		return err
	}
	if !timer.Stop() || session.Err() != nil {
		raw.Close()
		return context.DeadlineExceeded
	}
	stop := context.AfterFunc(session, func() { raw.Close() })
	defer stop()
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, NextProtos: []string{protocol}, Certificates: []tls.Certificate{n.cert}}
	var c *tls.Conn
	if server {
		cfg.ClientAuth = tls.RequireAnyClientCert
		c = tls.Server(raw, cfg)
	} else {
		if !validKey.MatchString(pin) {
			raw.Close()
			return errDenied
		}
		cfg.InsecureSkipVerify = true
		c = tls.Client(raw, cfg)
	}
	return n.runConn(c, blindHandshake, func(w *wire) error {
		if session.Err() != nil || w.pin == n.self.Pin || (pin != "" && w.pin != pin) {
			return errDenied
		}
		w.blindCtx = session
		w.site = site
		return handle(w)
	})
}

// blindPresence 维护每对设备共用的双向状态通道。
func (n *node) blindPresence(ctx context.Context, site *blindsignal.Site, l *blindLink, p identity) {
	room := blindsignal.Room("presence:"+site.Origin, l.room, pairPins(n.self.Pin, p.Pin))
	stillPaired := func() bool {
		cur, ok := n.peer(p.ID)
		return ok && cur.token == p.token
	}
	retry := time.Second
	full := 0
	for ctx.Err() == nil && stillPaired() {
		online := false
		established := false
		err := n.blindStream(ctx, site, room, n.self.Pin < p.Pin, p.Pin, 10*time.Minute, func(w *wire) error {
			if !n.track(w, p.ID) {
				return errDenied
			}
			if w.write(hello{Kind: "online", Device: n.self, Target: p.ID, Usage: n.usageFor(p.Device), Trusted: n.blind.host}) != nil {
				return errDenied
			}
			var h hello
			if w.read(&h) != nil {
				return errDenied
			}
			if h.Kind == "unpair" {
				if h.Device.ID != p.ID || h.Device.Pin != w.pin || h.Target != n.self.ID || (h.Room != "" && h.Room != l.room) {
					return errDenied
				}
				_, link := n.forgetRemote(p.ID, w.pin, l.room, w)
				if w.write(hello{Kind: "unpaired"}) == nil {
					w.waitClose(3 * time.Second)
				}
				if link != nil {
					link.stop()
				}
				return nil
			}
			if h.Kind != "online" || h.Device.ID != p.ID || h.Device.Pin != w.pin || h.Device.Platform != p.Platform || h.Target != n.self.ID {
				return errDenied
			}
			n.mu.Lock()
			if ctx.Err() != nil || l.ctx != ctx || n.peers[p.ID].token != p.token {
				n.mu.Unlock()
				return errDenied
			}
			l.presence = w
			slots := l.pending
			n.mu.Unlock()
			defer func() {
				n.mu.Lock()
				if l.presence == w {
					l.presence = nil
				}
				n.mu.Unlock()
			}()
			report := func(usage string, up bool) {
				if ctx.Err() == nil && stillPaired() {
					n.emit(event{"kind": "blind-presence", "id": p.ID, "token": p.token, "online": up, "usage": usage, "origin": site.Origin})
				}
			}
			online = h.Trusted && hostPlatform(p.Platform)
			report(h.Usage, online)
			established = true
			retry, full = time.Second, 0
			sendCtx, stop := context.WithCancel(ctx)
			defer stop()
			go func() {
				ticker := time.NewTicker(blindPulse)
				defer ticker.Stop()
				for {
					select {
					case <-sendCtx.Done():
						return
					case <-ticker.C:
						if !stillPaired() || w.write(hello{Kind: "pulse", Usage: n.usageFor(p.Device)}) != nil {
							w.Close()
							return
						}
					}
				}
			}()
			for {
				w.SetReadDeadline(time.Now().Add(3 * blindPulse))
				var m hello
				if err := w.read(&m); err != nil {
					return err
				}
				switch m.Kind {
				case "pulse":
					report(m.Usage, online)
				case "unpair":
					if m.Device.ID != p.ID || m.Device.Pin != w.pin || m.Target != n.self.ID || (m.Room != "" && m.Room != l.room) {
						return errDenied
					}
					if online {
						report("", false)
					}
					stop()
					_, link := n.forgetRemote(p.ID, w.pin, l.room, w)
					if w.write(hello{Kind: "unpaired"}) == nil {
						w.waitClose(3 * time.Second)
					}
					if link != nil {
						link.stop()
					}
					return nil
				case "unpaired":
					select {
					case l.unpairAck <- struct{}{}:
					default:
					}
					return nil
				case "connect":
					if !stillPaired() || !n.blind.host || !validKey.MatchString(m.Ticket) {
						return errDenied
					}
					select {
					case slots <- struct{}{}:
						go func(ticket string) {
							defer func() { <-slots }()
							n.acceptBlindSession(ctx, site, p, ticket)
						}(m.Ticket)
					default:
						return errDenied
					}
				default:
					return errDenied
				}
			}
		})
		if ctx.Err() != nil || !stillPaired() {
			return
		}
		if online || errors.Is(err, blindsignal.ErrRefused) {
			n.emit(event{"kind": "blind-presence", "id": p.ID, "token": p.token, "online": false, "usage": "", "origin": site.Origin})
		}
		wait := retry
		switch {
		case errors.Is(err, blindsignal.ErrRoomFull):
			full++
			if full <= blindRoomRetries {
				wait = blindRoomRetry
			} else {
				retry = min(30*time.Second, 2*retry)
			}
		case established:
			// 会话建立过又断开，通常是对端重启了，立即重建。
			retry, full = time.Second, 0
			wait = blindRoomRetry
		default:
			full = 0
			retry = min(30*time.Second, 2*retry)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

func pairPins(a, b string) string {
	if b < a {
		a, b = b, a
	}
	return a + b
}

func (n *node) acceptBlindSession(ctx context.Context, site *blindsignal.Site, p identity, ticket string) {
	_ = n.blindStream(ctx, site, blindsignal.Inbox("session", ticket), true, p.Pin, blindJoin, func(w *wire) error {
		var h hello
		if w.read(&h) != nil || h.Kind != "session" || h.Target != n.self.ID || h.Device.ID != p.ID || h.Device.Pin != p.Pin || h.Ticket != ticket || !n.track(w, p.ID) {
			return errDenied
		}
		return n.incomingOn(w, p, h, true)
	})
}

// blindInviteShow 只允许可见的桌面端主动打开一次性邀请。
func (n *node) blindInviteShow(allow bool) { n.showBlindCode(allow, false) }
func (n *node) showBlindCode(allow, temporary bool) {
	n.mu.Lock()
	b := &n.blind
	if b.invite != nil {
		b.invite.cancel()
		b.invite = nil
	}
	if !allow || !n.visible || !b.host || b.site == nil {
		n.mu.Unlock()
		return
	}
	site := b.site
	ttl := blindTicketTTL
	kind := "pair"
	if temporary {
		ttl = 10 * time.Minute
		kind = "share"
	}
	ctx, cancel := context.WithTimeout(b.ctx, ttl)
	inv := &blindInvitationState{ctx: ctx, cancel: cancel, ticket: newBlindKey()}
	b.invite = inv
	n.mu.Unlock()
	ticket := inv.ticket
	go func() {
		defer cancel()
		code, createErr := site.CreateCode(ctx, blindsignal.Invitation{Ticket: ticket, Pin: n.self.Pin, Temporary: temporary})
		if createErr != nil {
			n.mu.Lock()
			current := b.invite == inv
			if current {
				b.invite = nil
			}
			n.mu.Unlock()
			if current {
				n.blindError(site.Origin, "unavailable")
			}
			return
		}
		if code != "" {
			defer func() {
				cleanup, stop := context.WithTimeout(n.ctx, 4*time.Second)
				defer stop()
				_ = site.CancelCode(cleanup, code, ticket)
			}()
		}
		n.mu.Lock()
		currentInvite := b.invite == inv && ctx.Err() == nil
		n.mu.Unlock()
		if !currentInvite {
			return
		}
		e := event{"kind": "blind-invite", "code": code, "temporary": temporary, "origin": site.Origin}
		if !temporary {
			e["ticket"] = ticket
			e["pin"] = n.self.Pin
		}
		n.emit(e)
		err := n.blindStream(ctx, site, blindsignal.Inbox("invite", ticket), true, "", ttl, func(w *wire) error {
			w.temporary = temporary
			var h hello
			if w.read(&h) != nil || !h.Device.valid() || h.Device.ID == n.self.ID || h.Device.Pin != w.pin || h.Kind != kind || !n.spendTicket(h.Ticket) {
				return errDenied
			}
			if old, paired := n.peer(h.Device.ID); paired && old.Pin != w.pin {
				return errDenied
			}
			self := n.self
			self.Name = "OpenRemote"
			if w.write(hello{Kind: kind, Device: self, Masked: true}) != nil {
				return errDenied
			}
			return n.confirm(w, self, h.Device, true, true)
		})
		n.mu.Lock()
		current := b.invite == inv
		if current {
			b.invite = nil
		}
		n.mu.Unlock()
		if current && err != nil {
			n.blindError(site.Origin, blindReason(err, ctx))
		}
	}()
}

func (n *node) spendTicket(value string) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	inv := n.blind.invite
	if !n.visible || inv == nil || inv.ctx.Err() != nil || inv.ticket == "" || subtle.ConstantTimeCompare([]byte(inv.ticket), []byte(value)) != 1 {
		return false
	}
	inv.ticket = ""
	return true
}

func blindReason(err error, ctx context.Context) string {
	switch {
	case errors.Is(err, errDeclined):
		return "declined"
	case errors.Is(ctx.Err(), context.DeadlineExceeded), errors.Is(err, context.DeadlineExceeded), errors.Is(err, blindsignal.ErrNoPeer):
		return "expired"
	case errors.Is(err, errDenied), errors.Is(err, blindsignal.ErrInvalidCode):
		return "invalid"
	}
	return "unavailable"
}

func (n *node) blindPair(cmd command) {
	n.mu.Lock()
	site, ctx, origin := n.blind.site, n.blind.ctx, n.blind.origin
	n.mu.Unlock()
	if site == nil {
		n.blindError(origin, "invalid")
		return
	}
	go func() {
		kind := "pair"
		if cmd.Code != "" {
			invite, err := site.RedeemCode(ctx, cmd.Code)
			if err != nil {
				if ctx.Err() == nil {
					n.blindError(origin, blindReason(err, ctx))
				}
				return
			}
			if (len(cmd.Code) == 9) != invite.Temporary {
				n.blindError(origin, "invalid")
				return
			}
			cmd.Device.Pin, cmd.Ticket = invite.Pin, invite.Ticket
			if invite.Temporary {
				kind = "share"
			}
		}
		if !validKey.MatchString(cmd.Ticket) || !validKey.MatchString(cmd.Device.Pin) || cmd.Device.Pin == n.self.Pin {
			n.blindError(origin, "invalid")
			return
		}
		err := n.blindStream(ctx, site, blindsignal.Inbox("invite", cmd.Ticket), false, cmd.Device.Pin, blindJoin, func(w *wire) error {
			w.temporary = kind == "share"
			if w.write(hello{Kind: kind, Device: n.self, Ticket: cmd.Ticket}) != nil {
				return errDenied
			}
			var h hello
			if w.read(&h) != nil || h.Kind != kind || !h.Device.valid() || h.Device.ID == n.self.ID || h.Device.Pin != w.pin || !hostPlatform(h.Device.Platform) {
				return errDenied
			}
			return n.confirm(w, n.self, h.Device, false, h.Masked)
		})
		if err != nil && ctx.Err() == nil {
			n.blindError(origin, blindReason(err, ctx))
		}
	}()
}

// blindICE 从当前站点获取本端会话使用的 ICE 服务。
func (w *wire) blindICE() ([]proto.ICEServer, error) {
	ctx, cancel := context.WithTimeout(w.blindCtx, 6*time.Second)
	defer cancel()
	return w.site.ICE(ctx)
}

// blindDescription 只转发对端自己的 UDP 候选，不接受任何服务器或中继配置。
func blindDescription(m message, kind string) (message, error) {
	if m.Kind != kind || len(m.SDP) > 64<<10 || !strings.HasPrefix(m.SDP, "v=0") {
		return message{}, errDenied
	}
	var desc sdp.SessionDescription
	if desc.Unmarshal([]byte(m.SDP)) != nil {
		return message{}, errDenied
	}
	found := false
	check := func(attrs *[]sdp.Attribute) bool {
		for _, a := range *attrs {
			if !strings.EqualFold(a.Key, "candidate") {
				continue
			}
			candidate, err := ice.UnmarshalCandidate(a.Value)
			if err != nil || !candidate.NetworkType().IsUDP() || candidate.Port() < 1 || candidate.Port() > 65535 || !net.ParseIP(candidate.Address()).IsGlobalUnicast() || strings.Contains(a.Value, "%") {
				return false
			}
			found = true
		}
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
	return message{Kind: kind, SDP: m.SDP}, nil
}

func acceptBlind(m message, profile string, ice []proto.ICEServer) message {
	out := accept(m, profile)
	out.Blind, out.ICEServers = true, ice
	return out
}
