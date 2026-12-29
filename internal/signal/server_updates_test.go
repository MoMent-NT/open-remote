// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pepedd864/open-remote/internal/appupdate"
)

func signTestFeed(t *testing.T, private ed25519.PrivateKey, payload map[string]any) []byte {
	t.Helper()
	rawPayload, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	envelope, err := json.Marshal(map[string]any{
		"payload":   string(rawPayload),
		"signature": ed25519.Sign(private, rawPayload),
	})
	if err != nil {
		t.Fatal(err)
	}
	return envelope
}

func TestAdminServerUpdateAvailableAndFiltering(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)

	var serial atomic.Int64
	serial.Store(10)
	feedServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		data := signTestFeed(t, private, map[string]any{
			"serial": serial.Load(),
			"pages":  []string{"https://cnb.cool/openremote-app/open-remote-release/-/releases/tag/{tag}"},
			"yanked": []string{"v0.4.2"},
			"releases": []map[string]any{
				{
					"tag_name":   "v0.5.0",
					"prerelease": true,
					"body":       "Preview build",
					"assets":     []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
				{
					"tag_name": "v0.4.3",
					"body":     "Client only release",
					"assets":   []map[string]string{{"name": "open-remote-windows-x64.zip"}},
				},
				{
					"tag_name": "v0.4.2",
					"body":     "Withdrawn release",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
				{
					"tag_name": "v0.4.1",
					"body":     "**自建服务器**\n- 新增后台更新提示",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
			},
		})
		w.Write(data)
	}))
	defer feedServer.Close()

	store := accountsForTest(t)
	handler := NewServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
		Compatibility: Compatibility{
			ServerVersion: "0.4.0",
		},
		ServerUpdate: ServerUpdateConfig{
			Enabled:    true,
			FeedURLs:   []string{feedServer.URL},
			FeedKey:    key,
			HTTPClient: feedServer.Client(),
			Grace:      50 * time.Millisecond,
		},
	})
	server := httptest.NewServer(handler)
	defer server.Close()

	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)
	member := seedAccountSession(t, store, server.URL, Credentials{User: "user@example.com", Password: "user pass 1"})

	// Non-admin and unauthenticated callers are denied.
	accountRequest(t, server.URL, "POST", "/admin/api/update-check", "", nil, 401, nil)
	accountRequest(t, server.URL, "POST", "/admin/api/update-check", member.Token, nil, 403, nil)

	var checked ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &checked)
	if !checked.Enabled || checked.Status != "available" || !checked.UpdateAvailable {
		t.Fatalf("expected available update, got %+v", checked)
	}
	if checked.CurrentVersion != "0.4.0" || checked.LatestVersion != "0.4.1" || checked.LatestTag != "v0.4.1" {
		t.Fatalf("unexpected versions: %+v", checked)
	}
	wantURL := "https://cnb.cool/openremote-app/open-remote-release/-/releases/tag/v0.4.1"
	if checked.ReleaseURL != wantURL {
		t.Fatalf("expected releaseUrl %q, got %q", wantURL, checked.ReleaseURL)
	}
	if checked.Notes != "**自建服务器**\n- 新增后台更新提示" {
		t.Fatalf("unexpected notes: %q", checked.Notes)
	}

	// Overview and config both expose the cached update status.
	var overview struct {
		ServerUpdate ServerUpdateStatus `json:"serverUpdate"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, &overview)
	if !overview.ServerUpdate.UpdateAvailable || overview.ServerUpdate.LatestVersion != "0.4.1" {
		t.Fatalf("overview missing update status: %+v", overview.ServerUpdate)
	}
	var cfg struct {
		ServerUpdate ServerUpdateStatus `json:"serverUpdate"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/config", admin.Token, 200, &cfg)
	if !cfg.ServerUpdate.UpdateAvailable || cfg.ServerUpdate.LatestVersion != "0.4.1" {
		t.Fatalf("config missing update status: %+v", cfg.ServerUpdate)
	}

	// Older serial cannot replace newer verified state.
	serial.Store(5)
	var afterRollback ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &afterRollback)
	if !afterRollback.UpdateAvailable || afterRollback.LatestVersion != "0.4.1" {
		t.Fatalf("older serial must keep prior available notice, got %+v", afterRollback)
	}
}

func TestAdminServerUpdateCurrentUnknownUnavailableAndDisabled(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)

	var hits atomic.Int32
	feedServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.URL.Path == "/fail" {
			http.Error(w, "down", 503)
			return
		}
		w.Write(signTestFeed(t, private, map[string]any{
			"serial": 2,
			"releases": []map[string]any{
				{
					"tag_name": "v0.4.1",
					"body":     "Release notes",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-arm64.tar.gz"}},
				},
			},
		}))
	}))
	defer feedServer.Close()

	runCase := func(version string, enabled bool, path string) ServerUpdateStatus {
		t.Helper()
		store := accountsForTest(t)
		handler := NewServer(ServerConfig{
			Accounts:    store,
			AdminEmails: []string{"admin@example.com"},
			Compatibility: Compatibility{
				ServerVersion: version,
			},
			ServerUpdate: ServerUpdateConfig{
				Enabled:    enabled,
				FeedURLs:   []string{feedServer.URL + path},
				FeedKey:    key,
				HTTPClient: feedServer.Client(),
				Grace:      50 * time.Millisecond,
			},
		})
		server := httptest.NewServer(handler)
		defer server.Close()
		admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
		_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)
		var st ServerUpdateStatus
		adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &st)
		return st
	}

	// Disabled makes zero outbound requests.
	disabled := runCase("0.4.0", false, "/ok")
	if disabled.Enabled || disabled.Status != "disabled" || disabled.UpdateAvailable {
		t.Fatalf("unexpected disabled status: %+v", disabled)
	}
	if hits.Load() != 0 {
		t.Fatalf("disabled checker made %d outbound requests", hits.Load())
	}

	// Up-to-date.
	current := runCase("0.4.1", true, "/ok")
	if !current.Enabled || current.Status != "current" || current.UpdateAvailable || current.LatestVersion != "0.4.1" {
		t.Fatalf("unexpected current status: %+v", current)
	}

	// Unknown / non-semver build version does not falsely claim updateAvailable.
	unknown := runCase("dev", true, "/ok")
	if unknown.Status != "unknown_version" || unknown.UpdateAvailable || unknown.LatestVersion != "0.4.1" {
		t.Fatalf("unexpected unknown_version status: %+v", unknown)
	}

	// Unreachable feed.
	unavailable := runCase("0.4.0", true, "/fail")
	if unavailable.Status != "unavailable" || unavailable.UpdateAvailable {
		t.Fatalf("unexpected unavailable status: %+v", unavailable)
	}
}

func TestEvaluateServerFeedChannelIsolation(t *testing.T) {
	now := time.Now()
	plainFeed := `[
		{"tag_name":"v0.0.1","prerelease":false,"draft":false,"assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]}
	]`
	parsed, err := appupdate.ParsePlainFeed([]byte(plainFeed))
	if err != nil {
		t.Fatal(err)
	}
	mfStatus := evaluateServerFeed(parsed, "MF0.1.3-B", now)
	if mfStatus.UpdateAvailable || mfStatus.Status != "current" || mfStatus.LatestTag != "" {
		t.Fatalf("MF build must ignore v-channel release, got %+v", mfStatus)
	}

	mixedFeed, err := appupdate.ParsePlainFeed([]byte(`{
		"yanked": ["v0.1.3-B", "v0.1.4-B"],
		"releases": [
			{"tag_name":"v9.9.9","prerelease":false,"draft":false,"assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]},
			{"tag_name":"MF0.1.5-B.preview.1","prerelease":false,"draft":false,"assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]},
			{"tag_name":"MF0.1.4-B","prerelease":false,"draft":false,"assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]}
		]
	}`))
	if err != nil {
		t.Fatal(err)
	}
	mfUp := evaluateServerFeed(mixedFeed, "MF0.1.3-B", now)
	if !mfUp.UpdateAvailable || mfUp.Status != "available" || mfUp.LatestTag != "MF0.1.4-B" || mfUp.LatestVersion != "MF0.1.4-B" {
		t.Fatalf("expected MF0.1.4-B update ignoring v9.9.9/preview/v-yanked, got %+v", mfUp)
	}
	vUp := evaluateServerFeed(mixedFeed, "0.4.0", now)
	if !vUp.UpdateAvailable || vUp.LatestTag != "v9.9.9" || vUp.LatestVersion != "9.9.9" {
		t.Fatalf("expected v9.9.9 update for upstream build, got %+v", vUp)
	}
}

func TestAdminServerUpdatePlainFeedFallbackAndNoDowngrade(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)

	var serveSigned atomic.Bool
	signedServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !serveSigned.Load() {
			http.Error(w, "missing", http.StatusNotFound)
			return
		}
		w.Write(signTestFeed(t, private, map[string]any{
			"serial": 10,
			"releases": []map[string]any{
				{
					"tag_name": "MF0.1.4-B",
					"body":     "Signed release",
					"assets":   []map[string]string{{"name": "open-remote-server-linux-amd64.tar.gz"}},
				},
			},
		}))
	}))
	defer signedServer.Close()

	var plainHits atomic.Int32
	plainServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		plainHits.Add(1)
		w.Write([]byte(`[
			{"tag_name":"MF0.1.4-B","prerelease":false,"draft":false,"body":"Plain array","assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]},
			{"tag_name":"MF0.1.5-B","prerelease":false,"draft":false,"body":"Should not downgrade","assets":[{"name":"open-remote-server-linux-amd64.tar.gz"}]}
		]`))
	}))
	defer plainServer.Close()

	store := accountsForTest(t)
	handler := NewServer(ServerConfig{
		Accounts:    store,
		AdminEmails: []string{"admin@example.com"},
		Compatibility: Compatibility{
			ServerVersion: "MF0.1.3-B",
		},
		ServerUpdate: ServerUpdateConfig{
			Enabled:       true,
			FeedURLs:      []string{signedServer.URL},
			PlainFeedURLs: []string{plainServer.URL},
			FeedKey:       key,
			HTTPClient:    signedServer.Client(),
			Grace:         50 * time.Millisecond,
		},
	})
	server := httptest.NewServer(handler)
	defer server.Close()
	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	// Falls back to plain feed before any signed feed is seen.
	var first ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &first)
	if !first.UpdateAvailable || first.LatestTag != "MF0.1.5-B" {
		t.Fatalf("expected plain fallback to find MF0.1.5-B, got %+v", first)
	}

	// Once signed feed succeeds, it takes over.
	serveSigned.Store(true)
	var second ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &second)
	if !second.UpdateAvailable || second.LatestTag != "MF0.1.4-B" || second.Notes != "Signed release" {
		t.Fatalf("expected signed feed MF0.1.4-B, got %+v", second)
	}

	// Subsequent signed outage must NOT downgrade to unsigned plain feed.
	before := plainHits.Load()
	serveSigned.Store(false)
	var third ServerUpdateStatus
	adminRequest(t, server.URL, "POST", "/admin/api/update-check", admin.Token, 200, &third)
	if plainHits.Load() != before {
		t.Fatal("must not fall back to unsigned plain feed after seeing signed feed")
	}
	if third.LatestTag != "MF0.1.4-B" {
		t.Fatalf("expected prior signed status retained, got %+v", third)
	}
}
