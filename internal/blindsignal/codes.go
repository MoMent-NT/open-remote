// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
package blindsignal

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"time"
)

var codePattern = regexp.MustCompile("^[0-9]{8,9}$")
var ErrInvalidCode = errors.New("invalid or expired invite code")

type Invitation struct {
	Ticket    string `json:"ticket"`
	Pin       string `json:"pin"`
	Temporary bool   `json:"temporary"`
}

// 短码请求不跟随重定向。
func (s *Site) codeRequest(parent context.Context, operation string, data, result any) error {
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()
	raw, err := json.Marshal(data)
	if err != nil {
		return err
	}
	for _, base := range s.clients {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.Origin+"/v1/codes/"+operation, bytes.NewReader(raw))
		if err != nil {
			return err
		}
		req.Header = auth(s.roomToken)
		req.Header.Set("Content-Type", "application/json")
		client := *base
		client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		defer resp.Body.Close()
		if resp.StatusCode == 404 || resp.StatusCode == 410 || resp.StatusCode == 400 {
			return ErrInvalidCode
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return ErrSite
		}
		if result == nil {
			return nil
		}
		reply, err := io.ReadAll(io.LimitReader(resp.Body, 1025))
		if err != nil || len(reply) > 1024 || json.Unmarshal(reply, result) != nil {
			return ErrSite
		}
		return nil
	}
	return ErrSite
}
func (s *Site) CreateCode(ctx context.Context, invite Invitation) (string, error) {
	var out struct {
		Code string `json:"code"`
	}
	if err := s.codeRequest(ctx, "create", invite, &out); err != nil {
		return "", err
	}
	if !codePattern.MatchString(out.Code) || (len(out.Code) == 9) != invite.Temporary {
		return "", ErrSite
	}
	return out.Code, nil
}
func (s *Site) RedeemCode(ctx context.Context, code string) (Invitation, error) {
	var out Invitation
	if !codePattern.MatchString(code) {
		return out, ErrInvalidCode
	}
	if err := s.codeRequest(ctx, "redeem", map[string]string{"code": code}, &out); err != nil {
		return Invitation{}, err
	}
	if !roomPattern.MatchString(out.Ticket) || !roomPattern.MatchString(out.Pin) || (len(code) == 9) != out.Temporary {
		return Invitation{}, ErrInvalidCode
	}
	return out, nil
}
func (s *Site) CancelCode(ctx context.Context, code, ticket string) error {
	return s.codeRequest(ctx, "cancel", map[string]string{"code": code, "ticket": ticket}, nil)
}
