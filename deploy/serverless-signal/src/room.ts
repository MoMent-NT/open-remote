// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
import { DurableObject } from "cloudflare:workers";
import type { Env } from "./index";

const MAX_PEERS = 2;
const MAX_MESSAGE_BYTES = 96 * 1024;
const PEER_READY = JSON.stringify({ type: "peer_ready" });
const PEER_LEFT = JSON.stringify({ type: "peer_left" });
const OPEN = 1;
const CLOSE_PEER_LEFT = 1001;
const CLOSE_UNSUPPORTED = 1003;
const CLOSE_TOO_BIG = 1009;
const CLOSE_INTERNAL = 1011;

// 记录房间已经主动关掉的连接，避免它的后续事件牵连新会话
interface Attachment {
  dead: boolean;
  slot?: "0" | "1";
}

export class SignalRoom extends DurableObject<Env> {
  fetch(request: Request): Response {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return Response.json({ error: "upgrade_required" }, { status: 426 });
    }
    const rawSlot = request.headers.get("X-OpenRemote-Slot");
    const slot = rawSlot === "0" || rawSlot === "1" ? rawSlot : undefined;
    if (slot) {
      const existing = this.live().find((ws) => this.slotOf(ws) === slot);
      if (existing) {
        try {
          existing.send(PEER_LEFT);
        } catch {
          // 旧连接已不可写时直接清理
        }
        this.leave(existing, CLOSE_PEER_LEFT, "peer_replaced");
      }
    }
    if (this.live().length >= MAX_PEERS) {
      return Response.json({ error: "room_full" }, { status: 429, headers: { "Retry-After": "60" } });
    }

    const pair = new WebSocketPair();
    this.ctx.acceptWebSocket(pair[1]);
    if (slot) {
      try {
        pair[1].serializeAttachment({ dead: false, slot } satisfies Attachment);
      } catch {
        // 连接已消失时无需记录槽位
      }
    }
    const peers = this.live();
    if (peers.length === MAX_PEERS) {
      try {
        for (const peer of peers) peer.send(PEER_READY);
      } catch {
        this.leave(peers[0], CLOSE_INTERNAL, "send_failed");
      }
    }
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): void {
    if (!this.isCurrent(ws)) return;
    if (typeof message === "string") {
      this.leave(ws, CLOSE_UNSUPPORTED, "text_not_allowed");
      return;
    }
    if (message.byteLength > MAX_MESSAGE_BYTES) {
      this.leave(ws, CLOSE_TOO_BIG, "message_too_big");
      return;
    }
    const peers = this.live().filter((peer) => peer !== ws);
    if (peers.length !== 1) return;
    try {
      peers[0].send(message);
    } catch {
      this.leave(ws, CLOSE_INTERNAL, "send_failed");
    }
  }

  webSocketClose(ws: WebSocket, code: number, reason: string): void {
    if (!this.isCurrent(ws)) {
      try {
        ws.close(code, reason);
      } catch {
        // 连接已关闭时无需再关
      }
      return;
    }
    this.leave(ws, CLOSE_PEER_LEFT, "peer_left");
  }

  webSocketError(ws: WebSocket): void {
    if (!this.isCurrent(ws)) return;
    this.leave(ws, CLOSE_INTERNAL, "peer_error");
  }

  // 房间仍在使用的连接
  private live(): WebSocket[] {
    return this.ctx.getWebSockets().filter((ws) => this.isCurrent(ws) && ws.readyState === OPEN);
  }

  // 连接属于当前会话，不是房间已经关掉的旧连接
  private isCurrent(ws: WebSocket): boolean {
    let attachment: Attachment | null = null;
    try {
      attachment = ws.deserializeAttachment() as Attachment | null;
    } catch {
      attachment = null;
    }
    return attachment?.dead !== true;
  }

  private slotOf(ws: WebSocket): "0" | "1" | undefined {
    try {
      const attachment = ws.deserializeAttachment() as Attachment | null;
      return attachment?.slot === "0" || attachment?.slot === "1" ? attachment.slot : undefined;
    } catch {
      return undefined;
    }
  }

  // 一侧离开或出错：先通知其余连接，再全部关闭
  private leave(ws: WebSocket, code: number, reason: string): void {
    this.kill(ws, code, reason);
    for (const peer of this.ctx.getWebSockets()) {
      if (!this.isCurrent(peer) || peer === ws || peer.readyState !== OPEN) continue;
      try {
        peer.send(PEER_LEFT);
      } catch {
        // 连接已消失时无需通知
      }
    }
    this.clear(CLOSE_PEER_LEFT, "peer_left");
  }

  private clear(code: number, reason: string): void {
    for (const socket of this.ctx.getWebSockets()) {
      if (!this.isCurrent(socket) || socket.readyState !== OPEN) continue;
      this.kill(socket, code, reason);
    }
  }

  private kill(ws: WebSocket, code: number, reason: string): void {
    try {
      ws.serializeAttachment({ dead: true } satisfies Attachment);
    } catch {
      // 连接已消失时无需标记
    }
    try {
      ws.close(code, reason);
    } catch {
      // 连接已关闭时无需再关
    }
  }
}
