// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"context"
	"time"

	"github.com/pepedd864/open-remote/internal/blindsignal"
	"github.com/pepedd864/open-remote/internal/signal/proto"
)

// SharePermissions 控制一次性临时共享允许使用的附加权限。
type SharePermissions struct {
	Clipboard  bool `json:"clipboard"`
	Audio      bool `json:"audio"`
	Files      bool `json:"files"`
	Microphone bool `json:"microphone"`
	Gamepad    bool `json:"gamepad"`
}

func defaultSharePermissions() SharePermissions {
	return SharePermissions{Clipboard: true, Audio: true}
}

// 临时授权只属于一次核对通过的桌面会话。
type oneTimeShare struct {
	peer     identity
	ctx      context.Context
	cancel   context.CancelFunc
	site     *blindsignal.Site
	ticket   string
	incoming bool
	claimed  bool
	perms    SharePermissions
}

func (s *oneTimeShare) allows(m message) bool {
	return shareGrant(m, s.perms)
}

// startShareLocked 接管节点锁并在发布临时授权前释放。
func (n *node) startShareLocked(w *wire, p identity, ticket string, incoming bool, perms SharePermissions) error {
	b := &n.blind
	siteOK := (b.site != nil && w.site == b.site) || (b.assistSite != nil && w.site == b.assistSite)
	if b.share != nil || !siteOK || incoming && (!b.host || n.desktop != nil || n.switching || n.usage != "") {
		n.mu.Unlock()
		return errDenied
	}
	parent := n.ctx
	if b.assistSite != nil && w.site == b.assistSite && b.assistCtx != nil {
		parent = b.assistCtx
	}
	ctx, cancel := context.WithCancel(parent)
	s := &oneTimeShare{peer: p, ctx: ctx, cancel: cancel, site: w.site, ticket: ticket, incoming: incoming, perms: perms}
	b.share = s
	n.mu.Unlock()
	n.emit(event{"kind": "blind-shared", "incoming": incoming, "device": p.Device, "token": p.token, "origin": w.site.Origin, "permissions": perms})
	if incoming && perms.Files {
		go func() {
			for ctx.Err() == nil {
				_ = n.blindStream(ctx, s.site, blindsignal.Inbox("share-files", ticket), true, p.Pin, 10*time.Minute, func(c *wire) error {
					var h hello
					if c.read(&h) != nil || h.Kind != "session" || h.Target != n.self.ID || h.Device.ID != p.ID || h.Device.Pin != p.Pin || h.Mode != proto.ModeFiles || h.Ticket != ticket {
						return errDenied
					}
					c.share = s
					if !n.trackSession(c, p) {
						return errDenied
					}
					return n.incomingOn(c, p, h, true)
				})
				if ctx.Err() != nil {
					return
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(300 * time.Millisecond):
				}
			}
		}()
	}
	go func() {
		if incoming {
			defer n.endShare(s)
			_ = n.blindStream(ctx, s.site, blindsignal.Inbox("share", ticket), true, p.Pin, 40*time.Second, func(c *wire) error {
				var h hello
				if c.read(&h) != nil || h.Kind != "session" || h.Target != n.self.ID || h.Device.ID != p.ID || h.Device.Pin != p.Pin || h.Mode != proto.ModeControl || h.Ticket != ticket {
					return errDenied
				}
				c.share = s
				if !n.trackSession(c, p) {
					return errDenied
				}
				return n.incomingOn(c, p, h, true)
			})
			return
		}
		select {
		case <-ctx.Done():
		case <-time.After(30 * time.Second):
		}
		n.mu.Lock()
		claimed := s.claimed
		if !claimed && b.share == s {
			b.share = nil
		}
		n.mu.Unlock()
		if !claimed {
			n.endShare(s)
		}
	}()
	return nil
}

func (n *node) endShare(s *oneTimeShare) {
	s.cancel()
	n.mu.Lock()
	if n.blind.share == s {
		n.blind.share = nil
	}
	n.cleanupAssistLocked()
	n.mu.Unlock()
	n.emit(event{"kind": "blind-share-ended", "incoming": s.incoming, "id": s.peer.ID, "token": s.peer.token})
}

func (n *node) trackSession(c *wire, p identity) bool {
	if c.share == nil {
		return n.track(c, p.ID)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	s := c.share
	if n.blind.share != s || s.ctx.Err() != nil || s.peer != p || c.pin != p.Pin || c.site != s.site {
		return false
	}
	n.active[c.Conn] = p.ID
	return true
}

func (n *node) outgoingShare(ctx context.Context, w *worker, s *oneTimeShare, isFiles bool) error {
	join, ok := w.next(ctx, "join", 8*time.Second)
	if isFiles {
		if !ok || !s.perms.Files || join.Source != n.self.ID || join.Target != s.peer.ID || join.Mode != proto.ModeFiles || join.RelayOnly || join.AssistTarget != "" || join.Code != "" {
			return errDenied
		}
		return n.blindStream(s.ctx, s.site, blindsignal.Inbox("share-files", s.ticket), false, s.peer.Pin, blindJoin, func(c *wire) error {
			c.share = s
			return n.sessionOn(ctx, w, s.peer, join, c, s.ticket)
		})
	}
	if !ok || join.Source != n.self.ID || join.Target != s.peer.ID || join.Mode != proto.ModeControl || join.RelayOnly || join.AssistTarget != "" || join.Code != "" {
		return errDenied
	}
	stop := context.AfterFunc(ctx, s.cancel)
	defer stop()
	return n.blindStream(s.ctx, s.site, blindsignal.Inbox("share", s.ticket), false, s.peer.Pin, blindJoin, func(c *wire) error {
		c.share = s
		return n.sessionOn(ctx, w, s.peer, join, c, s.ticket)
	})
}

func shareGrant(m message, p SharePermissions) bool {
	switch m.Mode {
	case proto.ModeControl:
		return !m.Files &&
			(!m.Audio || p.Audio) &&
			(!m.Clipboard || p.Clipboard) &&
			(!m.Microphone || p.Microphone) &&
			(!m.Gamepad || p.Gamepad)
	case proto.ModeFiles:
		return p.Files && m.Files && !m.Audio && !m.Clipboard && !m.Microphone && !m.Gamepad
	default:
		return false
	}
}
