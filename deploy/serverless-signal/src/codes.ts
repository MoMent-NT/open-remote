// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.
import { DurableObject } from "cloudflare:workers";
import type { Env } from "./index";

type Pair = { ticket: string; pin: string; temporary: boolean };
type Input = { action: "create"; data: Pair } | { action: "redeem" | "cancel"; code: string; ticket?: string };
const hex = (value: unknown): value is string => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);

export async function parseCodeRequest(request: Request, action: string): Promise<Input | null> {
  if (request.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase() !== "application/json") return null;
  const reader = request.body?.getReader();
  if (!reader) return null;
  try {
    const bytes = new Uint8Array(1024);
    let size = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > bytes.length) {
        await reader.cancel();
        return null;
      }
      bytes.set(value, size - value.length);
    }
    const body = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, size)));
    if (!body || typeof body !== "object" || Array.isArray(body)) return null;
    const { ticket, pin, temporary, code } = body;
    const count = Object.keys(body).length;
    if (action === "create" && count === 3 && hex(ticket) && hex(pin) && typeof temporary === "boolean") {
      return { action, data: { ticket, pin, temporary } };
    }
    if (typeof code !== "string" || !/^[0-9]{8,9}$/.test(code)) return null;
    if (action === "redeem" && count === 1) return { action, code };
    if (action === "cancel" && count === 2 && hex(ticket)) return { action, code, ticket };
  } catch {
    return null;
  }
  return null;
}

function randomCode(length: number): string {
  const range = 10 ** length;
  const ceiling = Math.floor(2 ** 32 / range) * range;
  let n: number;
  do {
    n = crypto.getRandomValues(new Uint32Array(1))[0];
  } while (n >= ceiling);
  return String(n % range).padStart(length, "0");
}

export class CodeStore extends DurableObject<Env> {
  private readonly sql = this.ctx.storage.sql;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql.exec('CREATE TABLE IF NOT EXISTS codes (code TEXT PRIMARY KEY, ticket TEXT NOT NULL, pin TEXT NOT NULL, temporary INTEGER NOT NULL, expires INTEGER NOT NULL)');
    this.sql.exec('CREATE INDEX IF NOT EXISTS codes_expiry ON codes(expires)');
  }

  async create({ ticket, pin, temporary }: Pair): Promise<string> {
    return this.ctx.blockConcurrencyWhile(async () => {
      const expires = Date.now() + (temporary ? 600_000 : 300_000);
      const alarm = await this.ctx.storage.getAlarm();
      if (alarm === null || alarm > expires) await this.ctx.storage.setAlarm(expires);
      for (let i = 0; i < 8; i++) {
        const code = randomCode(temporary ? 9 : 8);
        if (this.sql.exec('INSERT OR IGNORE INTO codes VALUES (?, ?, ?, ?, ?)',
          code, ticket, pin, Number(temporary), expires).rowsWritten) return code;
      }
      throw new Error("codes_unavailable");
    });
  }

  async consume(code: string, ticket?: string) {
    if (ticket !== undefined) {
      return this.sql.exec('DELETE FROM codes WHERE code = ? AND ticket = ? AND expires > ?',
        code, ticket, Date.now()).rowsWritten ? { ok: true } : null;
    }
    const [row] = this.sql.exec('DELETE FROM codes WHERE code = ? AND expires > ? RETURNING ticket, pin, temporary',
      code, Date.now()).toArray();
    return row ? { ticket: row.ticket, pin: row.pin, temporary: Boolean(row.temporary) } : null;
  }

  async alarm() {
    this.sql.exec('DELETE FROM codes WHERE expires <= ?', Date.now());
    const next = this.sql.exec('SELECT MIN(expires) AS expiry FROM codes').one().expiry;
    if (typeof next === "number") await this.ctx.storage.setAlarm(next);
  }
}
