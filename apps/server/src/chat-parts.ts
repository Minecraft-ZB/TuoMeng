import { randomUUID } from 'node:crypto';
import { statfsSync } from 'node:fs';
import type { DatabaseSync } from 'node:sqlite';
import type { IncomingMessage } from 'node:http';
import { AttachmentStorage } from './attachment-storage.js';
import { Errors } from './errors.js';

export const partBytes = 512 * 1024;
const idleMs = 30 * 60 * 1000;
export const plainMessage = 'text/plain; charset=utf-8';

export function reserveSpace(db: DatabaseSync, bytes: number): void {
  const path = db.location();
  if (!path) return; // in-memory test databases
  const disk = statfsSync(path);
  if (disk.bavail * disk.bsize < 1024 ** 3 + bytes * 2) {
    throw Errors.invalidInput('服务器存储空间不足，已保留草稿，请稍后重试');
  }
}

export function validText(text: string): void {
  if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(text)) {
    throw Errors.invalidInput('消息包含无法显示的控制字符');
  }
}

export async function* buffers(req: IncomingMessage, singlePart: boolean) {
  let data = Buffer.allocUnsafe(partBytes);
  let used = 0;
  let full = false;
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    const source = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    for (let i = 0; i < source.length;) {
      if (singlePart && full) {
        req.resume();
        throw Errors.invalidInput('传输分块过大，请更新客户端');
      }
      const n = source.copy(data, used, i, i + partBytes - used);
      used += n;
      i += n;
      if (used === partBytes) {
        full = true;
        yield data;
        used = 0;
        data = Buffer.allocUnsafe(partBytes);
      }
    }
  }
  if (used) yield data.subarray(0, used);
}

export interface Transfer {
  id: string;
  actor: string;
  space: string;
  channel: string;
  name: string;
  mime: string;
  total: number;
  received: number;
  preview: string;
  nonblank: number;
}

// Old BLOBs and new block manifests can coexist in the same transfer.
export class ChatParts {
  readonly storage: AttachmentStorage;
  private lastSweep = 0;
  constructor(private db: DatabaseSync) {
    db.exec(`
      CREATE TABLE IF NOT EXISTS space_transfers (
        id TEXT PRIMARY KEY, actor TEXT NOT NULL, space TEXT NOT NULL, channel TEXT NOT NULL,
        name TEXT NOT NULL, mime TEXT NOT NULL, total INTEGER NOT NULL, received INTEGER NOT NULL,
        preview TEXT NOT NULL, nonblank INTEGER NOT NULL, touched INTEGER,
        FOREIGN KEY (space, channel) REFERENCES space_channels(space_id, id) ON DELETE CASCADE
      ) STRICT;
      CREATE INDEX IF NOT EXISTS incomplete_transfers ON space_transfers(touched) WHERE touched IS NOT NULL;
      CREATE TABLE IF NOT EXISTS space_file_parts (
        transfer TEXT NOT NULL REFERENCES space_transfers(id) ON DELETE CASCADE,
        pos INTEGER NOT NULL, content BLOB NOT NULL, PRIMARY KEY (transfer, pos)
      ) STRICT, WITHOUT ROWID;
      CREATE TRIGGER IF NOT EXISTS remove_file_parts AFTER DELETE ON space_files
        BEGIN DELETE FROM space_transfers WHERE id = OLD.id; END;
    `);
    this.storage = new AttachmentStorage(db);
    db.exec(`CREATE TABLE IF NOT EXISTS space_upload_receipts (actor TEXT NOT NULL, key TEXT NOT NULL, transfer TEXT NOT NULL REFERENCES space_transfers(id) ON DELETE CASCADE, PRIMARY KEY(actor,key)) STRICT, WITHOUT ROWID`);
    this.sweep();
  }

  sweep() {
    const now = Date.now();
    if (now - this.lastSweep < 60_000) return;
    this.db.prepare('DELETE FROM space_transfers WHERE touched < ?').run(now - idleMs);
    this.lastSweep = now;
  }

  start(actor: string, space: string, channel: string, name: string, total: number): Transfer {
    this.sweep();
    if (!Number.isSafeInteger(total) || total < 0) throw Errors.invalidInput('传输长度无效');
    reserveSpace(this.db, total);
    const id = randomUUID();
    const mime = name ? '' : plainMessage;
    this.db.prepare(`INSERT INTO space_transfers VALUES (?,?,?,?,?,?,?,0,'',0,?)`)
      .run(id, actor, space, channel, name, mime, total, Date.now());
    return { id, actor, space, channel, name, mime, total, received: 0, preview: '', nonblank: 0 };
  }

  resume(id: string, actor: string, space: string, channel: string, offset: number, total: number) {
    const row = this.db.prepare(`SELECT * FROM space_transfers WHERE id=? AND actor=? AND space=?
      AND channel=? AND received=? AND total=? AND touched >= ?`)
      .get(id, actor, space, channel, offset, total, Date.now() - idleMs);
    if (!row) throw Errors.invalidInput('上传进度已变化，请重新发送');
    return {
      id, actor, space, channel, total, received: offset,
      name: String(row.name), mime: String(row.mime),
      preview: String(row.preview), nonblank: Number(row.nonblank),
    };
  }

  async put(t: Transfer, data: Buffer, check: () => unknown) {
    reserveSpace(this.db, data.length);
    const next = t.received + data.length;
    if (!data.length || (t.total && next > t.total)) throw Errors.invalidInput('文件长度发生变化');
    if (t.mime === plainMessage) {
      let text: string;
      try {
        text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(data);
      } catch {
        throw Errors.invalidInput('消息编码不完整');
      }
      validText(text);
      if (text.trim()) t.nonblank = 1;
      if (!t.received) t.preview = text.slice(0, 512).replace(/[\uD800-\uDBFF]$/, '');
    }
    return this.storage.whileWriting(() => this.writePart(t, data, next, check));
  }

  private async writePart(t: Transfer, data: Buffer, next: number, check: () => unknown) {
    const hash = await this.storage.stage(data);
    check();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const change = this.db.prepare(`UPDATE space_transfers SET mime=?, received=?, preview=?, nonblank=?, touched=?
        WHERE id=? AND received=? AND touched IS NOT NULL`)
        .run(t.mime, next, t.preview, t.nonblank, Date.now(), t.id, t.received);
      if (!change.changes) throw Errors.invalidInput('上传进度已变化，请重新发送');
      this.storage.record(t.id,t.received,data,hash);
      this.db.exec('COMMIT');
      t.received = next;
    } catch (e) {
      if (this.db.isTransaction) this.db.exec('ROLLBACK');
      throw e;
    }
  }

  // Called inside the transaction that creates the single visible message.
  finish(t: Transfer) {
    if (!t.received || (t.total && t.received !== t.total)) throw Errors.invalidInput('文件不完整');
    if (t.mime === plainMessage && !t.nonblank) throw Errors.invalidInput('不能发送空白消息');
    const result = this.db.prepare('UPDATE space_transfers SET touched=NULL WHERE id=? AND received=? AND touched IS NOT NULL')
      .run(t.id, t.received);
    if (!result.changes) throw Errors.invalidInput('未能完成上传');
  }

  discard(t: Transfer) {
    this.db.prepare('DELETE FROM space_transfers WHERE id=? AND touched IS NOT NULL AND received=?')
      .run(t.id, t.received);
  }

  status(actor:string,space:string,channel:string,id:string) {
    const row=this.db.prepare('SELECT received,total,touched FROM space_transfers WHERE actor=? AND space=? AND channel=? AND id=?')
      .get(actor,space,channel,id);
    if(!row)throw Errors.roomNotFound('找不到上传');
    return {uploadId:id,received:Number(row.received),size:Number(row.total),complete:row.touched===null};
  }
  cancel(actor:string,space:string,channel:string,id:string) {
    this.db.prepare('DELETE FROM space_transfers WHERE actor=? AND space=? AND channel=? AND id=? AND touched IS NOT NULL').run(actor,space,channel,id);
  }

  async get(id: string, offset: number): Promise<Uint8Array> {
    const ref = this.db.prepare('SELECT digest,size FROM space_file_blocks WHERE transfer=? AND pos=?').get(id,offset);
    if (ref) return this.storage.read(String(ref.digest),Number(ref.size));
    const data = this.db.prepare('SELECT content FROM space_file_parts WHERE transfer=? AND pos=?').get(id, offset)?.content;
    if (!(data instanceof Uint8Array) || !data.length) throw Errors.roomNotFound('附件不完整');
    return data;
  }
}
