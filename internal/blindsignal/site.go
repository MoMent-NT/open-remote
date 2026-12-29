// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
package blindsignal

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/pepedd864/open-remote/internal/signal/proto"
)

// stunURL 是唯一允许的 STUN 地址。
const stunURL = "stun:stun.cloudflare.com:3478"

// turnURLs 是唯一允许的中继地址。
var turnURLs = map[string]bool{
	"turn:turn.cloudflare.com:3478?transport=udp":  true,
	"turn:turn.cloudflare.com:443?transport=udp":   true,
	"turn:turn.cloudflare.com:3478?transport=tcp":  true,
	"turn:turn.cloudflare.com:80?transport=tcp":    true,
	"turns:turn.cloudflare.com:5349?transport=tcp": true,
	"turns:turn.cloudflare.com:443?transport=tcp":  true,
}

// Site 保存单个跨网站点的连接设置。
type Site struct {
	Origin               string
	clients              []*http.Client
	roomToken, turnToken string
}

// NewSite 校验站点地址并准备连接设置。访问令牌只在站点地址与环境变量一致时启用。
func NewSite(origin string, clients ...*http.Client) (*Site, error) {
	origin, err := Normalize(origin)
	if err != nil {
		return nil, err
	}
	if _, err := Endpoint(origin, Inbox("check", "")); err != nil {
		return nil, err
	}
	var usable []*http.Client
	for _, c := range clients {
		if c != nil {
			usable = append(usable, c)
		}
	}
	if len(usable) == 0 {
		usable = []*http.Client{{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	}
	s := &Site{Origin: origin, clients: usable}
	if env, err := Normalize(os.Getenv("OPENREMOTE_BLIND_ORIGIN")); err == nil && env == origin {
		s.roomToken = os.Getenv("OPENREMOTE_BLIND_ROOM_TOKEN")
		s.turnToken = os.Getenv("OPENREMOTE_BLIND_TOKEN")
	}
	return s, nil
}

// CloseIdleConnections 关闭各客户端的空闲 HTTP 连接，便于网络切换后快速重建。
func (s *Site) CloseIdleConnections() {
	if s == nil {
		return
	}
	for _, c := range s.clients {
		if c != nil {
			c.CloseIdleConnections()
		}
	}
}

func auth(token string) http.Header {
	h := make(http.Header)
	if token != "" {
		h.Set("Authorization", "Bearer "+token)
	}
	return h
}

type settings struct {
	Version       int               `json:"version"`
	TurnAvailable bool              `json:"turnAvailable"`
	ICEServers    []proto.ICEServer `json:"iceServers"`
}

// reply 把站点响应读成结构。连接失败时继续尝试下一个客户端。
func (s *Site) reply(ctx context.Context, method, path, token string) (settings, *http.Response, error) {
	var last error = errors.New("无法连接跨网信令站点")
	for _, client := range s.clients {
		req, err := http.NewRequestWithContext(ctx, method, s.Origin+path, nil)
		if err != nil {
			return settings{}, nil, err
		}
		req.Header = auth(token)
		resp, err := client.Do(req)
		if err != nil {
			last = err
			continue
		}
		const limit = 16 << 10
		raw, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
		resp.Body.Close()
		if err != nil || resp.StatusCode >= 500 {
			last = errors.New("跨网信令站点暂时不可用")
			continue
		}
		var out settings
		if resp.StatusCode != http.StatusOK || len(raw) > limit || json.Unmarshal(raw, &out) != nil {
			return settings{}, resp, errors.New("跨网信令配置无效")
		}
		return out, resp, nil
	}
	return settings{}, nil, last
}

// ICE 返回当前站点允许的 STUN 和短期中继配置。中继不可用时只返回 STUN。
func (s *Site) ICE(parent context.Context) ([]proto.ICEServer, error) {
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	cfg, _, err := s.reply(ctx, "GET", "/v1/bootstrap", s.roomToken)
	if err != nil || cfg.Version != 1 || len(cfg.ICEServers) != 1 || len(cfg.ICEServers[0].URLs) != 1 || cfg.ICEServers[0].URLs[0] != stunURL {
		return nil, errors.New("无法读取跨网信令配置")
	}
	servers := []proto.ICEServer{{URLs: []string{stunURL}}}
	if !cfg.TurnAvailable || s.turnToken == "" {
		return servers, nil
	}
	turn, _, err := s.reply(ctx, "POST", "/v1/turn", s.turnToken)
	if err != nil {
		return servers, nil
	}
	return append(servers, Sanitize(turn.ICEServers)...), nil
}

// Sanitize 只保留 Cloudflare 的 STUN 和带凭据的中继地址。
func Sanitize(servers []proto.ICEServer) []proto.ICEServer {
	var out []proto.ICEServer
	for _, entry := range servers {
		credential := entry.Username != "" && entry.Credential != "" && len(entry.Username) <= 1024 && len(entry.Credential) <= 1024
		var urls []string
		for _, raw := range entry.URLs {
			if turnURLs[raw] && credential || raw == stunURL && !credential && len(entry.URLs) == 1 {
				urls = append(urls, raw)
			}
		}
		if len(urls) > 0 {
			out = append(out, proto.ICEServer{URLs: urls, Username: entry.Username, Credential: entry.Credential})
		}
	}
	return out
}
