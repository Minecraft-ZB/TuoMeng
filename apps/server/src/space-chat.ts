import { once } from 'node:events';
import { ChatParts, buffers, partBytes, plainMessage, reserveSpace, validText, type Transfer } from './chat-parts.js';
import type { IncomingMessage, ServerResponse } from 'node:http';
import type { DatabaseSync, SQLOutputValue } from 'node:sqlite';
import { Errors } from './errors.js';
import { SlidingWindowRateLimiter } from './security.js';
import type { Actor } from './space-service.js';

const MAX_ACTIVE_UPLOADS = 4;

function fileName(header: string | string[] | undefined): string {
  if (typeof header !== 'string') throw Errors.invalidInput('缺少文件名');
  let name: string;
  try {
    name = decodeURIComponent(header).trim();
  } catch {
    throw Errors.invalidInput('文件名编码无效');
  }
  if (!name || Buffer.byteLength(name) > 240 ||
      /[<>:"/\\|?*\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]|\.$/u.test(name) ||
      /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) {
    throw Errors.invalidInput('请缩短文件名并去掉路径和特殊字符');
  }
  return name;
}

// Never infer previewability from the supplied extension or Content-Type.
// All other data (including HTML and SVG) is served as an opaque download.
function detectMedia(data: Buffer): string {
  if (data.subarray(0, 8).toString('hex') === '89504e470d0a1a0a') return 'image/png';
  if (data.subarray(0, 3).toString('hex') === 'ffd8ff') return 'image/jpeg';
  if (/^GIF8[79]a/.test(data.toString('latin1', 0, 6))) return 'image/gif';
  if (data.toString('latin1', 0, 4) === 'RIFF' && data.toString('latin1', 8, 12) === 'WEBP') {
    return 'image/webp';
  }
  return 'application/octet-stream';
}

function integerParam(query: URLSearchParams, key: string, fallback: number): number {
  const values = query.getAll(key);
  if (!values.length) return fallback;
  if (values.length !== 1 || !/^\d+$/.test(values[0]!) || !Number.isSafeInteger(Number(values[0]))) {
    throw Errors.invalidInput('分页参数无效');
  }
  return Number(values[0]);
}

function message(row: Record<string, SQLOutputValue>) {
  return {
    id: Number(row.id), userId: String(row.user_id), nickname: String(row.nickname),
    text: String(row.text), createdAt: String(row.created_at),
    ...(row.attachment_id ? {
      attachment: {
        id: String(row.attachment_id), name: String(row.name),
        sizeBytes: Number(row.size_bytes), mimeType: String(row.mime_type),
      },
    } : {}),
  };
}

export class SpaceChat {
  private activeUploads = 0;
  private readonly posts = new SlidingWindowRateLimiter(10_000, 30);
  private readonly uploads = new SlidingWindowRateLimiter(10_000, 60);
  private readonly parts: ChatParts;

  constructor(
    private readonly db: DatabaseSync,
    private readonly authorize: (actor: Actor, spaceId: string, channelId: string, write: boolean) => { textMuted: boolean },
  ) {
    // Use a single cascading relationship for deletion. File bytes are not
    // fetched with the message list, and file names are never used as paths.
    db.exec(`
      CREATE TABLE IF NOT EXISTS space_messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        space_id TEXT NOT NULL,
        channel_id TEXT NOT NULL,
        user_id TEXT NOT NULL,
        nickname TEXT NOT NULL,
        text TEXT NOT NULL,
        created_at TEXT NOT NULL,
        attachment_id TEXT UNIQUE,
        FOREIGN KEY (space_id, channel_id) REFERENCES space_channels(space_id, id) ON DELETE CASCADE
      ) STRICT;
      CREATE INDEX IF NOT EXISTS channel_history ON space_messages(space_id, channel_id, id);
      CREATE TABLE IF NOT EXISTS space_files (
        id TEXT PRIMARY KEY REFERENCES space_messages(attachment_id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        content BLOB NOT NULL
      ) STRICT;
    `);
    this.parts = new ChatParts(db);
  }

  public expireUploads() { this.parts.sweep(); }

  public history(actor: Actor, spaceId: string, channelId: string, query: URLSearchParams) {
    const { textMuted } = this.authorize(actor, spaceId, channelId, false);
    const after = query.has('after');
    const cursor = after ? integerParam(query, 'after', 0) : integerParam(query, 'before', Number.MAX_SAFE_INTEGER);
    const limit = integerParam(query, 'limit', 50);
    if ((after && query.has('before')) || limit < 1 || limit > 100) {
      throw Errors.invalidInput('只指定一个翻页方向，每次读取 1～100 条消息');
    }
    const rows = this.db.prepare(`
      SELECT m.*, f.name, f.mime_type, f.size_bytes
      FROM space_messages m LEFT JOIN space_files f ON f.id = m.attachment_id
      WHERE m.space_id = ? AND m.channel_id = ? AND m.id ${after ? '>' : '<'} ?
      ORDER BY m.id ${after ? 'ASC' : 'DESC'} LIMIT ?
    `).iterate(spaceId, channelId, cursor, limit + 1);
    const page = [];
    let bytes = 0;
    let hasMore = false;
    for (const row of rows) {
      bytes += Buffer.byteLength(String(row.text));
      if (page.length >= limit || (page.length && bytes > 1024 * 1024)) {
        hasMore = true;
        break;
      }
      page.push(message(row));
    }
    return { messages: after ? page : page.reverse(), hasMore, textMuted };
  }

  public post(actor: Actor, spaceId: string, channelId: string, text: unknown) {
    this.authorize(actor, spaceId, channelId, true);
    if (typeof text !== 'string' || !text.trim()) throw Errors.invalidInput('不能发送空白消息');
    validText(text);
    reserveSpace(this.db, Buffer.byteLength(text));
    const rate = this.posts.checkAndConsume(actor.id);
    if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
    return this.save(actor, spaceId, channelId, text);
  }

  public async upload(authenticate: () => Actor, spaceId: string, channelId: string, req: IncomingMessage) {
    const result = await this.receive(authenticate, spaceId, channelId, req, false);
    if ('uploadId' in result) throw Errors.invalidInput('文件不完整');
    return result;
  }

  public async receive(
    authenticate: () => Actor, spaceId: string, channelId: string, req: IncomingMessage, multipart = true,
  ) {
    const actor = authenticate();
    const check = () => {
      const current = authenticate();
      if (current.id !== actor.id) throw Errors.unauthorized();
      this.authorize(current, spaceId, channelId, true);
      return current;
    };
    check();
    if (this.activeUploads >= MAX_ACTIVE_UPLOADS) throw Errors.rateLimited(2);
    const id = multipart && req.headers['x-upload-id'];
    const total = multipart ? Number(req.headers['x-upload-size']) : Number(req.headers['content-length'] ?? 0);
    const offset = multipart ? Number(req.headers['x-upload-offset']) : 0;
    if (multipart && (!Number.isSafeInteger(total) || total < 1 ||
        !Number.isSafeInteger(offset) || offset < 0 || offset >= total || (!!id !== !!offset))) {
      throw Errors.invalidInput('传输进度无效');
    }
    let t: Transfer;
    if (id && typeof id === 'string') {
      t = this.parts.resume(id, actor.id, spaceId, channelId, offset, total);
    } else {
      const name = multipart && req.headers['x-chat-text'] === '1' ? '' : fileName(req.headers['x-file-name']);
      const rate = (name ? this.uploads : this.posts).checkAndConsume(actor.id);
      if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
      t = this.parts.start(actor.id, spaceId, channelId, name, total);
    }
    this.activeUploads++;
    try {
      for await (const data of buffers(req, multipart)) {
        check();
        if (multipart && t.received + data.length < total && data.length < partBytes - 3) {
          throw Errors.invalidInput('传输分块不完整');
        }
        if (!t.received && t.name) t.mime = detectMedia(data);
        this.parts.put(t, data);
      }
      if (t.received === offset) throw Errors.invalidInput('不能发送空文件');
      const current = check();
      if (multipart && t.received < total) return { uploadId: t.id, received: t.received };
      return this.save(current, spaceId, channelId, t.preview, t);
    } catch (error) {
      this.parts.discard(t);
      throw error;
    } finally {
      this.activeUploads--;
    }
  }

  private save(actor: Actor, spaceId: string, channelId: string, text: string, file?: Transfer) {
    const attachment = file ? {
      id: file.id, name: file.name || '长消息.txt', sizeBytes: file.received, mimeType: file.mime,
    } : undefined;
    const createdAt = new Date().toISOString();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const { lastInsertRowid } = this.db.prepare(`
        INSERT INTO space_messages (space_id, channel_id, user_id, nickname, text, created_at, attachment_id)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(spaceId, channelId, actor.id, actor.nickname, text, createdAt, attachment?.id ?? null);
      if (file && attachment) {
        this.parts.finish(file);
        this.db.prepare(`
          INSERT INTO space_files (id, name, mime_type, size_bytes, content) VALUES (?, ?, ?, ?, ?)
        `).run(attachment.id, attachment.name, attachment.mimeType, attachment.sizeBytes, Buffer.alloc(0));
      }
      this.db.exec('COMMIT');
      return { id: Number(lastInsertRowid), userId: actor.id, nickname: actor.nickname, text, createdAt, attachment };
    } catch (error) {
      if (this.db.isTransaction) this.db.exec('ROLLBACK');
      throw error;
    }
  }

  public download(actor: Actor, spaceId: string, channelId: string, fileId: string) {
    this.authorize(actor, spaceId, channelId, false);
    const file = this.db.prepare(`
      SELECT f.name, f.mime_type, f.content, f.size_bytes
      FROM space_messages m JOIN space_files f ON f.id = m.attachment_id
      WHERE m.space_id = ? AND m.channel_id = ? AND f.id = ?
    `).get(spaceId, channelId, fileId);
    if (!file || !(file.content instanceof Uint8Array)) throw Errors.roomNotFound('找不到此文件');
    return { name: String(file.name), mimeType: String(file.mime_type), data: file.content, size: Number(file.size_bytes) };
  }

  public async sendFile(res: ServerResponse, authenticate: () => Actor, spaceId: string, channelId: string, fileId: string) {
    const file = this.download(authenticate(), spaceId, channelId, fileId);
    const name = encodeURIComponent(file.name).replace(/['()*]/g, c => '%' + c.charCodeAt(0).toString(16));
    res.writeHead(200, {
      'Content-Type': file.mimeType === plainMessage ? 'application/octet-stream' : file.mimeType,
      'Content-Length': String(file.size),
      'Content-Disposition': "attachment; filename*=UTF-8''" + name,
      'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': "default-src 'none'; sandbox",
      'Cache-Control': 'private, no-store',
    });
    if (file.data.length) { res.end(file.data); return; } // older inline files
    for (let offset = 0; offset < file.size;) {
      if (res.destroyed) return;
      this.authorize(authenticate(), spaceId, channelId, false);
      const chunk = this.parts.get(fileId, offset);
      offset += chunk.length;
      if (!res.write(chunk)) {
        const abort = new AbortController();
        const close = () => abort.abort();
        res.once('close', close);
        try { await once(res, 'drain', { signal: abort.signal }); }
        finally { res.off('close', close); }
      }
    }
    res.end();
  }
}
