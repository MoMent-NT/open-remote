// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package filetransfer

import (
	"context"
	"encoding/json"
	"fmt"
)

const ctrlBatchBudget = MaxCtrlMessageSize - (4 << 10)

func marshalChunkWithSplit[T any](items []T, makeMsg func(part []T, done bool) CtrlMessage, isLast bool, out *[][]byte) error {
	msg := makeMsg(items, isLast)
	body, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	if len(body) <= MaxCtrlMessageSize {
		*out = append(*out, body)
		return nil
	}
	if len(items) <= 1 {
		return fmt.Errorf("目录条目过大，超过控制通道限制")
	}
	mid := len(items) / 2
	if err := marshalChunkWithSplit(items[:mid], makeMsg, false, out); err != nil {
		return err
	}
	return marshalChunkWithSplit(items[mid:], makeMsg, isLast, out)
}

func buildListDirBatches(reqID string, res ListResult) ([][]byte, error) {
	base := ListResult{
		Path:        res.Path,
		DisplayPath: res.DisplayPath,
		ParentPath:  res.ParentPath,
		Writable:    res.Writable,
		IsVirtual:   res.IsVirtual,
	}
	makeMsg := func(part []Entry, done bool) CtrlMessage {
		chunk := base
		chunk.Entries = part
		return CtrlMessage{
			Kind:  "list_dir_resp",
			ReqID: reqID,
			List:  &chunk,
			Done:  done,
		}
	}
	if len(res.Entries) == 0 {
		body, err := json.Marshal(makeMsg(res.Entries, true))
		if err != nil {
			return nil, err
		}
		if len(body) > MaxCtrlMessageSize {
			return nil, fmt.Errorf("目录响应过大，超过控制通道限制")
		}
		return [][]byte{body}, nil
	}
	baseBody, err := json.Marshal(makeMsg([]Entry{}, true))
	if err != nil {
		return nil, err
	}
	if len(baseBody) >= MaxCtrlMessageSize {
		return nil, fmt.Errorf("目录响应头过大，超过控制通道限制")
	}
	budget := ctrlBatchBudget
	if budget <= len(baseBody) {
		budget = MaxCtrlMessageSize
	}
	var out [][]byte
	start := 0
	curBytes := len(baseBody)
	for i := range res.Entries {
		itemBody, err := json.Marshal(res.Entries[i])
		if err != nil {
			return nil, err
		}
		itemLen := len(itemBody) + 1
		if i > start && (i-start >= CtrlBatchEntries || curBytes+itemLen > budget) {
			if err := marshalChunkWithSplit(res.Entries[start:i], makeMsg, false, &out); err != nil {
				return nil, err
			}
			start = i
			curBytes = len(baseBody)
		}
		curBytes += itemLen
	}
	if err := marshalChunkWithSplit(res.Entries[start:], makeMsg, true, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func buildWalkDirBatches(reqID string, res WalkResult) ([][]byte, error) {
	type walkItem struct {
		isDir bool
		dir   string
		file  WalkFile
	}
	base := WalkResult{
		RootName:   res.RootName,
		RootPath:   res.RootPath,
		TotalBytes: res.TotalBytes,
	}
	makeEmpty := func(done bool) CtrlMessage {
		chunk := base
		return CtrlMessage{
			Kind:  "walk_dir_resp",
			ReqID: reqID,
			Walk:  &chunk,
			Done:  done,
		}
	}
	total := len(res.Dirs) + len(res.Files)
	if total == 0 {
		body, err := json.Marshal(makeEmpty(true))
		if err != nil {
			return nil, err
		}
		if len(body) > MaxCtrlMessageSize {
			return nil, fmt.Errorf("目录扫描响应过大，超过控制通道限制")
		}
		return [][]byte{body}, nil
	}
	baseBody, err := json.Marshal(makeEmpty(true))
	if err != nil {
		return nil, err
	}
	if len(baseBody) >= MaxCtrlMessageSize {
		return nil, fmt.Errorf("目录扫描响应头过大，超过控制通道限制")
	}
	makeMsg := func(part []walkItem, done bool) CtrlMessage {
		chunk := base
		for _, it := range part {
			if it.isDir {
				chunk.Dirs = append(chunk.Dirs, it.dir)
			} else {
				chunk.Files = append(chunk.Files, it.file)
			}
		}
		return CtrlMessage{
			Kind:  "walk_dir_resp",
			ReqID: reqID,
			Walk:  &chunk,
			Done:  done,
		}
	}
	budget := ctrlBatchBudget
	if budget <= len(baseBody) {
		budget = MaxCtrlMessageSize
	}
	var out [][]byte
	cur := make([]walkItem, 0, min(total, CtrlBatchEntries))
	curBytes := len(baseBody)
	flush := func(done bool) error {
		if len(cur) == 0 {
			return nil
		}
		if err := marshalChunkWithSplit(cur, makeMsg, done, &out); err != nil {
			return err
		}
		cur = cur[:0]
		curBytes = len(baseBody)
		return nil
	}
	for i := range res.Dirs {
		itemBody, err := json.Marshal(res.Dirs[i])
		if err != nil {
			return nil, err
		}
		itemLen := len(itemBody) + 1
		if len(cur) > 0 && (len(cur) >= CtrlBatchEntries || curBytes+itemLen > budget) {
			if err := flush(false); err != nil {
				return nil, err
			}
		}
		cur = append(cur, walkItem{isDir: true, dir: res.Dirs[i]})
		curBytes += itemLen
	}
	for i := range res.Files {
		itemBody, err := json.Marshal(res.Files[i])
		if err != nil {
			return nil, err
		}
		itemLen := len(itemBody) + 1
		if len(cur) > 0 && (len(cur) >= CtrlBatchEntries || curBytes+itemLen > budget) {
			if err := flush(false); err != nil {
				return nil, err
			}
		}
		cur = append(cur, walkItem{file: res.Files[i]})
		curBytes += itemLen
	}
	if err := flush(true); err != nil {
		return nil, err
	}
	return out, nil
}

func (e *PeerEngine) handleHostRequest(m CtrlMessage) {
	switch m.Kind {
	case "sys_info":
		info := GetSysInfo()
		_ = e.sendCtrl(CtrlMessage{Kind: "sys_info_resp", ReqID: m.ReqID, SysInfo: &info})
	case "list_dir":
		res, err := listDirForHost(m.Path)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "list_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
			return
		}
		frames, err := buildListDirBatches(m.ReqID, res)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "list_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
			return
		}
		if err := e.sendCtrlRawBatched(frames); err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "list_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
		}
	case "mkdir":
		entry, err := makeDir(m.ParentPath, m.Name, m.Conflict)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "mkdir_resp", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		_ = e.sendCtrl(CtrlMessage{Kind: "mkdir_resp", ReqID: m.ReqID, Entry: &entry})
	case "mkdir_tree":
		if err := MakeDirTree(m.ParentPath, m.Paths); err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "mkdir_tree_resp", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		_ = e.sendCtrl(CtrlMessage{Kind: "mkdir_tree_resp", ReqID: m.ReqID})
	case "rename":
		entry, err := RenameEntry(m.Path, m.NewName)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "rename_resp", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		_ = e.sendCtrl(CtrlMessage{Kind: "rename_resp", ReqID: m.ReqID, Entry: &entry})
	case "delete":
		deleted, failed := DeletePaths(m.Paths)
		_ = e.sendCtrl(CtrlMessage{Kind: "delete_resp", ReqID: m.ReqID, Deleted: deleted, Failed: failed})
	case "walk_dir":
		res, err := walkDirForHost(m.Path, 0, 0)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "walk_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
			return
		}
		frames, err := buildWalkDirBatches(m.ReqID, res)
		if err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "walk_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
			return
		}
		if err := e.sendCtrlRawBatched(frames); err != nil {
			_ = e.sendCtrl(CtrlMessage{Kind: "walk_dir_resp", ReqID: m.ReqID, Error: err.Error(), Done: true})
		}
	case "tx_pull":
		e.handleHostPull(m)
	}
}

func (e *PeerEngine) handleHostPull(m CtrlMessage) {
	clean := normalizeAbsPath(m.RemotePath)
	if clean == "" || isDriveRoot(clean) {
		_ = e.sendCtrl(CtrlMessage{Kind: "tx_pull_resp", ReqID: m.ReqID, TransferID: m.TransferID, Error: "不支持下载该路径"})
		return
	}
	f, err := openFileForHost(clean)
	if err != nil {
		_ = e.sendCtrl(CtrlMessage{Kind: "tx_pull_resp", ReqID: m.ReqID, TransferID: m.TransferID, Error: err.Error()})
		return
	}
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		_ = f.Close()
		_ = e.sendCtrl(CtrlMessage{Kind: "tx_pull_resp", ReqID: m.ReqID, TransferID: m.TransferID, Error: "目标不是普通文件"})
		return
	}
	size := fi.Size()
	modTime := fi.ModTime().Unix()
	startOffset := int64(0)
	if m.Offset > 0 {
		if m.Offset <= size && size == m.Size && modTime == m.ModTime {
			startOffset = m.Offset
		} else {
			_ = f.Close()
			_ = e.sendCtrl(CtrlMessage{Kind: "tx_pull_resp", ReqID: m.ReqID, TransferID: m.TransferID, Error: "stale_resume"})
			return
		}
	}

	ctx, cancel := context.WithCancel(context.Background())
	e.mu.Lock()
	e.senders[m.TransferID] = &txActive{cancel: cancel}
	e.mu.Unlock()

	if err := e.sendCtrl(CtrlMessage{
		Kind:       "tx_pull_resp",
		ReqID:      m.ReqID,
		TransferID: m.TransferID,
		Size:       size,
		ModTime:    modTime,
		Offset:     startOffset,
	}); err != nil {
		cancel()
		_ = f.Close()
		e.mu.Lock()
		delete(e.senders, m.TransferID)
		e.mu.Unlock()
		return
	}

	go func() {
		defer cancel()
		defer f.Close()
		defer func() {
			e.mu.Lock()
			delete(e.senders, m.TransferID)
			e.mu.Unlock()
		}()
		shaHex, sendErr := e.streamFile(ctx, m.TransferID, f, startOffset, size, nil)
		if sendErr != nil {
			if ctx.Err() == nil {
				_ = e.sendCtrl(CtrlMessage{Kind: "tx_error", TransferID: m.TransferID, Error: sendErr.Error()})
			}
			return
		}
		_ = e.sendCtrl(CtrlMessage{Kind: "tx_finish", TransferID: m.TransferID, SHA256: shaHex})
	}()
}
