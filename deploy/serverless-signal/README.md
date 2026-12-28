# openremote-blind-signal

OpenRemote 的跨网配对信令服务。Worker 下发 STUN/TURN 配置，SignalRoom 转发二进制信令，CodeStore 暂存一次性邀请。房间随连接结束而消失。

## 端点

请求带 Origin 头或未使用 HTTPS 一律返回 403。带查询串返回 400。未知路径返回 404，方法不对返回 405。

### 公开短码

三个端点都使用 POST，默认公开。私有站点沿用 ROOM_TOKEN。请求体为最多 1024 字节的 application/json 对象，仅接受表中字段。ticket 和 pin 各为 64 个小写十六进制字符。code 为数字字符串，须保留前导零。

| 路径 | 请求 | 成功响应 |
| --- | --- | --- |
| /v1/codes/create | {ticket,pin,temporary} | {code}，布尔值 false 创建 8 位绑定码，有效 5 分钟，true 创建 9 位临时码，有效 10 分钟 |
| /v1/codes/redeem | {code} | {ticket,pin,temporary}，原子取出并删除 |
| /v1/codes/cancel | {code,ticket} | {"ok":true}，票据匹配才删除 |

格式错误返回 400。过期、已使用、已撤销、不存在或撤销票据不匹配统一返回 404。三个接口共用 CODE_LIMIT，每节点每 IP 每分钟 10 次，含无效请求。超限返回 429，限流或存储不可用返回 503。响应禁止缓存。不要记录请求体、响应体或将凭据放入 URL。拿到短码的人都能兑换，双方仍须核对设备上的核对码。

迁移 v2 新增 SQLite Durable Object CodeStore。所有短码由同一个实例管理，兑换与撤销按服务端时间检查有效期，定时闹钟删除到期行并安排下一次清理。短码及票据在有效期间以明文存储，逻辑删除不保证底层备份立即擦除。

### GET /update-feed.json

反代本仓库 `master/.github/update-feed.json`（只读 JSON 数组，公开访问，不校验 `ROOM_TOKEN`，共用 `REQUEST_LIMIT`）。上游响应与客户端响应均缓存 **60 秒**（`Cache-Control: public, max-age=60`），用于国内直连客户端快速检查更新。上游失败或格式非法返回 502 `{"error":"update_feed_unavailable"}`（禁止缓存）。

### GET /v1/bootstrap

返回 STUN 配置和当前是否提供中继：

```json
{"version":1,"iceServers":[{"urls":["stun:stun.cloudflare.com:3478"]}],"turnAvailable":false}
```

`turnAvailable` 只表示中继密钥通过了配置检查。即使为 `true`，签发仍需通过鉴权和两次限速检查。

### POST /v1/turn

需要 `Authorization: Bearer <BOOTSTRAP_TOKEN>`。成功返回短期中继凭据：

```json
{"iceServers":[{"urls":["turn:turn.cloudflare.com:3478?transport=udp"],"username":"…","credential":"…"}]}
```

Worker 先按 IP 限速。通过后，中继密钥缺失或配置无效时返回 404 `{"error":"turn_disabled"}`，请求令牌缺失或错误时返回 401。鉴权通过后再检查节点内共享的签发限额。任一限速检查不可用时返回 503，超限时返回 429，均不调用上游。

检查全部通过后，Worker 向 Cloudflare Realtime TURN 接口申请一小时有效期的凭据，只保留允许的 Cloudflare `turn:` 和 `turns:` 地址。上游失败或没有可用条目时返回 502。

### GET /v1/room/<64 位小写十六进制>

WebSocket 房间，最多两人，第三人加入返回 429 `{"error":"room_full"}`。双方到齐时，两边各收到一条 JSON 文本 `{"type":"peer_ready"}`。之后只转发二进制消息，单条不超过 96KiB。发送文本帧或超限消息的一方会被关闭；任一侧离开或被关闭时，房间内另一侧先收到一条 JSON 文本 `{"type":"peer_left"}`，随后连接被关闭。

## 环境变量

| 变量 | 用途 | 客户端对应 |
| --- | --- | --- |
| `ROOM_TOKEN` | 可选。设置后短码接口、房间和 `/v1/bootstrap` 都要带 `Authorization: Bearer <ROOM_TOKEN>`；不设置则不需要令牌 | `OPENREMOTE_BLIND_ROOM_TOKEN` |
| `BOOTSTRAP_TOKEN` | 保护 `/v1/turn` | `OPENREMOTE_BLIND_TOKEN` |
| `TURN_KEY_ID` | Worker 调 Cloudflare Realtime TURN 接口时用的密钥 ID，客户端不接触 | 无 |
| `TURN_API_TOKEN` | Worker 调 Cloudflare Realtime TURN 接口时用的 API 令牌，客户端不接触 | 无 |

`BOOTSTRAP_TOKEN` 必须高熵：43 到 128 位，字符限定 `A-Za-z0-9_-`，至少 12 种不同字符，不能是同一段重复拼成，并且不能与 `ROOM_TOKEN`、`TURN_API_TOKEN`、`TURN_KEY_ID` 相同。不满足时禁用 TURN。

客户端只有在环境变量 `OPENREMOTE_BLIND_ORIGIN` 与界面上填的站点地址一致时，才会发送 `OPENREMOTE_BLIND_ROOM_TOKEN` 和 `OPENREMOTE_BLIND_TOKEN`。

## 限速

[Cloudflare Rate Limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/) 在每个 Cloudflare 节点独立计数。计数异步更新，实际请求数可能短暂超过阈值。即使使用相同的 `issued` 键，也无法保证跨节点的全局上限。

| 绑定 | 单个节点内的统计范围 | 阈值 |
| --- | --- | --- |
| `REQUEST_LIMIT` | 房间连接请求与 `/v1/bootstrap` 按客户端 IP 共用计数 | 每 60 秒 120 次 |
| `TURN_LIMIT` | `/v1/turn` 鉴权前按客户端 IP 计数 | 每 60 秒 10 次 |
| `TURN_LIMIT` | 鉴权通过后的签发尝试，所有 IP 共用 `issued` 键 | 每 60 秒 10 次 |

超过限额返回 429 `{"error":"rate_limited"}`，带 `Retry-After: 60`。

`REQUEST_LIMIT` 可选，缺失或调用抛错时，房间与 `/v1/bootstrap` 继续执行原有鉴权和请求检查。`TURN_LIMIT` 是签发凭据的必要条件。绑定缺失、方法不可用、调用抛错或返回结果无效时，`/v1/turn` 返回 503 `{"error":"turn_rate_limit_unavailable"}`，不会申请凭据。

## 部署

需要 Node 24 及以上。

**自建前请先检查域名。** `wrangler.toml` 顶部的 `routes` 已配置自定义域名 `openremote.m2nt.xyz`，无需重复添加。其他部署者请把现有 `pattern` 改成自己管理的域名，客户端填写对应的 HTTPS 地址。不要直接沿用仓库中的域名。当前配置已关闭 `workers_dev` 和 `preview_urls`，移除该路由后需另行配置访问入口。

```powershell
npm ci
npm run typecheck
npm test
npm run dry-run
npm run deploy
```

密钥用 `wrangler secret put` 设置，不要写进 `wrangler.toml`，也不要提交到仓库：

```powershell
wrangler secret put ROOM_TOKEN
wrangler secret put BOOTSTRAP_TOKEN
wrangler secret put TURN_KEY_ID
wrangler secret put TURN_API_TOKEN
```

## 本地联调

```powershell
npm run dev
```

脚本内容是 `wrangler dev --local --ip 127.0.0.1 --local-protocol https`。本机 Node 低于 24 时，可以用仓库内的 `.build/worker-tools/node_modules/node/bin/node.exe`。

## 费用与额度

- [Workers](https://developers.cloudflare.com/workers/platform/pricing/) 按入站请求计数。每次 WebSocket 建连的初始 `Upgrade` 计一次请求，后续消息不计入 Workers 请求数。Free 账户的[每日请求额度](https://developers.cloudflare.com/workers/platform/limits/#daily-requests)为 10 万次，UTC 零点重置。超额时，配置为 fail closed 的路由返回 Error 1027。
- [Durable Objects](https://developers.cloudflare.com/durable-objects/platform/pricing/#compute-billing) 单独计量，Free 套餐每天有 10 万次请求和 13,000 GB-s 时长额度。每次房间建连计一次请求，入站 WebSocket 消息仅在计算请求费用时按 20∶1 折算。出站消息和入站协议级 Ping 免费。房间空闲且满足休眠条件时不计时长。
- [Realtime TURN](https://developers.cloudflare.com/realtime/turn/faq/) 按 Cloudflare 发往 TURN 客户端的流量计费。TURN 与 SFU [每月共享 1,000 GB 免费额度](https://developers.cloudflare.com/realtime/sfu/platform/pricing/)，超出后每 GB 0.05 美元。默认只配 STUN。

## 未验证项

- `[[ratelimits]]` 在 Free 套餐是否可用，没有验证。
- `compatibility_date` 与 TURN 接口字段，以部署当天的官方文档为准。
