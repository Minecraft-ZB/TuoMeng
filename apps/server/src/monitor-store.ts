import { DatabaseSync } from 'node:sqlite';
import { statfsSync } from 'node:fs';
import { critical, day, type DiagnosticEvent } from './diagnostic-events.js';
import { MonitorAccess } from './monitor-access.js';

export interface Sample {
  at: number;
  apiOk: boolean;
  mediaOk: boolean | null;
  seats: number;
  rooms: number;
  mediaSeats: number | null;
  lagMs: number;
  cpuPct: number | null;
  ramPct: number | null;
  memoryMB: number;
  diskFreeGB: number | null;
  inKbps: number | null;
  outKbps: number | null;
  rssPct: number | null;
  apiRequests: number;
  apiErrors: number;
  slowMs: number;
}

export class MonitorStore {
  readonly db: DatabaseSync;
  readonly access: MonitorAccess;
  private readonly insert;
  private readonly device;
  private lastCheck = 0;
  private diskLow = false;
  private full = false;
  private readonly latest = new Map<string, number>();
  private incidentUntil = 0;

  constructor(file: string) {
    this.db = new DatabaseSync(file, { timeout: 300 });
    this.db.exec(`
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=NORMAL;
      PRAGMA cache_size=-4096;
      CREATE TABLE IF NOT EXISTS events(
        id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, receivedAt INTEGER NOT NULL, source TEXT NOT NULL,
        kind TEXT NOT NULL, level TEXT NOT NULL, user TEXT, device TEXT, platform TEXT, version TEXT,
        data TEXT NOT NULL, incident INTEGER NOT NULL, key TEXT UNIQUE, keep INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS events_time ON events(at DESC,id DESC);
      CREATE INDEX IF NOT EXISTS events_device ON events(device,at DESC);
      CREATE INDEX IF NOT EXISTS events_issue ON events(at DESC) WHERE incident=1;
      CREATE INDEX IF NOT EXISTS events_quality ON events(at DESC) WHERE kind='voice.quality';
      CREATE INDEX IF NOT EXISTS events_keep ON events(keep);
      CREATE INDEX IF NOT EXISTS events_share ON events(at DESC) WHERE kind='share.state';
      CREATE TABLE IF NOT EXISTS samples(at INTEGER PRIMARY KEY, data TEXT NOT NULL) STRICT;
      CREATE TABLE IF NOT EXISTS devices(
        user TEXT NOT NULL,device TEXT NOT NULL,platform TEXT NOT NULL,version TEXT NOT NULL,at INTEGER NOT NULL,
        phase TEXT, route TEXT, quality TEXT,qualityAt INTEGER, PRIMARY KEY(user,device)
      ) STRICT;
    `);
    this.access = new MonitorAccess(this.db);
    this.insert = this.db.prepare(`INSERT OR IGNORE INTO events
      (at,receivedAt,source,kind,level,user,device,platform,version,data,incident,key,keep)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`);
    this.device = this.db.prepare(`INSERT INTO devices VALUES(?,?,?,?,?,?,?,?,?)
      ON CONFLICT(user,device) DO UPDATE SET
        platform=excluded.platform,version=excluded.version,at=excluded.at,
        phase=coalesce(excluded.phase,devices.phase),route=coalesce(excluded.route,devices.route),
        quality=coalesce(excluded.quality,devices.quality),qualityAt=coalesce(excluded.qualityAt,devices.qualityAt)
      WHERE excluded.at>=devices.at`);
  }

  // Compatibility with old clients that submit every poll and every second.
  ingestClient(batch: DiagnosticEvent[]) {
    const initial = batch[0];
    if (!initial) return 0;
    const row = this.db.prepare('SELECT qualityAt,route FROM devices WHERE user=? AND device=?')
      .get(initial.user!, initial.device!);
    if (!row && Number(this.db.prepare('SELECT count(*) AS n FROM devices WHERE user=?')
      .get(initial.user!)?.n) >= 16) return 0;
    let at = Number(row?.qualityAt ?? 0);
    let route = typeof row?.route === 'string' ? row.route : undefined;
    const keep = batch.filter(e => {
      if (e.level !== 'info') return true;
      if (e.kind === 'api.request' && e.data.method === 'GET' &&
          Number(e.data.status) < 400 && Number(e.data.durationMs) < 500) return false;
      if (e.kind === 'voice.quality') {
        if (route === e.data.route && at && e.at < at + 30000 &&
            Number(e.data.lossPct ?? 0) < 3 && !e.data.p95Ms) return false;
        at = e.at;
        route = typeof e.data.route === 'string' ? e.data.route : undefined;
      }
      return true;
    });
    return keep.length ? this.put(keep) : 0;
  }

  put(events: DiagnosticEvent[], now = Date.now()) {
    const { db } = this;
    if (now - this.lastCheck > 60_000) {
      this.lastCheck = now;
      const path = db.location();
      if (path) {
        const disk = statfsSync(path);
        this.diskLow = disk.bavail * disk.bsize < 512 * 1024 ** 2;
      }
    }
    if (this.diskLow || this.full) throw new Error('monitor capacity');
    let inserted = 0;
    db.exec('BEGIN IMMEDIATE');
    try {
      for (const e of events) {
        const { kind, at, level, data, device, user } = e;
        const key = [e.source, user, device, kind, data.code ?? data.reason].join('.');
        const major = critical(e) && Math.abs(at - (this.latest.get(key) ?? 0)) > 60_000;
        const payload = JSON.stringify(data);
        const keep = major || (at <= this.incidentUntil && at >= this.incidentUntil - 240_000) ? 30 : 7;
        const row = this.insert.run(
          at,
          now,
          e.source,
          kind,
          level,
          user ?? null,
          device ?? null,
          e.platform ?? null,
          e.version ?? null,
          payload,
          Number(major),
          e.unique ?? null,
          at + day * keep,
        );
        if (!row.changes) continue;
        inserted++;
        if (major) {
          if (this.latest.size > 2048) this.latest.clear();
          this.latest.set(key, at);
          this.incidentUntil = at + 120_000;
          db.prepare('UPDATE events SET keep=at+? WHERE at BETWEEN ? AND ? AND keep<at+?').run(
            30 * day,
            at - 120_000,
            at + 120_000,
            30 * day,
          );
        }
        if (e.source === 'client' && user && device) {
          const quality = kind === 'voice.quality';
          this.device.run(
            user,
            device,
            e.platform!,
            e.version!,
            Math.min(now, at),
            kind.startsWith('voice.') && typeof data.phase === 'string' ? data.phase : null,
            typeof data.route === 'string' ? data.route : null,
            quality ? payload : null,
            quality ? at : null,
          );
        }
      }
      db.exec('COMMIT');
      return inserted;
    } catch (e) {
      if (db.isTransaction) db.exec('ROLLBACK');
      throw e;
    }
  }

  sample(s: Sample) {
    if (!this.diskLow)
      this.db.prepare('INSERT OR REPLACE INTO samples VALUES(?,?)').run(s.at, JSON.stringify(s));
  }

  trim(now = Date.now()) {
    const { db } = this;
    db.prepare('DELETE FROM samples WHERE at<?').run(now - 7 * day);
    db.prepare('DELETE FROM devices WHERE at<?').run(now - 7 * day);
    db.prepare('DELETE FROM login_code WHERE expires<=?').run(now);
    db.prepare('DELETE FROM events WHERE id IN (SELECT id FROM events WHERE keep<? LIMIT 12000)').run(now);
    const used = Number(
      db
        .prepare(
          'SELECT (page_count-freelist_count)*page_size AS n FROM pragma_page_count,pragma_freelist_count,pragma_page_size',
        )
        .get()?.n,
    );
    // Preferentially recycle old routine telemetry before competing with files.
    this.full = used > 800 * 1024 ** 2;
    if (this.diskLow || used > 768 * 1024 ** 2) {
      const count = db
        .prepare(
          'DELETE FROM events WHERE id IN (SELECT id FROM events WHERE incident=0 ORDER BY at LIMIT 12000)',
        )
        .run().changes;
      if (this.full && !count)
        db.exec('DELETE FROM events WHERE id IN (SELECT id FROM events ORDER BY at LIMIT 12000)');
    }
  }

  close() {
    this.db.close();
  }
}
