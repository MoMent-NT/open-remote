// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package appupdate

import (
	"os"
	"path/filepath"
	"testing"
)

func TestEmbeddedAppVersion(t *testing.T) {
	for _, tc := range []struct {
		name    string
		data    []byte
		want    string
		wantErr bool
	}{
		{
			name: "valid MF version",
			data: []byte("\x00\x01junk OPENREMOTE_RELEASE_VERSION=MF0.1.3-B; trailing\xff"),
			want: "MF0.1.3-B",
		},
		{
			name: "valid MF preview version",
			data: []byte("prefixOPENREMOTE_RELEASE_VERSION=MF0.1.3-B.preview.1;suffix"),
			want: "MF0.1.3-B.preview.1",
		},
		{
			name: "duplicate identical markers",
			data: []byte("OPENREMOTE_RELEASE_VERSION=MF0.1.3-B;...OPENREMOTE_RELEASE_VERSION=MF0.1.3-B;"),
			want: "MF0.1.3-B",
		},
		{
			name:    "missing marker",
			data:    []byte("no version marker here"),
			wantErr: true,
		},
		{
			name:    "conflicting duplicate markers",
			data:    []byte("OPENREMOTE_RELEASE_VERSION=MF0.1.2-B; OPENREMOTE_RELEASE_VERSION=MF0.1.3-B;"),
			wantErr: true,
		},
		{
			name:    "ignores non-MF marker bytes",
			data:    []byte("OPENREMOTE_RELEASE_VERSION=v0.5.0;"),
			wantErr: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			dataDir := filepath.Join(root, "data")
			if err := os.MkdirAll(dataDir, 0755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(dataDir, "app.so"), tc.data, 0644); err != nil {
				t.Fatal(err)
			}
			got, err := embeddedAppVersion(root)
			if (err != nil) != tc.wantErr {
				t.Fatalf("embeddedAppVersion() err=%v, wantErr=%t", err, tc.wantErr)
			}
			if !tc.wantErr && got != tc.want {
				t.Fatalf("embeddedAppVersion() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestResolveInstalledVersionCrossChannelGuard(t *testing.T) {
	writeAppSo := func(t *testing.T, content []byte) string {
		t.Helper()
		root := t.TempDir()
		if content == nil {
			return root
		}
		dataDir := filepath.Join(root, "data")
		if err := os.MkdirAll(dataDir, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dataDir, "app.so"), content, 0644); err != nil {
			t.Fatal(err)
		}
		return root
	}
	peVersion := func() (string, error) { return "0.5.0", nil }

	mfRoot := writeAppSo(t, []byte("OPENREMOTE_RELEASE_VERSION=MF0.1.3-B;"))
	current, err := resolveInstalledVersion(mfRoot, peVersion)
	if err != nil || current != "MF0.1.3-B" {
		t.Fatalf("resolveInstalledVersion(mf) = (%q, %v), want MF0.1.3-B", current, err)
	}
	if cmp, err := compareReleaseVersions(current, "MF0.1.4-B"); err != nil || cmp >= 0 {
		t.Fatalf("expected MF upgrade allowed, got cmp=%d err=%v", cmp, err)
	}
	if _, err := compareReleaseVersions(current, "0.5.1"); err == nil {
		t.Fatal("expected upstream target to be rejected against installed MF bundle")
	}

	upstreamRoot := writeAppSo(t, []byte("plain upstream snapshot without MF marker"))
	current, err = resolveInstalledVersion(upstreamRoot, peVersion)
	if err != nil || current != "0.5.0" {
		t.Fatalf("resolveInstalledVersion(upstream) = (%q, %v), want 0.5.0", current, err)
	}
	if cmp, err := compareReleaseVersions(current, "0.5.1"); err != nil || cmp >= 0 {
		t.Fatalf("expected upstream upgrade allowed, got cmp=%d err=%v", cmp, err)
	}
	if _, err := compareReleaseVersions(current, "MF0.1.3-B"); err == nil {
		t.Fatal("expected MF target to be rejected against installed upstream bundle")
	}

	ambiguousRoot := writeAppSo(t, []byte("OPENREMOTE_RELEASE_VERSION=MF0.1.2-B; OPENREMOTE_RELEASE_VERSION=MF0.1.3-B;"))
	if _, err := resolveInstalledVersion(ambiguousRoot, peVersion); err == nil {
		t.Fatal("expected ambiguous MF markers to fail instead of falling back to PE version")
	}
}
