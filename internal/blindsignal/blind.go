// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
// Package blindsignal 提供跨网配对的信令字节流。
package blindsignal

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// MaxFrame 是单条转发消息的上限。
const MaxFrame = 96 << 10

var (
	// ErrRoomFull 表示房间内已有两台设备。
	ErrRoomFull = errors.New("跨网房间已满")
	// ErrNoPeer 表示对端在会合前离开了房间。
	ErrNoPeer = errors.New("跨网房间内没有对端")
	// ErrRefused 表示站点拒绝了请求。
	ErrRefused = errors.New("跨网信令站点拒绝了请求")
	// ErrSite 表示无法连接站点。
	ErrSite = errors.New("无法连接跨网信令站点")
)

var roomPattern = regexp.MustCompile("^[0-9a-f]{64}$")

// Inbox 为一个收件密钥生成会合地址。
func Inbox(kind, key string) string {
	digest := sha256.Sum256([]byte("openremote-blind-v1\x00" + kind + "\x00" + key))
	return hex.EncodeToString(digest[:])
}

// Room 按用途和双方密钥生成会合地址。两端密钥先排序，双方算出同一个房间。
func Room(kind, a, b string) string {
	if b < a {
		a, b = b, a
	}
	return Inbox(kind, a+"\x00"+b)
}

// Normalize 统一站点地址的写法，与客户端保存的地址一致。
func Normalize(origin string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(origin))
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil ||
		strings.ContainsAny(origin, "?#%") || strings.HasSuffix(u.Host, ":") || (u.Path != "" && u.Path != "/") {
		return "", errors.New("跨网信令地址必须是 HTTPS 站点地址")
	}
	host := strings.ToLower(u.Hostname())
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if port := u.Port(); port != "" {
		n, err := strconv.ParseUint(port, 10, 16)
		if err != nil || n == 0 {
			return "", errors.New("跨网信令端口无效")
		}
		if n != 443 {
			host += ":" + port
		}
	}
	return "https://" + host, nil
}

// Endpoint 把站点地址和房间名转换成会合地址。
func Endpoint(origin, room string) (string, error) {
	normalized, err := Normalize(origin)
	if err != nil {
		return "", err
	}
	if !roomPattern.MatchString(room) {
		return "", errors.New("跨网房间无效")
	}
	u, err := url.Parse(normalized)
	if err != nil {
		return "", err
	}
	u.Scheme = "wss"
	u.Path = "/v1/room/" + room
	return u.String(), nil
}

// Addr 标识会合流的一端。
type Addr struct {
	Room string
	Role string
}

func (a Addr) Network() string { return "blind" }

func (a Addr) String() string {
	room := a.Room
	if len(room) > 12 {
		room = room[:12]
	}
	return "blind:" + a.Role + ":" + room
}

type timeoutError struct{}

func (timeoutError) Error() string   { return "跨网信令超时" }
func (timeoutError) Timeout() bool   { return true }
func (timeoutError) Temporary() bool { return true }

type frame struct {
	data []byte
	err  error
}

// stream 把会合用的 WebSocket 呈现为字节流。
type stream struct {
	ws     *websocket.Conn
	ctx    context.Context
	cancel context.CancelFunc
	local  Addr
	frames chan frame

	readMu  sync.Mutex
	pending []byte

	writeMu sync.Mutex

	mu            sync.Mutex
	readDeadline  time.Time
	writeDeadline time.Time
	readWake      chan struct{}
}

// dial 依次尝试每个客户端。站点给出明确答复后不再换客户端。
func (s *Site) dial(ctx context.Context, endpoint, slot string) (*websocket.Conn, error) {
	headers := auth(s.roomToken)
	if slot == "0" || slot == "1" {
		headers.Set("X-OpenRemote-Slot", slot)
	}
	var last error = ErrSite
	for _, client := range s.clients {
		attempt, stop := context.WithTimeout(ctx, 10*time.Second)
		ws, response, err := websocket.Dial(attempt, endpoint, &websocket.DialOptions{HTTPClient: client, HTTPHeader: headers})
		stop()
		if err == nil {
			return ws, nil
		}
		if response != nil {
			switch response.StatusCode {
			case http.StatusTooManyRequests:
				return nil, ErrRoomFull
			case http.StatusUnauthorized, http.StatusForbidden:
				return nil, ErrRefused
			}
			if response.StatusCode < 500 {
				return nil, ErrRefused
			}
		}
		client.CloseIdleConnections()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		last = ErrSite
	}
	return nil, last
}

// Join 进入房间，对端到齐后返回字节流。
func (s *Site) Join(ctx context.Context, room string) (net.Conn, error) {
	return s.JoinSlot(ctx, room, "")
}

// JoinSlot 进入房间并声明本端槽位（"0" 或 "1"），用于断网重连时替换同一槽位的僵尸连接。
func (s *Site) JoinSlot(ctx context.Context, room, slot string) (net.Conn, error) {
	endpoint, err := Endpoint(s.Origin, room)
	if err != nil {
		return nil, err
	}
	ws, err := s.dial(ctx, endpoint, slot)
	if err != nil {
		return nil, err
	}
	ws.SetReadLimit(512)
	var notice struct {
		Type string `json:"type"`
	}
	typ, data, err := ws.Read(ctx)
	if err != nil || typ != websocket.MessageText || json.Unmarshal(data, &notice) != nil || notice.Type != "peer_ready" {
		ws.CloseNow()
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, ErrNoPeer
	}
	ws.SetReadLimit(MaxFrame)
	ctx, cancel := context.WithCancel(ctx)
	c := &stream{ws: ws, ctx: ctx, cancel: cancel, local: Addr{Room: room, Role: "self"}, frames: make(chan frame, 4), readWake: make(chan struct{})}
	go c.readLoop()
	return c, nil
}

func (c *stream) readLoop() {
	for {
		typ, data, err := c.ws.Read(c.ctx)
		f := frame{data: data}
		switch {
		case err != nil:
			f = frame{err: err}
		case typ == websocket.MessageText:
			f = frame{err: noticeError(data)}
		case typ != websocket.MessageBinary:
			f = frame{err: errors.New("跨网信令消息类型无效")}
		}
		select {
		case c.frames <- f:
		case <-c.ctx.Done():
			return
		}
		if f.err != nil {
			c.cancel()
			return
		}
	}
}

// noticeError 把站点的文本通知转换成流错误。
func noticeError(data []byte) error {
	var notice struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(data, &notice) == nil && notice.Type == "peer_left" {
		return io.EOF
	}
	return errors.New("跨网信令消息类型无效")
}

func (c *stream) LocalAddr() net.Addr  { return c.local }
func (c *stream) RemoteAddr() net.Addr { return Addr{Room: c.local.Room, Role: "peer"} }

func (c *stream) wakeReadLocked() {
	if c.readWake != nil {
		close(c.readWake)
	}
	c.readWake = make(chan struct{})
}

func (c *stream) SetDeadline(t time.Time) error {
	c.mu.Lock()
	c.readDeadline, c.writeDeadline = t, t
	c.wakeReadLocked()
	c.mu.Unlock()
	return nil
}

func (c *stream) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	c.readDeadline = t
	c.wakeReadLocked()
	c.mu.Unlock()
	return nil
}

func (c *stream) SetWriteDeadline(t time.Time) error {
	c.mu.Lock()
	c.writeDeadline = t
	c.mu.Unlock()
	return nil
}

func (c *stream) Read(p []byte) (int, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	for len(c.pending) == 0 {
		// 先取已经到达的帧，再等待新的帧或超时。
		select {
		case f := <-c.frames:
			if f.err != nil {
				return 0, c.failure(f.err, true)
			}
			c.pending = f.data
			continue
		default:
		}
		c.mu.Lock()
		at := c.readDeadline
		if c.readWake == nil {
			c.readWake = make(chan struct{})
		}
		wake := c.readWake
		c.mu.Unlock()
		var expired <-chan time.Time
		var timer *time.Timer
		if !at.IsZero() {
			left := time.Until(at)
			if left <= 0 {
				return 0, timeoutError{}
			}
			timer = time.NewTimer(left)
			expired = timer.C
		}
		select {
		case f := <-c.frames:
			if timer != nil {
				timer.Stop()
			}
			if f.err != nil {
				return 0, c.failure(f.err, true)
			}
			c.pending = f.data
		case <-wake:
			if timer != nil {
				timer.Stop()
			}
			continue
		case <-expired:
			return 0, timeoutError{}
		case <-c.ctx.Done():
			if timer != nil {
				timer.Stop()
			}
			return 0, net.ErrClosed
		}
	}
	n := copy(p, c.pending)
	c.pending = c.pending[n:]
	return n, nil
}

func (c *stream) Write(p []byte) (int, error) {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.ctx.Err() != nil {
		return 0, net.ErrClosed
	}
	if len(p) == 0 {
		return 0, nil
	}
	if len(p) > MaxFrame {
		return 0, errors.New("跨网信令消息过大")
	}
	c.mu.Lock()
	at := c.writeDeadline
	c.mu.Unlock()
	ctx := c.ctx
	if !at.IsZero() {
		if time.Until(at) <= 0 {
			return 0, timeoutError{}
		}
		var cancel context.CancelFunc
		ctx, cancel = context.WithDeadline(c.ctx, at)
		defer cancel()
	}
	if err := c.ws.Write(ctx, websocket.MessageBinary, p); err != nil {
		return 0, c.failure(err, false)
	}
	return len(p), nil
}

func (c *stream) failure(err error, read bool) error {
	if errors.Is(err, context.DeadlineExceeded) {
		return timeoutError{}
	}
	if read && (errors.Is(err, io.EOF) || websocket.CloseStatus(err) >= 0) {
		return io.EOF
	}
	if c.ctx.Err() != nil {
		return net.ErrClosed
	}
	return errors.New("跨网信令连接中断")
}

// Ping 发送 WebSocket Ping 帧并等待 Pong，用于及时发现半开连接。
func (c *stream) Ping(ctx context.Context) error {
	if c.ctx.Err() != nil {
		return net.ErrClosed
	}
	pingCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(c.ctx, cancel)
	defer stop()
	if err := c.ws.Ping(pingCtx); err != nil {
		if c.ctx.Err() != nil {
			return net.ErrClosed
		}
		return err
	}
	return nil
}

func (c *stream) Close() error {
	c.cancel()
	return c.ws.CloseNow()
}
