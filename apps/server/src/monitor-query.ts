import { DatabaseSync, type SQLOutputValue } from 'node:sqlite';
import { Worker, parentPort, workerData } from 'node:worker_threads';
import { Errors } from './errors.js';
import type { Sample } from './monitor-store.js';

type Row = Record<string, SQLOutputValue>;
const eventFields = 'id,at,receivedAt,source,kind,level,user,device,platform,version,data,incident';
function event(row: Row) {
  return { ...row, id: Number(row.id), data: JSON.parse(String(row.data)), incident: !!row.incident };
}

export function monitorData(db: DatabaseSync, search: string, current: Sample, now = Date.now()) {
  const p = new URLSearchParams(search);
  const request = Number(p.get('minutes'));
  const length = ([15, 60, 360, 1440, 10080, 43200].includes(request) ? request : 60) * 60000;
  const focusId = Number(p.get('focus'));
  const focus =
    Number.isSafeInteger(focusId) && focusId > 0
      ? db.prepare('SELECT at FROM events WHERE id=?').get(focusId)
      : null;
  const from = focus ? Number(focus.at) - 120000 : now - length;
  const to = focus ? Number(focus.at) + 120000 : now;
  const before = Number(p.get('before'));
  const device = p.get('device') || '';
  const level = p.get('level') || '';
  const args: (number | string)[] = [from, to];
  let where = 'at BETWEEN ? AND ?';
  if (!focus && /^[a-f0-9]{8}$/i.test(device)) {
    where += ' AND device=?';
    args.push(device);
  }
  const voiceWhere = where;
  const qualityArgs = args.slice();
  if (!focus && ['warn', 'info', 'error'].includes(level)) {
    where += ' AND level=?';
    args.push(level);
  }
  const beforeId = Number(p.get('beforeId'));
  const cursor = before > 0 ? before : to + 1;
  const tie = Number.isSafeInteger(beforeId) && beforeId > 0 ? beforeId : 0;
  const fields = 'SELECT ' + eventFields + ' FROM events WHERE ' + where;
  const list = focus
    ? [
        ...db
          .prepare(fields + ' AND (at,id)>(?,?) ORDER BY at,id LIMIT 100')
          .all(...args, focus.at!, focusId)
          .reverse(),
        ...db
          .prepare(fields + ' AND (at,id)<=(?,?) ORDER BY at DESC,id DESC LIMIT 101')
          .all(...args, focus.at!, focusId),
      ]
    : db.prepare(fields + ' AND (at,id)<(?,?) ORDER BY at DESC,id DESC LIMIT 201').all(...args, cursor, tie);
  const nextBefore = !focus && list.length > 200 ? Number(list[199]?.at) : null;
  const events = list.slice(0, focus ? 201 : 200).map(event);
  const incidents = db
    .prepare(
      'SELECT ' + eventFields + ' FROM events WHERE incident=1 AND ' + where + ' ORDER BY at DESC LIMIT 80',
    )
    .all(...args)
    .map(event);
  const stats = db
    .prepare(
      `SELECT count(*) events,total(incident) incidents,total(level='warn') warnings,total(level='error') errors
    FROM events WHERE ${where}`,
    )
    .get(...args);
  const devices = db
    .prepare('SELECT * FROM devices ORDER BY at DESC LIMIT 500')
    .all()
    .map((row) => {
      const { quality, qualityAt, ...rest } = row;
      const q = quality && Number(qualityAt) > now - 90000 ? JSON.parse(String(quality)) : {};
      return {
        ...rest,
        online: Number(row.at) >= now - 90000,
        rttMs: q.rttMs ?? null,
        p50Ms: q.p50Ms ?? null, p95Ms:q.p95Ms??null,
        transport:q.transport??null,candidate:q.candidate??null,
        lossPct: q.lossPct ?? null,
        jitterMs: q.jitterMs ?? null,
        sendKbps: q.sendKbps ?? null,
        recvKbps: q.recvKbps ?? null,
      };
    });
  const step = Math.max(10000, Math.ceil((to - from) / 120 / 10000) * 10000);
  const series = new Map<number, Row>();
  const bucket = '(at / ' + step + ') * ' + step;
  const summaries = (keys: string, fn: string) =>
    keys
      .split(' ')
      .map((k) => fn + "(json_extract(data,'$." + k + "')) AS " + k)
      .join(',');
  for (const row of db
    .prepare(
      `SELECT ${bucket} AS bucket,
    ${summaries('cpuPct memoryMB ramPct inKbps outKbps', 'avg')},${summaries('lagMs slowMs seats mediaSeats', 'max')},
    ${summaries('mediaOk', 'min')},${summaries('apiErrors', 'sum')} FROM samples
    WHERE at BETWEEN ? AND ? GROUP BY bucket`,
    )
    .all(from, to)) {
    const { bucket: at, ...fields } = row;
    series.set(Number(at), { ...fields, at: Number(at) });
  }
  for (const row of db
    .prepare(
      `SELECT ${bucket} AS bucket,
    ${summaries('lossPct jitterMs rttMs p50Ms p95Ms', 'max')},${summaries('sendKbps recvKbps', 'avg')}
    FROM events WHERE kind='voice.quality' AND ${voiceWhere} GROUP BY bucket`,
    )
    .all(...qualityArgs)) {
    const { bucket: at, ...fields } = row;
    series.set(Number(at), { ...series.get(Number(at)), ...fields, at: Number(at) });
  }
  for (const row of db
    .prepare(
      `SELECT ${bucket} AS bucket,
    ${summaries('viewers videoDrops', 'max')},${summaries('videoSendKbps videoRecvKbps videoFps', 'avg')}
    FROM events WHERE kind='share.state' AND ${voiceWhere} GROUP BY bucket`,
    )
    .all(...qualityArgs)) {
    const { bucket: at, ...fields } = row;
    series.set(Number(at), { ...series.get(Number(at)), ...fields, at: Number(at) });
  }
  return {
    now,
    from,
    to,
    focus: focus ? focusId : null,
    nextBefore,
    incidents,
    events,
    devices,
    stats,
    current: { ...current, online: devices.filter((d) => d.online).length },
    series: [...series.values()]
      .sort((a, b) => Number(a.at) - Number(b.at))
      .map((r) => ({ ...r, rttMs: r.rttMs ?? null, mediaOk: r.mediaOk == null ? null : !!r.mediaOk })),
  };
}

// Expensive history scans stay off the voice and login event loop.
if (workerData?.monitorReader && parentPort) {
  const reader = new DatabaseSync(workerData.monitorReader, { readOnly: true, timeout: 1000 });
  parentPort.on('message', ({ id, search, sample }) => {
    try {
      parentPort!.postMessage({ id, result: monitorData(reader, search, sample) });
    } catch {
      parentPort!.postMessage({ id });
    }
  });
}

export class MonitorQueries {
  private reader?: Worker;
  private seq = 0;
  private waiting = new Map<number, { resolve: (v: unknown) => void; reject: (e: unknown) => void }>();
  constructor(private db: DatabaseSync) {}
  async load(search: string, sample: Sample) {
    const file = this.db.location();
    if (!file) return monitorData(this.db, search, sample);
    if (this.waiting.size >= 4) throw Errors.rateLimited(3);
    if (!this.reader) {
      const worker = new Worker(new URL('./monitor-query.js', import.meta.url), {
        workerData: { monitorReader: file },
      });
      this.reader = worker;
      worker.unref();
      worker.on('message', ({ id, result }) => {
        const pending = this.waiting.get(id);
        this.waiting.delete(id);
        if (result) pending?.resolve(result);
        else pending?.reject(Errors.internalError());
      });
      worker.on('error', () => {
        if (this.reader === worker) this.close();
      });
      worker.on('exit', () => {
        if (this.reader === worker) this.close();
      });
    }
    const id = ++this.seq;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.waiting.has(id)) this.close();
      }, 5000);
      timer.unref();
      this.waiting.set(id, {
        resolve: result => { clearTimeout(timer); resolve(result); },
        reject: error => { clearTimeout(timer); reject(error); },
      });
      this.reader!.postMessage({ id, search, sample });
    });
  }
  close() {
    void this.reader?.terminate();
    this.reader = undefined;
    for (const p of this.waiting.values()) p.reject(Errors.internalError());
    this.waiting.clear();
  }
}
