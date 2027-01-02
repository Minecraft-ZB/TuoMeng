// Temporary operator-only, RAM-only audio diagnostics. No SDK, file uploads,
// account DB mount, public listener or dependency on the media forwarding path.
import http from 'node:http';
import { randomBytes, createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const page = readFileSync(new URL('./listen.html', import.meta.url), 'utf8');
const route = '/api/v1/monitor/echo';
const windowMs = 1200_000;
const nonce = () => randomBytes(12).toString('hex');
const digest = (s) => createHash('sha256').update(s).digest('hex');
function check(condition, status = 400) {
  if (!condition) throw status;
}
const int = (x, min, max) => Number.isSafeInteger(x) && x >= min && x <= max;
function decode(text, len) {
  check(typeof text === 'string' && text.length === 4 * Math.ceil(len / 3));
  const bytes = Buffer.from(text, 'base64');
  check(bytes.length === len && bytes.toString('base64') === text);
  return bytes;
}

export class Trace {
  blocks = [];
  paused = false;
  session = null;
  erase() {
    this.session = null;
    for (const row of this.blocks) row.bytes.fill(0);
    this.blocks.length = 0;
  }
  expire(now) {
    if (this.session && now - this.session.last >= 12_000) this.session = null;
    // Wall clocks may be corrected between two packets.
    for (let i = this.blocks.length - 1; i >= 0; --i) {
      if (this.blocks[i].expires <= now) this.blocks.splice(i, 1)[0].bytes.fill(0);
    }
  }
  write(body, who, now) {
    this.expire(now);
    check(!this.paused, 409);
    if (body.op === 'start') {
      check(Object.keys(body).length === 1);
      const id = nonce();
      this.session = { id, who, last: now, seq: 0 };
      return { id, now };
    }
    const session = this.session;
    check(session && session.id === body.id && session.who === who, 409);
    if (body.op === 'stop') {
      this.session = null;
      return { ok: true };
    }
    check(body.op === 'chunk' && Object.keys(body).length === 12);
    const { seq, capture, render, at, members, gain, margin, delay } = body;
    check(
      int(seq, session.seq + 1, 2147483647) &&
        int(capture, 0, Number.MAX_SAFE_INTEGER) &&
        int(render, 0, Number.MAX_SAFE_INTEGER) &&
        int(members, 1, 10000) &&
        int(gain, 0, 200) &&
        [8, 20].includes(margin) &&
        int(delay, -1, 5000) &&
        int(at, now - 120000, now + 120000),
    );
    const flags = decode(body.flags, 100);
    check(flags.every((x) => x <= 31));
    const bytes = decode(body.audio, 24000);
    // Diagnostic events use client wall time. Keep that intact for matching,
    // but use the receiver's clock for expiry, independent of OS clock drift.
    const expires = now + windowMs;
    const info = {
      id: nonce(),
      run: session.id,
      seq,
      at,
      receivedAt: now,
      capture,
      render,
      gain,
      margin,
      delay,
      members,
      expires,
      empty: flags.filter((x) => !(x & 1)).length,
      partial: flags.filter((x) => (x & 3) === 1).length,
      sound: flags.filter((x) => x & 4).length,
      adjusted: flags.filter((x) => x & 8).length,
      repairs: flags.filter((x) => x & 16).length,
    };
    // Hard memory ceiling even if clocks are skewed or clients reconnect.
    while (this.blocks.length >= 1200) this.blocks.shift().bytes.fill(0);
    this.blocks.push({ info, bytes, expires, who });
    session.last = now;
    session.seq = seq;
    return { ok: true };
  }
  list(now, events = []) {
    this.expire(now);
    const Windows = new Map();
    for (const event of events) {
      if (event.platform !== 'windows' || !event.user || !Number.isSafeInteger(event.at)) continue;
      const kind = event.kind;
      if (
        ![
          'voice.join',
          'voice.leave',
          'voice.reconnect',
          'voice.gap',
          'voice.disconnect',
          'audio.issue',
          'audio.state',
          'voice.state',
          'network.route',
        ].includes(kind)
      )
        continue;
      const bucket = event.user + ':' + Math.floor(event.at / 1000);
      const list = Windows.get(bucket) || [];
      list.push({ kind, at: event.at, muted: event.data?.muted });
      Windows.set(bucket, list);
    }
    return {
      now,
      paused: this.paused,
      live: !!this.session?.seq,
      blocks: this.blocks
        .filter((r) => r.expires > now)
        .map((r) => {
          const key = String(r.who).slice(0, 10) + ':';
          const sec = Math.floor(r.info.at / 1000);
          const matching = [
            ...(Windows.get(key + sec) || []),
            ...(Windows.get(key + (sec + 1)) || []),
          ].filter((e) => e.at >= r.info.at && e.at < r.info.at + 1000);
          return { ...r.info, events: matching };
        }),
    };
  }
  play(ids, now) {
    this.expire(now);
    check(Array.isArray(ids) && ids.length > 0 && ids.length <= 30 && new Set(ids).size === ids.length);
    const index = new Map(this.blocks.map((row) => [row.info.id, row]));
    const rows = ids.map((id) => index.get(id));
    check(
      rows.every((r) => r && r.expires > now),
      410,
    );
    return Buffer.concat(rows.map((r) => r.bytes));
  }
}

async function read(req) {
  check(req.headers['content-type']?.split(';')[0] === 'application/json', 415);
  check(int(Number(req.headers['content-length']), 2, 34000), 413);
  const chunks = [];
  let count = 0;
  for await (const b of req) {
    check((count += b.length) <= 34000, 413);
    chunks.push(b);
  }
  const obj = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  check(obj && typeof obj === 'object' && !Array.isArray(obj));
  return obj;
}

export function serve(api, clock = Date.now) {
  const trace = new Trace();
  const timer = setInterval(() => trace.expire(clock()), 500);
  timer.unref();
  async function permitted(auth, writer) {
    check(typeof auth === 'string' && /^Bearer [\w.~-]{15,512}$/.test(auth), 401);
    const reply = await fetch(api + (writer ? '/api/v1/spaces' : '/api/v1/monitor/data?minutes=60'), {
      headers: { authorization: auth },
      redirect: 'error',
      signal: AbortSignal.timeout(3500),
    });
    if (!reply.ok) {
      await reply.body?.cancel();
      throw 403;
    }
    const value = await reply.json();
    check(
      writer ? value.monitor === true && typeof value.user?.id === 'string' : Array.isArray(value.events),
      403,
    );
    return value;
  }
  let inflight = 0,
    period = 0,
    calls = 0;
  const server = http.createServer({ requestTimeout: 8000, headersTimeout: 7000 }, async (req, res) => {
    res.setHeader('Cache-Control', 'no-store, private, max-age=0');
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
    res.setHeader('Content-Type', 'application/json');
    ++inflight;
    try {
      if (req.method === 'GET' && req.url === route) {
        const key = nonce();
        res.setHeader(
          'Content-Security-Policy',
          "default-src 'none'; connect-src 'self'; style-src 'nonce-" +
            key +
            "'; script-src 'nonce-" +
            key +
            "'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        );
        res.setHeader('Content-Type', 'text/html; charset=utf-8');
        return res.end(page.replaceAll('@@NONCE@@', key));
      }
      check(req.method === 'POST' && (req.url === route + '/write' || req.url === route + '/read'), 404);
      check(!req.headers['sec-fetch-site'] || req.headers['sec-fetch-site'] === 'same-origin', 403);
      const auth = req.headers.authorization;
      check(auth, 401);
      const second = Math.floor(clock() / 1000);
      if (period !== second) {
        period = second;
        calls = 0;
      }
      check(inflight <= 6 && ++calls <= 10, 429);
      const write = req.url === route + '/write';
      const body = await read(req);
      const who = await permitted(auth, write);
      const now = clock();
      if (write) return res.end(JSON.stringify(trace.write(body, digest(who.user.id), now)));
      switch (body.op) {
        case 'list':
          return res.end(JSON.stringify(trace.list(now, who.events)));
        case 'play': {
          const bytes = trace.play(body.ids, now);
          res.setHeader('Content-Type', 'application/octet-stream');
          return res.end(bytes);
        }
        case 'erase':
          trace.erase();
          break;
        case 'pause':
          trace.paused = true;
          trace.session = null;
          break;
        case 'resume':
          trace.paused = false;
          break;
        default:
          throw 400;
      }
      return res.end('{"ok":true}');
    } catch (error) {
      res.statusCode = typeof error === 'number' ? error : error instanceof SyntaxError ? 400 : 503;
      res.end('{}');
    } finally {
      --inflight;
    }
  });
  server.on('close', () => {
    clearInterval(timer);
    trace.erase();
  });
  return server;
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  serve('http://127.0.0.1:8780').listen(8782, '127.0.0.1');
}
