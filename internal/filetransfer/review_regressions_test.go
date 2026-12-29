// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package filetransfer

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestReviewLongFolderBatching(t *testing.T) {
	_, c, _, _ := newTestPeerPair(t, false)
	src := t.TempDir()
	dst := t.TempDir()
	for i := 0; i < 401; i++ {
		n := fmt.Sprintf("%03d%s", i, strings.Repeat("b", 246))
		if i == 400 {
			n = "z-last.txt"
		}
		if err := os.WriteFile(filepath.Join(src, n), []byte("abc"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	m := NewTransferManager(c, 1, nil, nil)
	defer m.Close()
	if _, err := m.Enqueue(TaskDirectionDownload, []EnqueueItem{{Path: src, IsDir: true}}, dst, "rename"); err != nil {
		t.Fatal(err)
	}
	snap := waitTasks(t, m, 15*time.Second, func(s []TaskSnapshot) bool {
		return len(s) == 1 && isTerminalState(s[0].State)
	})[0]
	if snap.State != TaskStateCompleted {
		t.Fatalf("expected completed, got %+v", snap)
	}
	entries, err := os.ReadDir(snap.SavedPath)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 401 {
		t.Fatalf("expected 401 downloaded files, got %d (snap=%+v)", len(entries), snap)
	}
	wantBytes := int64(401 * 3)
	if snap.TotalBytes != wantBytes || snap.TransferredBytes != wantBytes {
		t.Fatalf("expected %d/%d bytes, got %d/%d", wantBytes, wantBytes, snap.TransferredBytes, snap.TotalBytes)
	}
}

func TestReviewSingleOversizedWalkAndListBatches(t *testing.T) {
	_, c, _, _ := newTestPeerPair(t, false)
	src := t.TempDir()
	sub := strings.Repeat("a", 100)
	dir := filepath.Join(src, sub)
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 399; i++ {
		n := fmt.Sprintf("%03d%s", i, strings.Repeat("b", 144))
		if err := os.WriteFile(filepath.Join(dir, n), nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	got, err := c.RemoteWalkDir(ctx, src)
	if err != nil {
		t.Fatalf("RemoteWalkDir failed: %v", err)
	}
	if len(got.Files) != 399 {
		t.Fatalf("expected 399 walked files, got %d", len(got.Files))
	}

	listed, err := c.RemoteListDir(ctx, dir)
	if err != nil {
		t.Fatalf("RemoteListDir failed: %v", err)
	}
	if len(listed.Entries) != 399 {
		t.Fatalf("expected 399 listed entries, got %d", len(listed.Entries))
	}
}

func TestReviewUTF8FilenameLength(t *testing.T) {
	_, c, _, _ := newTestPeerPair(t, false)
	src := t.TempDir()
	dst := t.TempDir()
	longFile := strings.Repeat("界", 86) + ".txt"
	longDir := strings.Repeat("中", 86)
	if err := os.WriteFile(filepath.Join(src, "short.txt"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, longFile), []byte("cjk"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(src, longDir), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, longDir, "nested.txt"), []byte("nested"), 0600); err != nil {
		t.Fatal(err)
	}

	m := NewTransferManager(c, 1, nil, nil)
	defer m.Close()
	if _, err := m.Enqueue(TaskDirectionUpload, []EnqueueItem{{Path: src, IsDir: true}}, dst, "rename"); err != nil {
		t.Fatal(err)
	}
	snap := waitTasks(t, m, 10*time.Second, func(s []TaskSnapshot) bool {
		return len(s) == 1 && isTerminalState(s[0].State)
	})[0]
	if snap.State != TaskStateCompleted || snap.TotalFiles != 3 || snap.CompletedFiles != 3 {
		t.Fatalf("expected 3 completed files, got %+v", snap)
	}
	if _, err := os.Stat(filepath.Join(snap.SavedPath, longFile)); err != nil {
		t.Fatalf("missing transferred long CJK file: %v", err)
	}
	if _, err := os.Stat(filepath.Join(snap.SavedPath, longDir, "nested.txt")); err != nil {
		t.Fatalf("missing transferred file under long CJK dir: %v", err)
	}
	if safeEntryName(strings.Repeat("界", 256), true) {
		t.Fatal("expected 256-rune name to be rejected")
	}
}

func TestReviewManyFilesJSONCommand(t *testing.T) {
	cmd := ClientCommand{Kind: "enqueue", ReqID: "2", Direction: "upload", DestDir: "D:/receiving", Conflict: "rename"}
	for i := 0; i < 6000; i++ {
		n := fmt.Sprintf("IMG_%05d.png", i)
		cmd.Items = append(cmd.Items, EnqueueItem{Path: "C:/Users/Test/Pictures/" + n, Name: n, Size: 17484, ModTime: 1798500000})
	}
	data, err := json.Marshal(cmd)
	if err != nil {
		t.Fatal(err)
	}
	if len(data) <= 512<<10 {
		t.Fatalf("expected >512KiB command, got %d", len(data))
	}
	second, err := json.Marshal(ClientCommand{Kind: "local_sys_info", ReqID: "3"})
	if err != nil {
		t.Fatal(err)
	}
	in := strings.NewReader(string(data) + "\n" + string(second) + "\n")
	out := new(strings.Builder)
	if err := RunFilesClient(t.Context(), SessionConfig{LocalRoot: t.TempDir()}, in, out); err != nil {
		t.Fatalf("RunFilesClient failed: %v", err)
	}
	if !strings.Contains(out.String(), `"reqId":"3"`) {
		t.Fatalf("expected response to subsequent local_sys_info command, got %s", out.String())
	}
}

func TestReview09_DiskWriteFailureCleansPartAndMeta(t *testing.T) {
	e := NewPeerEngine(false)
	defer e.Close()
	dir := t.TempDir()
	r, _, err := e.prepareReceiver(1, "key", dir, "a.txt", 8, 1, "rename", false, true, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.onDataFrame(1, 0, []byte("abc"))
	if err := r.file.Close(); err != nil {
		t.Fatal(err)
	}
	e.onDataFrame(1, 3, []byte("defgh"))
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("expected .part and .meta to be removed after disk write failure, got %v", entries)
	}
}

func TestReview10_PartialEnqueueReportsError(t *testing.T) {
	_, c, _, _ := newTestPeerPair(t, false)
	src := t.TempDir()
	dst := t.TempDir()
	valid := filepath.Join(src, "photo.png")
	if err := os.WriteFile(valid, []byte("abcdef"), 0600); err != nil {
		t.Fatal(err)
	}
	m := NewTransferManager(c, 1, nil, nil)
	defer m.Close()

	tasks, err := m.Enqueue(TaskDirectionUpload, []EnqueueItem{
		{Path: valid},
		{Path: filepath.Join(src, "gone.png")},
	}, dst, "rename")
	if len(tasks) != 1 {
		t.Fatalf("expected 1 accepted task, got %d", len(tasks))
	}
	if err == nil {
		t.Fatal("expected partial-failure error when one item is missing")
	}
	if !strings.Contains(err.Error(), "gone.png") || !strings.Contains(err.Error(), "1/2") {
		t.Fatalf("unexpected partial-failure error: %v", err)
	}
	snap := waitTasks(t, m, 6*time.Second, func(s []TaskSnapshot) bool {
		return len(s) == 1 && isTerminalState(s[0].State)
	})[0]
	if snap.State != TaskStateCompleted {
		t.Fatalf("expected valid task to complete, got %+v", snap)
	}
}

func TestReview17_FilesClientReconnectUpdatesLoopbackOrigin(t *testing.T) {
	var hits1, hits2 atomic.Int32
	s2Hit := make(chan struct{}, 1)
	s1 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits1.Add(1)
		http.Error(w, "stale origin", http.StatusGone)
	}))
	defer s1.Close()
	s2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits2.Add(1)
		select {
		case s2Hit <- struct{}{}:
		default:
		}
		http.Error(w, "new origin reached", http.StatusServiceUnavailable)
	}))
	defer s2.Close()

	pr, pw := io.Pipe()
	out := new(strings.Builder)
	done := make(chan error, 1)
	go func() {
		done <- RunFilesClient(t.Context(), SessionConfig{Origin: s1.URL, LocalRoot: t.TempDir()}, pr, out)
	}()

	cmd, err := json.Marshal(ClientCommand{
		Kind:   "connect",
		ReqID:  "c1",
		Server: s2.URL,
		Token:  "lan:" + strings.Repeat("a", 60),
		Source: "phone",
		Target: "host",
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(pw, string(cmd)+"\n"); err != nil {
		t.Fatal(err)
	}

	select {
	case <-s2Hit:
	case <-time.After(5 * time.Second):
		t.Fatalf("expected updated loopback server %s to be dialed, hits1=%d hits2=%d", s2.URL, hits1.Load(), hits2.Load())
	}
	if hits1.Load() != 0 {
		t.Fatalf("expected stale origin %s not to be dialed, got %d hits", s1.URL, hits1.Load())
	}
	_ = pw.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("RunFilesClient returned unexpected error: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("RunFilesClient did not exit after stdin closed")
	}

	if _, _, err := resolveConnectOrigin(SessionConfig{Origin: s1.URL}, "https://evil.example"); err == nil {
		t.Fatal("expected non-loopback override on loopback session to be rejected")
	}
	if _, _, err := resolveConnectOrigin(SessionConfig{Origin: "https://account.example"}, s2.URL); err == nil {
		t.Fatal("expected origin override on non-loopback session to be rejected")
	}
}

func TestReview23_GrowingAndShrinkingFileReportsActualBytes(t *testing.T) {
	_, c, _, _ := newTestPeerPair(t, false)
	src := t.TempDir()
	dst := t.TempDir()
	growing := filepath.Join(src, "growing.log")
	shrinking := filepath.Join(src, "shrinking.log")
	if err := os.WriteFile(growing, []byte("abcdef"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(shrinking, []byte("wxyz"), 0600); err != nil {
		t.Fatal(err)
	}
	m := NewTransferManager(c, 1, nil, nil)
	defer m.Close()

	if _, err := m.Enqueue(TaskDirectionDownload, []EnqueueItem{
		{Path: growing, Size: 3},
		{Path: shrinking, Size: 10},
	}, dst, "rename"); err != nil {
		t.Fatal(err)
	}
	snaps := waitTasks(t, m, 6*time.Second, func(s []TaskSnapshot) bool {
		return len(s) == 2 && isTerminalState(s[0].State) && isTerminalState(s[1].State)
	})
	for _, tc := range []struct {
		snap TaskSnapshot
		want int64
	}{
		{snaps[0], 6},
		{snaps[1], 4},
	} {
		if tc.snap.State != TaskStateCompleted {
			t.Fatalf("expected completed task, got %+v", tc.snap)
		}
		info, err := os.Stat(tc.snap.SavedPath)
		if err != nil {
			t.Fatal(err)
		}
		if info.Size() != tc.want {
			t.Fatalf("expected disk size %d, got %d (%+v)", tc.want, info.Size(), tc.snap)
		}
		if tc.snap.TransferredBytes != tc.want || tc.snap.TotalBytes != tc.want {
			t.Fatalf("expected reported %d/%d, got %d/%d", tc.want, tc.want, tc.snap.TransferredBytes, tc.snap.TotalBytes)
		}
	}
}
