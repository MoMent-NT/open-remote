// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import https from "node:https";
import { build } from "esbuild";
import { Miniflare, Log, LogLevel, convertV4MiniflareOptions } from "miniflare";
import WebSocket from "ws";

const STUN = "stun:stun.cloudflare.com:3478";
const TURN = "turn:turn.cloudflare.com:3478?transport=udp";
const turnEnv = {
  BOOTSTRAP_TOKEN: "k7Qv2Xp9Lm4Tz8Rw1Yc6Bn3Jd5Hs0GfAeUiOqZxSlVbCtMrDyPnKwEjFhGaIdBu",
  TURN_KEY_ID: "key-1",
  TURN_API_TOKEN: "api-token-1",
};
const turnRequest = { method: "POST", headers: { Authorization: `Bearer ${turnEnv.BOOTSTRAP_TOKEN}` } };
const MAX = 96 * 1024;
const PEER_READY = JSON.stringify({ type: "peer_ready" });
const PEER_LEFT = JSON.stringify({ type: "peer_left" });

async function bundle() {
  const out = await build({
    entryPoints: ["src/index.ts"],
    bundle: true,
    format: "esm",
    write: false,
    external: ["cloudflare:workers"],
    target: "es2022",
    logLevel: "silent",
  });
  return out.outputFiles[0].text;
}

const script = await bundle();
const running = [];

async function start(env = {}, limits = true, upstream = () => new Response(null, { status: 500 })) {
  const calls = [];
  const options = {
    host: "127.0.0.1",
    port: 0,
    https: true,
    cf: false,
    // 在本地截获所有出站请求。
    async outboundService(req) {
      calls.push({
        url: req.url,
        method: req.method,
        authorization: req.headers.get("Authorization"),
        contentType: req.headers.get("Content-Type"),
        body: await req.json().catch(() => null),
      });
      return upstream();
    },
    compatibilityDate: "2026-12-01",
    log: new Log(LogLevel.ERROR),
    modules: true,
    script,
    durableObjects: {
      ROOMS: { className: "SignalRoom", useSQLite: true },
      CODES: { className: "CodeStore", useSQLite: true },
    },
    bindings: env,
  };
  if (typeof limits === "function") {
    // 在测试入口替换限速绑定。
    options.modules = [
      { type: "ESModule", path: "test-worker.mjs", contents: `
        import worker from "./worker.mjs";
        export { SignalRoom, CodeStore } from "./worker.mjs";
        const limiter = { limit: ${limits} };
        export default {
          fetch(req, env) {
            return worker.fetch(req, { ...env, REQUEST_LIMIT: limiter, TURN_LIMIT: limiter, CODE_LIMIT: limiter });
          }
        };
      ` },
      { type: "ESModule", path: "worker.mjs", contents: script },
    ];
    delete options.script;
  } else if (limits) {
    options.ratelimits = {
      CODE_LIMIT: { namespace_id: "83164103", simple: { limit: 10, period: 60 } },
      REQUEST_LIMIT: { namespace_id: "83164101", simple: { limit: 120, period: 60 } },
      TURN_LIMIT: { namespace_id: "83164102", simple: { limit: 10, period: 60 } },
    };
  }
  const mf = new Miniflare(convertV4MiniflareOptions(options));
  running.push(mf);
  const url = await mf.ready;
  return { calls, origin: url.href.replace(/\/$/, ""), ws: url.href.replace(/^http/, "ws").replace(/\/$/, "") };
}

function open(site, room, headers = {}) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(`${site.ws}/v1/room/${room}`, { rejectUnauthorized: false, headers });
    const log = [];
    socket.log = log;
    socket.on("message", (data, binary) => log.push({ kind: binary ? "bin" : "text", data }));
    socket.on("close", (code, reason) => {
      log.push({ kind: "close", code, reason: reason.toString() });
      socket.closed = true;
    });
    socket.on("open", () => resolve(socket));
    socket.on("unexpected-response", (_req, res) => reject(new Error(`http ${res.statusCode}`)));
    socket.on("error", reject);
  });
}

function settle(ms = 250) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function texts(socket) {
  return socket.log.filter((entry) => entry.kind === "text").map((entry) => entry.data.toString());
}

function binaries(socket) {
  return socket.log.filter((entry) => entry.kind === "bin").map((entry) => entry.data);
}

function left(socket) {
  return texts(socket).includes(PEER_LEFT);
}

// 本地运行时使用自签证书，测试里固定信任它。
function request(site, path, { method = "GET", headers = {}, data } = {}) {
  return new Promise((resolve, reject) => {
    const call = https.request(`${site.origin}${path}`, { method, headers, rejectUnauthorized: false }, (response) => {
      const chunks = [];
      response.on("data", (chunk) => chunks.push(chunk));
      response.on("end", () => {
        const raw = Buffer.concat(chunks).toString("utf8");
        let body = null;
        try {
          body = raw ? JSON.parse(raw) : null;
        } catch {
          body = null;
        }
        resolve({ status: response.statusCode, body });
      });
    });
    call.on("error", reject);
    call.end(data);
  });
}

after(async () => {
  await Promise.all(running.map((mf) => mf.dispose()));
});

describe("房间转发", () => {
  let site;
  before(async () => {
    site = await start();
  });

  it("双方到齐各收到一条 peer_ready", async () => {
    const room = "a".repeat(64);
    const a = await open(site, room);
    await settle();
    assert.deepEqual(texts(a), []);
    const b = await open(site, room);
    await settle();
    for (const socket of [a, b]) {
      assert.deepEqual(texts(socket), [PEER_READY]);
    }
    a.close();
    b.close();
    await settle();
  });

  it("二进制消息双向转发且内容不变", async () => {
    const room = "b".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    a.send(Buffer.from([1, 2, 3, 4]));
    b.send(Buffer.alloc(300, 9));
    await settle();
    assert.deepEqual(binaries(b), [Buffer.from([1, 2, 3, 4])]);
    assert.equal(binaries(a).length, 1);
    assert.equal(binaries(a)[0].length, 300);
    assert.ok(binaries(a)[0].every((byte) => byte === 9));
    a.close();
    b.close();
    await settle();
  });

  it("刚好 96KiB 可以转发，超过就通知另一侧并关闭发送方", async () => {
    const room = "c".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    a.send(Buffer.alloc(MAX, 1));
    await settle();
    assert.equal(binaries(b).length, 1);
    assert.equal(binaries(b)[0].length, MAX);
    a.send(Buffer.alloc(MAX + 1, 1));
    await settle();
    assert.ok(a.closed, "超限的发送方应被关闭");
    assert.ok(left(b), "另一侧应收到对端离开的通知");
    assert.equal(binaries(b).length, 1, "超限的消息不得转发");
    await settle();
  });

  it("文本消息会被拒绝并通知另一侧", async () => {
    const room = "d".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    a.send("hello");
    await settle();
    assert.ok(a.closed);
    assert.ok(left(b));
    assert.deepEqual(binaries(b), []);
    await settle();
  });

  it("第三人被拒绝", async () => {
    const room = "e".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    await assert.rejects(() => open(site, room), /http 429/);
    a.close();
    b.close();
    await settle();
  });

  it("一侧离开立即通知另一侧", async () => {
    const room = "f".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    a.close();
    await settle();
    assert.ok(left(b), "留下的连接应收到对端离开的通知");
    assert.equal(binaries(b).length, 0);
  });

  it("房间归零后新的一对不会混入旧连接", async () => {
    const room = "1".repeat(64);
    const first = await open(site, room);
    const second = await open(site, room);
    await settle();
    first.close();
    await settle(600);
    assert.ok(left(second), "旧连接应收到对端离开的通知");
    const third = await open(site, room);
    const fourth = await open(site, room);
    await settle();
    for (const socket of [third, fourth]) {
      assert.deepEqual(texts(socket), [PEER_READY]);
    }
    third.send(Buffer.from([7]));
    await settle();
    assert.deepEqual(binaries(fourth), [Buffer.from([7])]);
    assert.deepEqual(binaries(second), []);
    third.close();
    fourth.close();
    await settle();
  });

  it("房间名必须是 64 位小写十六进制", async () => {
    for (const bad of ["A".repeat(64), "a".repeat(63), "a".repeat(65), "g".repeat(64)]) {
      await assert.rejects(() => open(site, bad), /http 404/);
    }
  });

  it("同槽位重连在满员房间踢掉旧连接并允许对端重新会合", async () => {
    const room = "2".repeat(64);
    const old0 = await open(site, room, { "X-OpenRemote-Slot": "0" });
    const old1 = await open(site, room, { "X-OpenRemote-Slot": "1" });
    await settle();
    assert.deepEqual(texts(old0), [PEER_READY]);
    assert.deepEqual(texts(old1), [PEER_READY]);

    const new0 = await open(site, room, { "X-OpenRemote-Slot": "0" });
    await settle();
    assert.ok(left(old0), "同槽位旧连接应收到 peer_left");
    assert.ok(old0.closed || old0.readyState >= WebSocket.CLOSING, "同槽位旧连接应正在关闭或已关闭");
    assert.ok(left(old1), "对端旧连接应收到 peer_left");
    assert.deepEqual(texts(new0), []);

    // 旧连接延迟触发 close 不得影响新连接
    old0.close();
    old1.close();
    await settle();
    assert.ok(!new0.closed && new0.readyState === WebSocket.OPEN, "旧连接关闭不得牵连新连接");

    const new1 = await open(site, room, { "X-OpenRemote-Slot": "1" });
    await settle();
    assert.deepEqual(texts(new0), [PEER_READY]);
    assert.deepEqual(texts(new1), [PEER_READY]);
    new0.send(Buffer.from([4, 2]));
    await settle();
    assert.deepEqual(binaries(new1), [Buffer.from([4, 2])]);
    assert.deepEqual(binaries(old0), []);
    assert.deepEqual(binaries(old1), []);
    new0.close();
    new1.close();
    await settle();
  });

  it("单人等待时同槽位重连替换旧等待连接且不误发 peer_ready", async () => {
    const room = "3".repeat(64);
    const first = await open(site, room, { "X-OpenRemote-Slot": "0" });
    await settle();
    const replaced = await open(site, room, { "X-OpenRemote-Slot": "0" });
    await settle();
    assert.ok(left(first), "旧等待连接应收到 peer_left");
    assert.ok(first.closed || first.readyState >= WebSocket.CLOSING, "旧等待连接应正在关闭或已关闭");
    assert.deepEqual(texts(replaced), [], "单人替换不应误发 peer_ready");

    const peer = await open(site, room, { "X-OpenRemote-Slot": "1" });
    await settle();
    assert.deepEqual(texts(replaced), [PEER_READY]);
    assert.deepEqual(texts(peer), [PEER_READY]);
    replaced.close();
    peer.close();
    await settle();
  });

  it("无槽位或非法槽位在满员房间仍返回 429", async () => {
    const room = "4".repeat(64);
    const a = await open(site, room);
    const b = await open(site, room);
    await settle();
    await assert.rejects(() => open(site, room), /http 429/);
    await assert.rejects(() => open(site, room, { "X-OpenRemote-Slot": "2" }), /http 429/);
    await assert.rejects(() => open(site, room, { "X-OpenRemote-Slot": "abc" }), /http 429/);
    await assert.rejects(() => open(site, room, { "X-OpenRemote-Slot": "0" }), /http 429/);
    a.close();
    b.close();
    await settle();
  });
});

describe("配置与鉴权", () => {
  it("bootstrap 只返回 Cloudflare STUN", async () => {
    const site = await start();
    const { status, body } = await request(site, "/v1/bootstrap");
    assert.equal(status, 200);
    assert.deepEqual(body, { version: 1, iceServers: [{ urls: [STUN] }], turnAvailable: false });
  });

  it("带 Origin 头或查询串被拒绝", async () => {
    const site = await start();
    assert.equal((await request(site, "/v1/bootstrap", { headers: { Origin: "https://evil.example" } })).status, 403);
    assert.equal((await request(site, "/v1/bootstrap?token=1")).status, 400);
    assert.equal((await request(site, "/v1/room/" + "a".repeat(64), { headers: { Origin: "https://evil.example" } })).status, 403);
  });

  it("方法不符返回 405，未知路径返回 404", async () => {
    const site = await start();
    assert.equal((await request(site, "/v1/bootstrap", { method: "POST" })).status, 405);
    assert.equal((await request(site, "/v1/other")).status, 404);
  });

  it("未配置 TURN 时返回 404", async () => {
    const site = await start();
    const response = await request(site, "/v1/turn", { method: "POST" });
    assert.equal(response.status, 404);
    assert.deepEqual(response.body, { error: "turn_disabled" });
  });

  it("ROOM_TOKEN 缺失或错误返回 401，正确时放行", async () => {
    const site = await start({ ROOM_TOKEN: "room-secret" });
    assert.equal((await request(site, "/v1/bootstrap")).status, 401);
    assert.equal((await request(site, "/v1/bootstrap", { headers: { Authorization: "Bearer wrong" } })).status, 401);
    assert.equal((await request(site, "/v1/bootstrap", { headers: { Authorization: "Bearer room-secret" } })).status, 200);
    await assert.rejects(() => open(site, "a".repeat(64)), /http 401/);
    const socket = await open(site, "a".repeat(64), { Authorization: "Bearer room-secret" });
    socket.close();
    await settle();
  });

  it("TURN 鉴权通过后才申请凭据，只返回允许的地址和凭据", async () => {
    const credentials = { username: "test-user", credential: "test-secret" };
    const site = await start(turnEnv, true, () => Response.json({
      iceServers: [
        { urls: [STUN, TURN, TURN, "turn:other.example:3478"], ...credentials, extra: "private" },
        { urls: TURN, username: "invalid user", credential: "secret" },
      ],
    }));
    assert.equal((await request(site, "/v1/turn", { method: "POST" })).status, 401);
    assert.equal((await request(site, "/v1/turn", { method: "POST", headers: { Authorization: "Bearer nope" } })).status, 401);
    assert.deepEqual(site.calls, []);
    assert.deepEqual(await request(site, "/v1/turn", turnRequest), {
      status: 200, body: { iceServers: [{ urls: [TURN], ...credentials }] },
    });
    assert.deepEqual(site.calls, [{
      url: "https://rtc.live.cloudflare.com/v1/turn/keys/key-1/credentials/generate-ice-servers",
      method: "POST",
      authorization: "Bearer api-token-1",
      contentType: "application/json",
      body: { ttl: 3600 },
    }]);
  });

  it("TURN 上游报错或没有可用地址时返回 502", async () => {
    const responses = [
      new Response("private", { status: 403 }),
      Response.json({ iceServers: [{ urls: [STUN], username: "user", credential: "secret" }] }),
    ];
    const site = await start(turnEnv, true, () => responses.shift());
    for (let i = 0; i < 2; i++) {
      assert.deepEqual(await request(site, "/v1/turn", turnRequest), {
        status: 502, body: { error: "turn_upstream_failed" },
      });
    }
    assert.equal(site.calls.length, 2);
  });

  for (const [name, limits] of [
    ["缺少绑定", false],
    ["限速结果无效", async () => ({ success: "false" })],
    ["IP 限速抛错", async ({ key }) => {
      if (key.startsWith("ip:")) throw new Error("unavailable");
      return { success: true };
    }],
    ["签发限速抛错", async ({ key }) => {
      if (key === "issued") throw new Error("unavailable");
      return { success: true };
    }],
  ]) {
    it(`TURN ${name}时不调用上游，普通端点仍可用`, async () => {
      const site = await start(turnEnv, limits);
      assert.deepEqual(await request(site, "/v1/turn", turnRequest), {
        status: 503, body: { error: "turn_rate_limit_unavailable" },
      });
      assert.deepEqual(site.calls, []);
      assert.deepEqual(await request(site, "/v1/bootstrap"), {
        status: 200, body: { version: 1, iceServers: [{ urls: [STUN] }], turnAvailable: true },
      });
      const socket = await open(site, "3".repeat(64));
      socket.close();
    });
  }

  for (const [name, limits] of [
    ["IP", async ({ key }) => ({ success: !key.startsWith("ip:") })],
    ["签发", async ({ key }) => ({ success: key !== "issued" })],
  ]) {
    it(`TURN ${name}超限时返回 429 且不调用上游`, async () => {
      const site = await start(turnEnv, limits);
      assert.deepEqual(await request(site, "/v1/turn", turnRequest), {
        status: 429, body: { error: "rate_limited" },
      });
      assert.deepEqual(site.calls, []);
    });
  }

  it("没有限速绑定时房间和配置接口照常工作", async () => {
    const site = await start({}, false);
    assert.equal((await request(site, "/v1/bootstrap")).status, 200);
    const a = await open(site, "2".repeat(64));
    const b = await open(site, "2".repeat(64));
    await settle();
    assert.deepEqual(texts(a), [PEER_READY]);
    a.send(Buffer.from([5]));
    await settle();
    assert.deepEqual(binaries(b), [Buffer.from([5])]);
    a.close();
    b.close();
    await settle();
  });
});

function postCode(site, action, body) {
  return request(site, '/v1/codes/' + action, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, data: JSON.stringify(body),
  });
}

describe('公开短码', () => {
  it('到期立即禁止兑换和撤销，清理后只保留未到期行', async () => {
    const mf = new Miniflare(convertV4MiniflareOptions({
      cf: false, compatibilityDate: '2026-12-01',
      durableObjects: { CODES: { className: 'ClockStore', useSQLite: true } },
      modules: [
        { type: 'ESModule', path: 'clock.mjs', contents: `
          import { CodeStore } from './worker.mjs';
          export class ClockStore extends CodeStore {
            async check() {
              const real = Date.now;
              const start = real() + 60000;
              let now = start;
              Date.now = () => now;
              try {
                const pair = { ticket: 'a'.repeat(64), pin: 'b'.repeat(64) };
                const long = await this.create({ ...pair, temporary: true });
                const short = await this.create({ ...pair, temporary: false });
                const count = () => this.ctx.storage.sql.exec('SELECT COUNT(*) AS n FROM codes').one().n;
                const first = await this.ctx.storage.getAlarm() - start;
                now += 300000;
                const expired = await this.consume(short);
                await this.alarm();
                const left = count();
                const next = await this.ctx.storage.getAlarm() - start;
                now += 300000;
                const cancelled = await this.consume(long, pair.ticket);
                await this.alarm();
                return [first, expired, left, next, cancelled, count()];
              } finally { Date.now = real; }
            }
          }
          export default { async fetch(req, env) {
            return Response.json(await env.CODES.getByName('clock').check());
          } };
        ` },
        { type: 'ESModule', path: 'worker.mjs', contents: script },
      ],
    }));
    running.push(mf);
    const response = await mf.dispatchFetch('https://clock.test/');
    assert.deepEqual(await response.json(), [300000, null, 1, 600000, null, 0]);
  });
  const pair = { ticket: 'ab'.repeat(32), pin: 'cd'.repeat(32), temporary: false };
  it('私有站点的短码受房间令牌保护', async () => {
    const site = await start({ ROOM_TOKEN: 'private' });
    for (const action of ['create','cancel','redeem']) assert.equal((await postCode(site,action,pair)).status,401);
    assert.equal((await request(site,'/v1/codes/create',{method:'POST',headers:{'Content-Type':'application/json',Authorization:'Bearer private'},data:JSON.stringify(pair)})).status,200);
  });
  it('公开站点两个长度均只允许一次并发兑换', async () => {
    const site = await start();
    for (const temporary of [false, true]) {
      const data = { ...pair, temporary };
      const created = await postCode(site, 'create', data);
      assert.equal(created.status, 200);
      const { code } = created.body;
      assert.deepEqual(created.body, { code });
      assert.match(code, temporary ? /^[0-9]{9}$/ : /^[0-9]{8}$/);
      const results = await Promise.all(Array.from({ length: 3 }, () => postCode(site, 'redeem', { code })));
      assert.deepEqual(results.map(r => r.status).sort(), [200, 404, 404]);
      assert.deepEqual(results.find(r => r.status === 200).body, data);
    }
    assert.deepEqual(site.calls, []);
  });
  it('撤销须匹配票据，撤销后不能再用', async () => {
    const site = await start();
    const { code } = (await postCode(site, 'create', pair)).body;
    assert.equal((await postCode(site, 'cancel', { code, ticket: pair.pin })).status, 404);
    assert.equal((await postCode(site, 'cancel', { code })).status, 400);
    assert.deepEqual(await postCode(site, 'cancel', { code, ticket: pair.ticket }), { status: 200, body: { ok: true } });
    assert.equal((await postCode(site, 'redeem', { code })).status, 404);
  });
  it('拒绝非法输入，错误不回显凭据', async () => {
    const site = await start();
    for (const body of [{ ...pair, ticket: pair.ticket.toUpperCase() }, { ...pair, pin: '0' },
      { ...pair, temporary: 1 }, { ...pair, extra: true }, 'x'.repeat(1024)]) {
      assert.deepEqual(await postCode(site, 'create', body), { status: 400, body: { error: 'invalid_request' } });
    }
    for (const code of [12345678, '1234567', '12345678a']) {
      assert.equal((await postCode(site, 'redeem', { code })).status, 400);
    }
    assert.equal((await request(site, '/v1/codes/create')).status, 405);
  });
  it('三个接口共享 IP 限额，限流不可用时拒绝请求', async () => {
    const site = await start();
    for (let i = 0; i < 10; i++) assert.equal((await postCode(site, 'redeem', {})).status, 400);
    assert.equal((await postCode(site, 'create', pair)).status, 429);
    assert.equal((await postCode(await start({}, false), 'cancel', {})).status, 503);
  });
});

function requestWithHeaders(site, path, { method = "GET", headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const call = https.request(`${site.origin}${path}`, { method, headers, rejectUnauthorized: false }, (response) => {
      const chunks = [];
      response.on("data", (chunk) => chunks.push(chunk));
      response.on("end", () => {
        const raw = Buffer.concat(chunks).toString("utf8");
        resolve({
          status: response.statusCode,
          cacheControl: response.headers["cache-control"],
          body: raw ? JSON.parse(raw) : null,
        });
      });
    });
    call.on("error", reject);
    call.end();
  });
}

describe("更新源代理", () => {
  it("GET /update-feed.json 公开反代 JSON 数组并缓存 60 秒", async () => {
    const sample = [{ tag_name: "MF0.1.1-B", external_only: true }];
    const site = await start({ ROOM_TOKEN: "private" }, true, () =>
      Response.json(sample, { status: 200 }),
    );
    const res = await requestWithHeaders(site, "/update-feed.json");
    assert.equal(res.status, 200);
    assert.equal(res.cacheControl, "public, max-age=60");
    assert.deepEqual(res.body, sample);
    assert.equal(
      site.calls[0].url,
      "https://raw.githubusercontent.com/MoMent-NT/open-remote/master/.github/update-feed.json",
    );
    assert.equal((await requestWithHeaders(site, "/update-feed.json", { method: "POST" })).status, 405);
  });

  it("上游异常或返回非数组时返回 502 且禁止缓存", async () => {
    const errSite = await start({}, true, () => new Response("nope", { status: 503 }));
    const errRes = await requestWithHeaders(errSite, "/update-feed.json");
    assert.equal(errRes.status, 502);
    assert.equal(errRes.cacheControl, "no-store");
    assert.deepEqual(errRes.body, { error: "update_feed_unavailable" });

    const objSite = await start({}, true, () => Response.json({ tag_name: "bad" }, { status: 200 }));
    const objRes = await requestWithHeaders(objSite, "/update-feed.json");
    assert.equal(objRes.status, 502);
    assert.equal(objRes.cacheControl, "no-store");
  });

  it("触发 REQUEST_LIMIT 时返回 429", async () => {
    const site = await start({}, async () => ({ success: false }), () => Response.json([]));
    const res = await requestWithHeaders(site, "/update-feed.json");
    assert.equal(res.status, 429);
    assert.deepEqual(res.body, { error: "rate_limited" });
  });
});
