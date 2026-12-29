// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

export { SignalRoom } from "./room";
import { CodeStore, parseCodeRequest } from "./codes";
export { CodeStore };

export interface Env {
  ROOMS: DurableObjectNamespace;
  CODES: DurableObjectNamespace<CodeStore>;
  CODE_LIMIT: RateLimit;
  // 房间和配置接口的可选限速。
  REQUEST_LIMIT?: RateLimit;
  // TURN 签发所需的限速。
  TURN_LIMIT?: RateLimit;
  ROOM_TOKEN?: string;
  BOOTSTRAP_TOKEN?: string;
  TURN_KEY_ID?: string;
  TURN_API_TOKEN?: string;
}

type TurnConfig = Required<Pick<Env, "BOOTSTRAP_TOKEN" | "TURN_KEY_ID" | "TURN_API_TOKEN">>;
const ROOM = /^\/v1\/room\/([a-f0-9]{64})$/;
const UPDATE_FEED_URL = "https://raw.githubusercontent.com/MoMent-NT/open-remote/master/.github/update-feed.json";
const STUN = "stun:stun.cloudflare.com:3478";
const TURN_URLS = new Set([
  "turn:turn.cloudflare.com:3478?transport=udp",
  "turn:turn.cloudflare.com:443?transport=udp",
  "turn:turn.cloudflare.com:3478?transport=tcp",
  "turn:turn.cloudflare.com:80?transport=tcp",
  "turns:turn.cloudflare.com:5349?transport=tcp",
  "turns:turn.cloudflare.com:443?transport=tcp",
]);
const encoder = new TextEncoder();

function json(body: unknown, status = 200): Response {
  const headers = new Headers({ "Cache-Control": "no-store" });
  if (status === 401) headers.set("WWW-Authenticate", "Bearer");
  if (status === 429) headers.set("Retry-After", "60");
  return Response.json(body, { status, headers });
}

function authorized(request: Request, token: string): boolean {
  const header = request.headers.get("Authorization");
  if (!header || header.length !== token.length + 7) return false;
  const actual = encoder.encode(header);
  const expected = encoder.encode(`Bearer ${token}`);
  return actual.length === expected.length && crypto.subtle.timingSafeEqual(actual, expected);
}

function turnEnabled(env: Env): env is Env & TurnConfig {
  const token = env.BOOTSTRAP_TOKEN;
  return !!token && /^[A-Za-z0-9_-]{43,128}$/.test(token) &&
    new Set(token).size >= 12 && !/^(.+)\1+$/.test(token) &&
    token !== env.ROOM_TOKEN && token !== env.TURN_API_TOKEN && token !== env.TURN_KEY_ID &&
    /^[A-Za-z0-9_-]{1,128}$/.test(env.TURN_KEY_ID ?? "") &&
    /^[A-Za-z0-9_-]{1,256}$/.test(env.TURN_API_TOKEN ?? "");
}

function iceServersFrom(data: unknown) {
  if (!data || typeof data !== "object" || !("iceServers" in data) || !Array.isArray(data.iceServers)) {
    return [];
  }
  const servers = [];
  for (const entry of data.iceServers) {
    if (!entry || typeof entry !== "object") continue;
    const { urls, username, credential } = entry;
    if (typeof username !== "string" || !/^[!-~]{1,1024}$/.test(username) ||
        typeof credential !== "string" || !/^[!-~]{1,1024}$/.test(credential)) continue;
    const list = Array.isArray(urls) ? urls : [urls];
    const allowed = [...new Set(list.filter((url) => TURN_URLS.has(url)))];
    if (allowed.length) servers.push({ urls: allowed, username, credential });
  }
  return servers;
}

async function issueTurn(env: TurnConfig): Promise<Response> {
  const failed = () => json({ error: "turn_upstream_failed" }, 502);
  try {
    const upstream = await fetch(
      `https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`,
      {
        method: "POST",
        redirect: "manual",
        signal: AbortSignal.timeout(4000),
        headers: { Authorization: `Bearer ${env.TURN_API_TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({ ttl: 3600 }),
      },
    );
    if (!upstream.ok) return failed();
    const iceServers = iceServersFrom(await upstream.json());
    return iceServers.length ? json({ iceServers }) : failed();
  } catch {
    return failed();
  }
}

async function rateLimit(env: Env, binding: "REQUEST_LIMIT" | "TURN_LIMIT", key: string): Promise<Response | null> {
  const unavailable = () => binding === "TURN_LIMIT" ? json({ error: "turn_rate_limit_unavailable" }, 503) : null;
  try {
    const limit = env[binding];
    if (typeof limit?.limit !== "function") return unavailable();
    const { success } = await limit.limit({ key });
    if (binding === "TURN_LIMIT" && typeof success !== "boolean") return unavailable();
    if (success) return null;
    return json({ error: "rate_limited" }, 429);
  } catch {
    return unavailable();
  }
}

function roomAccess(request: Request,env: Env) {
    if (env.ROOM_TOKEN !== undefined) {
      if (!/^[A-Za-z0-9._~+\/-]{1,256}={0,2}$/.test(env.ROOM_TOKEN)) return json({ error: "room_disabled" }, 503);
      if (!authorized(request, env.ROOM_TOKEN)) return json({ error: "unauthorized" }, 401);
    }
    return null;
}

async function fetchUpdateFeed(): Promise<Response> {
  try {
    const upstream = await fetch(UPDATE_FEED_URL, {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(4000),
      headers: { Accept: "application/json", "User-Agent": "openremote-blind-signal" },
      cf: { cacheTtl: 60, cacheEverything: true },
    } as RequestInit);
    if (!upstream.ok) return json({ error: "update_feed_unavailable" }, 502);
    const data = await upstream.json();
    if (!Array.isArray(data)) return json({ error: "update_feed_unavailable" }, 502);
    return Response.json(data, {
      status: 200,
      headers: { "Cache-Control": "public, max-age=60" },
    });
  } catch {
    return json({ error: "update_feed_unavailable" }, 502);
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.protocol !== "https:" || request.headers.has("Origin")) return json({ error: "forbidden" }, 403);
    if (url.search) return json({ error: "unexpected_query" }, 400);

    if (url.pathname === "/update-feed.json") {
      if (request.method !== "GET") return json({ error: "method_not_allowed" }, 405);
      const ip = request.headers.get("CF-Connecting-IP") || "unknown";
      const rejected = await rateLimit(env, "REQUEST_LIMIT", `ip:${ip}`);
      if (rejected) return rejected;
      return fetchUpdateFeed();
    }

    const action = /^\/v1\/codes\/(create|redeem|cancel)$/.exec(url.pathname)?.[1];
    if (action) {
      const denied = roomAccess(request,env);
      if (denied) return denied;
      if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
      try {
        const ip = request.headers.get("CF-Connecting-IP") || "unknown";
        const { success } = await env.CODE_LIMIT.limit({ key: `ip:${ip}` });
        if (success === false) return json({ error: "rate_limited" }, 429);
        if (success !== true) return json({ error: "codes_unavailable" }, 503);
        const input = await parseCodeRequest(request, action);
        if (!input) return json({ error: "invalid_request" }, 400);
        const store = env.CODES.getByName("public");
        if (input.action === "create") return json({ code: await store.create(input.data) });
        const result = await store.consume(input.code, input.ticket);
        return result ? json(result) : json({ error: "invalid_code" }, 404);
      } catch {
        return json({ error: "codes_unavailable" }, 503);
      }
    }

    const room = ROOM.exec(url.pathname);
    const turn = url.pathname === "/v1/turn";
    if (!room && !turn && url.pathname !== "/v1/bootstrap") return json({ error: "not_found" }, 404);
    if (request.method !== (turn ? "POST" : "GET")) return json({ error: "method_not_allowed" }, 405);

    const ip = request.headers.get("CF-Connecting-IP") || "unknown";
    const rejected = await rateLimit(env, turn ? "TURN_LIMIT" : "REQUEST_LIMIT", `ip:${ip}`);
    if (rejected) return rejected;
    if (turn) {
      if (!turnEnabled(env)) return json({ error: "turn_disabled" }, 404);
      if (!authorized(request, env.BOOTSTRAP_TOKEN)) return json({ error: "unauthorized" }, 401);
      // 限制同一节点内所有地址的签发尝试。
      const busy = await rateLimit(env, "TURN_LIMIT", "issued");
      if (busy) return busy;
      return issueTurn(env);
    }

    const denied = roomAccess(request,env);
    if (denied) return denied;
    if (!room) {
      return json({ version: 1, iceServers: [{ urls: [STUN] }], turnAvailable: turnEnabled(env) });
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return json({ error: "upgrade_required" }, 426);
    }
    const rawSlot = request.headers.get("X-OpenRemote-Slot");
    const slot = rawSlot === "0" || rawSlot === "1" ? rawSlot : undefined;
    const roomHeaders: Record<string, string> = { Upgrade: "websocket" };
    if (slot) roomHeaders["X-OpenRemote-Slot"] = slot;
    return env.ROOMS.getByName(room[1]).fetch("https://room.internal/", {
      headers: roomHeaders,
    });
  },
} satisfies ExportedHandler<Env>;
