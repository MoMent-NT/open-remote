// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// The caller keeps the rollback directory if restoration itself fails.
func transaction(change func(bool) error, install func() (func() error, error), confirm func() error) error {
	if err := change(false); err != nil {
		return errors.Join(err, change(true))
	}
	undo, err := install()
	if err != nil {
		return errors.Join(err, change(true))
	}
	if err = change(true); err == nil {
		err = confirm()
	}
	if err == nil {
		return nil
	}
	if restore := errors.Join(change(false), undo(), change(true)); restore != nil {
		return errors.Join(err, errRecovery, restore)
	}
	return err
}

func releaseNumber(v string) (uint64, error) {
	fields := strings.Split(v, ".")
	if len(fields) == 3 {
		var n uint64
		for _, field := range fields {
			value, err := strconv.ParseUint(field, 10, 16)
			if err != nil || strconv.FormatUint(value, 10) != field {
				return 0, fmt.Errorf("invalid release version %q", v)
			}
			n = n<<16 | value
		}
		return n, nil
	}
	return 0, fmt.Errorf("invalid release version %q", v)
}

type parsedReleaseVersion struct {
	mf                  bool
	major, minor, patch uint64
	prerelease          []string
}

func isASCIIAlnum(b byte) bool {
	return (b >= '0' && b <= '9') || (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z')
}

func isDigitsOnly(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func parseReleaseVersion(raw string) (parsedReleaseVersion, error) {
	if raw == "" || len(raw) > 64 || strings.ContainsAny(raw, "/\\:\x00") {
		return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
	}
	if strings.HasPrefix(raw, "v") || strings.HasPrefix(raw, "V") {
		return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
	}
	var out parsedReleaseVersion
	rest := raw
	if strings.HasPrefix(rest, "MF") {
		out.mf = true
		rest = rest[2:]
	}
	core := rest
	if dash := strings.IndexByte(rest, '-'); dash >= 0 {
		if !out.mf {
			return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
		}
		core = rest[:dash]
		pre := rest[dash+1:]
		if pre == "" {
			return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
		}
		parts := strings.Split(pre, ".")
		for _, part := range parts {
			if part == "" {
				return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
			}
			for i := 0; i < len(part); i++ {
				if !isASCIIAlnum(part[i]) {
					return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
				}
			}
			if isDigitsOnly(part) && len(part) > 1 && part[0] == '0' {
				return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
			}
		}
		out.prerelease = parts
	}
	fields := strings.Split(core, ".")
	if len(fields) != 3 {
		return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
	}
	var nums [3]uint64
	for i, field := range fields {
		value, err := strconv.ParseUint(field, 10, 16)
		if err != nil || strconv.FormatUint(value, 10) != field {
			return parsedReleaseVersion{}, fmt.Errorf("invalid release version %q", raw)
		}
		nums[i] = value
	}
	out.major, out.minor, out.patch = nums[0], nums[1], nums[2]
	return out, nil
}

func comparePrereleaseIDs(a, b string) int {
	aNum := isDigitsOnly(a)
	bNum := isDigitsOnly(b)
	switch {
	case aNum && bNum:
		if len(a) != len(b) {
			if len(a) < len(b) {
				return -1
			}
			return 1
		}
		return strings.Compare(a, b)
	case aNum:
		return -1
	case bNum:
		return 1
	default:
		return strings.Compare(a, b)
	}
}

func compareReleaseVersions(current, next string) (int, error) {
	a, err := parseReleaseVersion(current)
	if err != nil {
		return 0, err
	}
	b, err := parseReleaseVersion(next)
	if err != nil {
		return 0, err
	}
	if a.mf != b.mf {
		return 0, fmt.Errorf("release channel mismatch between %q and %q", current, next)
	}
	for _, pair := range [][2]uint64{{a.major, b.major}, {a.minor, b.minor}, {a.patch, b.patch}} {
		if pair[0] < pair[1] {
			return -1, nil
		}
		if pair[0] > pair[1] {
			return 1, nil
		}
	}
	if len(a.prerelease) == 0 && len(b.prerelease) == 0 {
		return 0, nil
	}
	if len(a.prerelease) == 0 {
		return 1, nil
	}
	if len(b.prerelease) == 0 {
		return -1, nil
	}
	limit := len(a.prerelease)
	if len(b.prerelease) < limit {
		limit = len(b.prerelease)
	}
	for i := 0; i < limit; i++ {
		if cmp := comparePrereleaseIDs(a.prerelease[i], b.prerelease[i]); cmp != 0 {
			return cmp, nil
		}
	}
	if len(a.prerelease) < len(b.prerelease) {
		return -1, nil
	}
	if len(a.prerelease) > len(b.prerelease) {
		return 1, nil
	}
	return 0, nil
}

func releaseTag(version string) string {
	if strings.HasPrefix(version, "MF") || strings.HasPrefix(version, "v") {
		return version
	}
	return "v" + version
}

func matchRelease(sums, digest string) bool {
	if len(digest) != 64 {
		return false
	}
	for _, line := range strings.Split(sums, "\n") {
		if strings.TrimSpace(line) == digest+"  open-remote-windows-x64.zip" {
			return true
		}
	}
	return false
}

// A portable Windows install may share a folder with user files. Move only
// paths supplied by the package and record the old files for rollback.
func overlay(root, payload, backup string) (func() error, error) {
	return overlayChecked(root, payload, backup, nil)
}

func overlayChecked(root, payload, backup string, verify func(string) error) (func() error, error) {
	type move struct {
		destination string
		previous    string
		installed   bool
	}
	var moves []move
	var directories []string
	rollback := func() error {
		var result error
		for i := len(moves) - 1; i >= 0; i-- {
			m := moves[i]
			if m.installed {
				result = errors.Join(result, removeFile(m.destination))
			}
			if m.previous != "" {
				result = errors.Join(result, renameFile(m.previous, m.destination))
			}
		}
		for i := len(directories) - 1; i >= 0; i-- {
			result = errors.Join(result, os.Remove(directories[i]))
		}
		if result != nil {
			return errors.Join(errRecovery, result)
		}
		return nil
	}
	err := filepath.WalkDir(payload, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || path == payload {
			return err
		}
		rel, err := filepath.Rel(payload, path)
		if err != nil {
			return err
		}
		destination := filepath.Join(root, rel)
		exists, err := checkDestination(destination, entry.IsDir())
		if err != nil {
			return err
		}
		if exists && verify != nil {
			if err := verify(destination); err != nil {
				return err
			}
		}
		if entry.IsDir() {
			if !exists {
				if err := os.Mkdir(destination, 0755); err != nil {
					return err
				}
				directories = append(directories, destination)
			}
			return nil
		}
		m := move{destination: destination}
		if exists {
			previous := filepath.Join(backup, rel)
			if err := os.MkdirAll(filepath.Dir(previous), 0700); err != nil {
				return err
			}
			if err := renameFile(destination, previous); err != nil {
				return err
			}
			m.previous = previous
		}
		moves = append(moves, m)
		if err := renameFile(path, destination); err != nil {
			return err
		}
		moves[len(moves)-1].installed = true
		return nil
	})
	if err != nil {
		return nil, errors.Join(err, rollback())
	}
	return rollback, nil
}
