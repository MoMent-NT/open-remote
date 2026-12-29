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
