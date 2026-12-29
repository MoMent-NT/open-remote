// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"context"
	"net"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/pepedd864/open-remote/internal/hostio"
)

func TestRunWithCodecOptionsDoesNotTouchGlobalSoftwareCodecs(t *testing.T) {
	prev := SoftwareCodecs
	sentinel := []string{"global-sentinel"}
	SoftwareCodecs = slices.Clone(sentinel)
	t.Cleanup(func() { SoftwareCodecs = prev })

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	origin := "http://" + ln.Addr().String()
	_ = ln.Close()

	var wg sync.WaitGroup
	for _, soft := range [][]string{{"h265"}, {"av1", "h264"}} {
		wg.Add(1)
		go func(sc []string) {
			defer wg.Done()
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			var out strings.Builder
			_ = RunWithCodecOptions(
				ctx,
				origin,
				true,
				[]string{hostio.CodecH265, hostio.CodecH264},
				sc,
				strings.NewReader(""),
				&out,
			)
		}(soft)
	}
	wg.Wait()

	if !slices.Equal(SoftwareCodecs, sentinel) {
		t.Fatalf("global SoftwareCodecs mutated: got %v, want %v", SoftwareCodecs, sentinel)
	}
}

func TestViewerSessionClonesSoftCodecsIndependently(t *testing.T) {
	aSoft := []string{hostio.CodecH265}
	bSoft := []string{hostio.CodecAV1}
	sa := &viewerSession{softCodecs: slices.Clone(aSoft)}
	sb := &viewerSession{softCodecs: slices.Clone(bSoft)}
	aSoft[0] = hostio.CodecH264

	if !slices.Equal(sa.softCodecs, []string{hostio.CodecH265}) {
		t.Fatalf("session A softCodecs mutated: %v", sa.softCodecs)
	}
	if !slices.Equal(sb.softCodecs, []string{hostio.CodecAV1}) {
		t.Fatalf("session B softCodecs mutated: %v", sb.softCodecs)
	}
}
