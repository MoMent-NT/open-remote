// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Keep both in step with apps/openremote/lib/update_feed.dart.
const feedKey = "FtTtuAe3iF7a6MuVQ0gmmSSure4MQEf5+ib/I1haIEQ="

var feedURLs = []string{
	"https://cdn.jsdelivr.net/gh/MoMent-NT/open-remote@master/.github/update-feed.signed.json",
	"https://fastly.jsdelivr.net/gh/MoMent-NT/open-remote@master/.github/update-feed.signed.json",
	"https://raw.githubusercontent.com/MoMent-NT/open-remote/master/.github/update-feed.signed.json",
}

var plainFeedURLs = []string{
	"https://raw.githubusercontent.com/MoMent-NT/open-remote/master/.github/update-feed.json",
	"https://openremote.m2nt.xyz/update-feed.json",
	"https://cdn.jsdelivr.net/gh/MoMent-NT/open-remote@master/.github/update-feed.json",
	"https://fastly.jsdelivr.net/gh/MoMent-NT/open-remote@master/.github/update-feed.json",
}

// SignedFeed is a verified copy of OpenRemote's signed release feed.
type SignedFeed struct {
	Serial   int           `json:"serial"`
	Pages    []string      `json:"pages"`
	Yanked   []string      `json:"yanked"`
	Releases []FeedRelease `json:"releases"`
}

// FeedRelease is one release entry inside a SignedFeed.
type FeedRelease struct {
	TagName    string      `json:"tag_name"`
	Prerelease bool        `json:"prerelease"`
	Draft      bool        `json:"draft"`
	Yanked     bool        `json:"yanked"`
	Body       string      `json:"body"`
	Assets     []FeedAsset `json:"assets"`
}

// FeedAsset is a release download artifact listed in a SignedFeed.
type FeedAsset struct {
	Name   string `json:"name"`
	SHA256 string `json:"sha256"`
}

// ParseSignedFeed verifies the Ed25519 envelope over body using key (or the
// built-in release key when key is empty) and decodes the signed payload.
func ParseSignedFeed(body []byte, key string) (*SignedFeed, error) {
	if key == "" {
		key = feedKey
	}
	public, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(public) != ed25519.PublicKeySize {
		return nil, errors.New("invalid update feed public key")
	}
	var envelope struct {
		Payload   string `json:"payload"`
		Signature []byte `json:"signature"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return nil, err
	}
	if len(envelope.Signature) != ed25519.SignatureSize ||
		!ed25519.Verify(public, []byte(envelope.Payload), envelope.Signature) {
		return nil, errors.New("update feed signature verification failed")
	}
	var feed SignedFeed
	if err := json.Unmarshal([]byte(envelope.Payload), &feed); err != nil {
		return nil, err
	}
	pages := make([]string, 0, len(feed.Pages))
	for _, page := range feed.Pages {
		if strings.HasPrefix(page, "https://") && strings.Contains(page, "{tag}") {
			pages = append(pages, page)
		}
	}
	feed.Pages = pages
	return &feed, nil
}

// FetchSignedFeed queries every feed copy concurrently and returns the valid
// signed copy with the highest serial. Slow mirrors get grace time after the
// first valid response arrives.
func FetchSignedFeed(ctx context.Context, client *http.Client, urls []string, key string, grace time.Duration) (*SignedFeed, error) {
	if len(urls) == 0 {
		urls = feedURLs
	}
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	if grace <= 0 {
		grace = 2 * time.Second
	}
	fetchCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var (
		mu       sync.Mutex
		newest   *SignedFeed
		gotOne   bool
		timer    *time.Timer
		doneOnce sync.Once
	)
	done := make(chan struct{})
	finish := func() { doneOnce.Do(func() { close(done) }) }

	var wg sync.WaitGroup
	for _, rawURL := range urls {
		wg.Add(1)
		go func(target string) {
			defer wg.Done()
			req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, target, nil)
			if err != nil {
				return
			}
			req.Header.Set("Accept", "application/json")
			resp, err := client.Do(req)
			if err != nil {
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				return
			}
			body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
			if err != nil {
				return
			}
			feed, err := ParseSignedFeed(body, key)
			if err != nil {
				return
			}
			mu.Lock()
			if newest == nil || feed.Serial > newest.Serial {
				newest = feed
			}
			if !gotOne {
				gotOne = true
				timer = time.AfterFunc(grace, finish)
			}
			mu.Unlock()
		}(rawURL)
	}
	go func() {
		wg.Wait()
		finish()
	}()

	select {
	case <-done:
	case <-fetchCtx.Done():
	}
	mu.Lock()
	if timer != nil {
		timer.Stop()
	}
	result := newest
	mu.Unlock()
	if result == nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, errors.New("no valid signed update feed was reachable")
	}
	return result, nil
}

// ParsePlainFeed decodes an unsigned update-feed.json (either a bare release
// array or a policy object containing "releases").
func ParsePlainFeed(body []byte) (*SignedFeed, error) {
	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		return nil, errors.New("empty update feed")
	}
	if trimmed[0] == '[' {
		var releases []FeedRelease
		if err := json.Unmarshal(trimmed, &releases); err != nil {
			return nil, err
		}
		return &SignedFeed{Releases: releases}, nil
	}
	if trimmed[0] != '{' {
		return nil, errors.New("invalid update feed format")
	}
	var raw struct {
		Serial   int            `json:"serial"`
		Pages    []string       `json:"pages"`
		Yanked   []string       `json:"yanked"`
		Releases *[]FeedRelease `json:"releases"`
	}
	if err := json.Unmarshal(trimmed, &raw); err != nil {
		return nil, err
	}
	if raw.Releases == nil {
		return nil, errors.New("invalid update feed object: missing releases")
	}
	pages := make([]string, 0, len(raw.Pages))
	for _, page := range raw.Pages {
		if strings.HasPrefix(page, "https://") && strings.Contains(page, "{tag}") {
			pages = append(pages, page)
		}
	}
	return &SignedFeed{
		Serial:   raw.Serial,
		Pages:    pages,
		Yanked:   raw.Yanked,
		Releases: *raw.Releases,
	}, nil
}

func newestPlainFeedTag(feed *SignedFeed) (string, parsedReleaseVersion, bool) {
	var bestRaw string
	var best parsedReleaseVersion
	found := false
	for _, rel := range feed.Releases {
		if rel.Draft || rel.Prerelease || rel.Yanked {
			continue
		}
		raw := strings.TrimPrefix(rel.TagName, "v")
		if strings.HasPrefix(rel.TagName, "v") && strings.HasPrefix(raw, "MF") {
			continue
		}
		ver, err := parseReleaseVersion(raw)
		if err != nil {
			continue
		}
		take := !found
		if !take {
			if ver.mf != best.mf {
				take = ver.mf && !best.mf
			} else if cmp, err := compareReleaseVersions(raw, bestRaw); err == nil && cmp > 0 {
				take = true
			}
		}
		if take {
			bestRaw = raw
			best = ver
			found = true
		}
	}
	return bestRaw, best, found
}

// FetchPlainFeed queries unsigned feed mirrors concurrently and returns the
// freshest valid copy within the grace window.
func FetchPlainFeed(ctx context.Context, client *http.Client, urls []string, grace time.Duration) (*SignedFeed, error) {
	if len(urls) == 0 {
		urls = plainFeedURLs
	}
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	if grace <= 0 {
		grace = 2 * time.Second
	}
	fetchCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var (
		mu       sync.Mutex
		best     *SignedFeed
		bestRaw  string
		bestVer  parsedReleaseVersion
		hasVer   bool
		gotOne   bool
		timer    *time.Timer
		doneOnce sync.Once
	)
	done := make(chan struct{})
	finish := func() { doneOnce.Do(func() { close(done) }) }

	var wg sync.WaitGroup
	for _, rawURL := range urls {
		wg.Add(1)
		go func(target string) {
			defer wg.Done()
			req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, target, nil)
			if err != nil {
				return
			}
			req.Header.Set("Accept", "application/json")
			req.Header.Set("User-Agent", "OpenRemote-Server")
			resp, err := client.Do(req)
			if err != nil {
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				return
			}
			body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
			if err != nil {
				return
			}
			feed, err := ParsePlainFeed(body)
			if err != nil {
				return
			}
			verRaw, ver, ok := newestPlainFeedTag(feed)
			mu.Lock()
			take := false
			switch {
			case best == nil:
				take = true
			case feed.Serial > best.Serial:
				take = true
			case feed.Serial == best.Serial && ok:
				if !hasVer {
					take = true
				} else if ver.mf != bestVer.mf {
					take = ver.mf && !bestVer.mf
				} else if cmp, err := compareReleaseVersions(verRaw, bestRaw); err == nil && cmp > 0 {
					take = true
				}
			}
			if take {
				best = feed
				bestRaw = verRaw
				bestVer = ver
				hasVer = ok
			}
			if !gotOne {
				gotOne = true
				timer = time.AfterFunc(grace, finish)
			}
			mu.Unlock()
		}(rawURL)
	}
	go func() {
		wg.Wait()
		finish()
	}()

	select {
	case <-done:
	case <-fetchCtx.Done():
	}
	mu.Lock()
	if timer != nil {
		timer.Stop()
	}
	result := best
	mu.Unlock()
	if result == nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, errors.New("no valid unsigned update feed was reachable")
	}
	return result, nil
}

// feedLists reports whether a feed signed with key names this Windows package.
func feedLists(body []byte, key, version, digest string) bool {
	feed, err := ParseSignedFeed(body, key)
	if err != nil {
		return false
	}
	for _, release := range feed.Releases {
		if release.TagName != releaseTag(version) || release.Yanked {
			continue
		}
		for _, asset := range release.Assets {
			if asset.Name == "open-remote-windows-x64.zip" && digest != "" && asset.SHA256 == digest {
				return true
			}
		}
	}
	return false
}

// signedChecksum asks every copy of the signed feed at once. One is enough.
func signedChecksum(ctx context.Context, client *http.Client, urls []string, key, version, digest string) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	found := make(chan bool, len(urls))
	for _, url := range urls {
		go func() {
			req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
			if err != nil {
				found <- false
				return
			}
			response, err := client.Do(req)
			if err != nil {
				found <- false
				return
			}
			defer response.Body.Close()
			body, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
			found <- err == nil && response.StatusCode == http.StatusOK && feedLists(body, key, version, digest)
		}()
	}
	for range urls {
		if <-found {
			return nil
		}
	}
	return errors.New("no signed feed lists this Windows release")
}
