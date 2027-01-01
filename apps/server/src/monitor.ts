import type http from 'node:http';
import { randomBytes } from 'node:crypto';
import { cpus, freemem, totalmem } from 'node:os';
import { existsSync, lstatSync, readFileSync, statfsSync } from 'node:fs';
import type { ServerConfig } from './config.js';
import { readEvents, type DiagnosticEvent, type Values } from './diagnostic-events.js';
import { Errors } from './errors.js';
import { extractBearerToken, readJsonBody, sendJson } from './http-utils.js';
import type { LiveKitGateway } from './livekit.js';
import { monitorFile } from './monitor-access.js';
import { monitorPage } from './monitor-page.js';
import { MonitorQueries } from './monitor-query.js';
import { MonitorStore, type Sample } from './monitor-store.js';
import type { RoomService } from './room-service.js';
import { SlidingWindowRateLimiter } from './security.js';

const operations = new Set(
  (
    'auth options start poll local recover logout device renew recovery profile avatar clear spaces join voice rotate leave channels ' +
    'members settings delete messages files transfers rooms sessions state lock invite revoke kick mute updates manifest downloads healthz'
  ).split(' '),
);
const observer = '/run/tuomeng-observer';
const megabyte = 1024 ** 2;
const number = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : null);
function cpuTimes() {
  let idle = 0,
    total = 0;
  for (const cpu of cpus()) {
    idle += cpu.times.idle;
    total += Object.values(cpu.times).reduce((a, b) => a + b, 0);
  }
  return { idle, total };
}
function enforce(limiter: SlidingWindowRateLimiter, key: string) {
  const r = limiter.checkAndConsume(key);
  if (!r.allowed) throw Errors.rateLimited(r.retryAfterSeconds);
}

export function mediaEvents(input: unknown, now: number): DiagnosticEvent[] {
  if (!Array.isArray(input)) return [];
  const result: DiagnosticEvent[] = [];
  for (const r of input.slice(-100)) {
    if (
      !r ||
      !Number.isSafeInteger(r.at) ||
      r.at < now - 86400000 ||
      r.at > now + 60000 ||
      !['media.gap', 'media.disconnect', 'media.warning'].includes(r.kind) ||
      typeof r.key !== 'string' ||
      !/^[a-f0-9]{16,64}$/.test(r.key)
    )
      continue;
    const data: Values = {};
    for (const k of ['room', 'participant', 'track']) {
      if (/^[a-f0-9]{10}$/.test(r.data?.[k])) data[k] = r.data[k];
    }
    for (const k of ['gapSN', 'durationMs']) if (number(r.data?.[k]) !== null) data[k] = r.data[k];
    if (typeof r.data?.code === 'string' && /^[a-z_.-]{1,40}$/.test(r.data.code)) data.code = r.data.code;
    result.push({
      source: 'media',
      at: r.at,
      kind: r.kind,
      level: r.level === 'error' ? 'error' : 'warn',
      unique: 'media-' + r.key,
      data,
    });
  }
  return result;
}

export class Monitor {
  private readonly store: MonitorStore;
  private readonly queries: MonitorQueries;
  private readonly uploads = new SlidingWindowRateLimiter(60000, 20);
  private readonly sessions = new SlidingWindowRateLimiter(60000, 25);
  private readonly tags = new WeakMap<http.IncomingMessage, Values>();
  private readonly lagTimer: NodeJS.Timeout;
  private readonly probeTimer: NodeJS.Timeout;
  private current: Sample;
  private cpu = cpuTimes();
  private closed = false;
  private busy = false;
  private count = 0;
  private failures = 0;
  private lag = 0;
  private slow = 0;
  private lastClean = 0;
  private observerState?: boolean;
  private complainedAt = 0;
  private lastKeys = new Set<string>();
  private lastAlarm = 0;

  constructor(
    private config: ServerConfig,
    private rooms: RoomService,
    private livekit: LiveKitGateway,
  ) {
    const file = monitorFile(config.identityDb);
    try {
      this.store = new MonitorStore(file);
    } catch {
      console.error('[monitor] persistent store unavailable, using memory');
      this.store = new MonitorStore(':memory:');
    }
    this.queries = new MonitorQueries(this.store.db);
    const metrics = rooms.getMetricsSnapshot();
    this.current = {
      at: Date.now(),
      apiOk: true,
      mediaOk: null,
      seats: metrics.concurrentOnlineMembers,
      rooms: metrics.activeRooms,
      mediaSeats: null,
      lagMs: 0,
      cpuPct: null,
      ramPct: null,
      memoryMB: process.memoryUsage.rss() / megabyte,
      diskFreeGB: null,
      inKbps: null,
      outKbps: null,
      rssPct: null,
      apiRequests: 0,
      apiErrors: 0,
      slowMs: 0,
    };
    this.add('server.start', 'info', { seats: this.current.seats });
    let last = performance.now();
    this.lagTimer = setInterval(() => {
      const next = performance.now();
      this.lag = Math.max(this.lag, Math.round(next - last - 1000));
      last = next;
    }, 1000).unref();
    this.probeTimer = setInterval(() => void this.probe(), 10000).unref();
    if (file !== ':memory:') void this.probe();
  }

  private warn() {
    if (Date.now() - this.complainedAt > 60000) {
      this.complainedAt = Date.now();
      console.error('[monitor] telemetry unavailable');
    }
  }
  private add(kind: string, level: DiagnosticEvent['level'], data: Values, user?: string) {
    if (this.closed) return;
    try {
      this.store.put([{ source: 'server', kind, level, at: Date.now(), data, user }]);
    } catch {
      this.warn();
    }
  }

  private host(s: Sample) {
    const times = cpuTimes();
    const delta = times.total - this.cpu.total;
    if (delta > 0) s.cpuPct = 100 * (1 - (times.idle - this.cpu.idle) / delta);
    this.cpu = times;
    s.ramPct = 100 * (1 - freemem() / totalmem());
    const path = this.store.db.location();
    if (path) {
      const disk = statfsSync(path);
      s.diskFreeGB = (disk.bavail * disk.bsize) / 1024 ** 3;
    }
    const max = '/sys/fs/cgroup/memory.max';
    if (existsSync(max)) {
      const cap = Number(readFileSync(max, 'utf8'));
      if (cap > 0) s.rssPct = (s.memoryMB * megabyte * 100) / cap;
    }
    if (!existsSync(observer)) return;
    let ok = false;
    try {
      const path = observer + '/latest.json';
      const info = lstatSync(path);
      if (!info.isFile() || info.size > 131072) throw new Error();
      const raw = JSON.parse(readFileSync(path, 'utf8'));
      if (Number.isSafeInteger(raw.at) && Math.abs(raw.at - s.at) < 30000) {
        ok = raw.mediaOk === true;
        s.cpuPct = number(raw.cpuPct) ?? s.cpuPct;
        s.ramPct = number(raw.ramPct) ?? s.ramPct;
        s.inKbps = number(raw.inKbps);
        s.outKbps = number(raw.outKbps);
        const events = mediaEvents(raw.events, s.at);
        const fresh = events.filter((e) => !this.lastKeys.has(e.unique!));
        if (fresh.length) this.store.put(fresh);
        this.lastKeys = new Set(events.map((e) => e.unique!));
      }
    } catch {
      this.warn();
    }
    if (this.observerState !== ok)
      this.add('server.health', ok ? 'info' : 'error', { code: ok ? 'observer_ok' : 'observer_stale' });
    this.observerState = ok;
  }

  private async probe() {
    if (this.busy || this.closed) return;
    this.busy = true;
    try {
      let mediaSeats = null,
        mediaOk = false;
      try {
        if (this.livekit.connectedSeats) {
          mediaSeats = await this.livekit.connectedSeats();
          mediaOk = true;
        } else mediaOk = await this.livekit.isReady();
      } catch {
        mediaOk = false;
      }
      if (this.closed) return;
      const metrics = this.rooms.getMetricsSnapshot();
      const sample: Sample = {
        at: Date.now(),
        apiOk: true,
        mediaOk,
        mediaSeats,
        seats: metrics.concurrentOnlineMembers,
        rooms: metrics.activeRooms,
        lagMs: this.lag,
        cpuPct: null,
        ramPct: null,
        memoryMB: process.memoryUsage.rss() / megabyte,
        diskFreeGB: null,
        inKbps: null,
        outKbps: null,
        rssPct: null,
        apiRequests: this.count,
        apiErrors: this.failures,
        slowMs: this.slow,
      };
      this.count = this.failures = this.lag = this.slow = 0;
      try {
        this.host(sample);
      } catch {
        this.warn();
      }
      if (mediaOk !== this.current.mediaOk)
        this.add('server.health', mediaOk ? 'info' : 'error', { code: mediaOk ? 'media_ok' : 'media_down' });
      if (
        sample.at - this.lastAlarm > 60000 &&
        (sample.lagMs > 500 ||
          sample.apiErrors >= 5 ||
          (sample.diskFreeGB ?? 2) < 1 ||
          (sample.rssPct ?? 0) > 90)
      ) {
        this.add('server.health', 'error', { ...sample, code: 'pressure' } as Values);
        this.lastAlarm = sample.at;
      }
      this.current = sample;
      this.store.sample(sample);
      if (sample.at - this.lastClean > 60000) {
        this.store.trim();
        this.lastClean = sample.at;
      }
    } catch {
      this.warn();
    } finally {
      this.busy = false;
    }
  }

  tag(req: http.IncomingMessage, data: Values) {
    this.tags.set(req, { ...this.tags.get(req), ...data });
  }
  record(req: http.IncomingMessage, res: http.ServerResponse, start: number) {
    const path = (req.url ?? '').split('?')[0] ?? '';
    if (this.closed || path.startsWith('/api/v1/monitor') || path === '/api/v1/diagnostics') return;
    const parts = path
      .split('/')
      .filter((x) => operations.has(x))
      .slice(0, 4);
    const operation = parts.join('.') || 'unknown';
    const durationMs = Date.now() - start;
    const status = res.writableFinished ? res.statusCode : 499;
    const method = req.method ?? 'GET';
    if (this.config.logRequests) console.log('[tuomeng-server]', method, operation, status, durationMs);
    this.count++;
    if (status >= 400) this.failures++;
    this.slow = Math.max(this.slow, durationMs);
    const { user, ...details } = this.tags.get(req) ?? {};
    const kind = details.missing
      ? 'voice.disconnect'
      : operation === 'spaces.voice'
        ? 'voice.join'
        : operation === 'sessions.renew'
          ? 'voice.renew'
          : operation === 'rooms.leave'
            ? 'voice.leave'
            : 'api.request';
    if (status < 400 && method === 'GET' && kind === 'api.request' && durationMs < 500) return;
    const trace = req.headers['x-tm-trace'];
    if (typeof trace === 'string' && /^[a-f0-9]{16}$/.test(trace)) details.trace = trace;
    this.add(
      kind,
      status >= 500 ? 'error' : status >= 400 || details.missing || durationMs >= 500 ? 'warn' : 'info',
      { ...details, status, operation, method, durationMs },
      typeof user === 'string' ? user : undefined,
    );
  }
  allowed(id: string) {
    try {
      return this.store.access.allowed(id);
    } catch {
      this.warn();
      return false;
    }
  }
  async ingest(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    path: string,
    actor: string,
    check: () => string,
  ) {
    if (path === '/monitor/code') {
      enforce(this.sessions, actor);
      return sendJson(res, 200, { code: this.store.access.issue(actor) });
    }
    enforce(this.uploads, actor);
    const batch = readEvents(await readJsonBody(req, 96 * 1024), actor);
    if (check() !== actor) throw Errors.unauthorized();
    const accepted = this.store.ingestClient(batch);
    sendJson(res, 200, { ok: true, accepted, monitor: this.allowed(actor) });
  }
  async handle(req: http.IncomingMessage, res: http.ServerResponse, url: URL, path: string, ip: string) {
    const { access } = this.store;
    if (req.method === 'GET' && path === '/monitor') {
      const nonce = randomBytes(18).toString('base64');
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
        'Content-Security-Policy':
          "default-src 'none'; style-src 'nonce-" +
          nonce +
          "'; script-src 'nonce-" +
          nonce +
          "'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
      });
      res.end(monitorPage().replace(/<(script|style)>/g, (_, tag) => '<' + tag + ' nonce="' + nonce + '">'));
      return;
    }
    if (req.method === 'POST' && path === '/monitor/session') {
      enforce(this.sessions, ip);
      return sendJson(res, 200, access.exchange((await readJsonBody(req, 2048)).code));
    }
    const token = extractBearerToken(req);
    const logout = req.method === 'POST' && path === '/monitor/logout';
    access.verify(token, logout);
    if (logout) return sendJson(res, 200, { ok: true });
    if (req.method === 'GET' && path === '/monitor/data') {
      const result = await this.queries.load(url.search, this.current);
      access.verify(token);
      return sendJson(res, 200, result);
    }
    throw Errors.invalidInput('未知的监控请求');
  }
  close() {
    clearInterval(this.lagTimer);
    clearInterval(this.probeTimer);
    this.add('server.stop', 'info', {});
    this.closed = true;
    this.queries.close();
    this.store.close();
  }
}
