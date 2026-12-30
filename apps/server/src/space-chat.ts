import { randomUUID } from 'node:crypto';
import type { IncomingMessage } from 'node:http';
import type { DatabaseSync, SQLOutputValue } from 'node:sqlite';
import { Errors } from './errors.js';
import { SlidingWindowRateLimiter } from './security.js';
import type { Actor } from './space-service.js';

const MAX_FILE_BYTES = 10 * 1024 * 1024;
const MAX_ACTIVE_UPLOADS = 4;

function checkSize(size: number): void {
  if (size > MAX_FILE_BYTES) throw Errors.invalidInput('每个文件最多 10 MiB');
  if (size < 1) throw Errors.invalidInput('不能发送空文件');
}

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

interface Upload {
  name: string;
  data: Buffer;
}

export class SpaceChat {
  private activeUploads = 0;
  private readonly posts = new SlidingWindowRateLimiter(10_000, 30);
  private readonly uploads = new SlidingWindowRateLimiter(60_000, 12);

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
  }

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
    `).all(spaceId, channelId, cursor, limit + 1);
    const page = rows.slice(0, limit);
    return { messages: (after ? page : page.reverse()).map(message), hasMore: rows.length > limit, textMuted };
  }

  public post(actor: Actor, spaceId: string, channelId: string, text: unknown) {
    this.authorize(actor, spaceId, channelId, true);
    if (typeof text !== 'string' || !text.trim() || [...text.trim()].length > 2000 ||
        /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(text)) {
      throw Errors.invalidInput('消息长度需为 1～2000 个字');
    }
    const rate = this.posts.checkAndConsume(actor.id);
    if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
    return this.save(actor, spaceId, channelId, text.trim());
  }

  public async upload(
    authenticate: () => Actor, spaceId: string, channelId: string, req: IncomingMessage,
  ) {
    const actor = authenticate();
    this.authorize(actor, spaceId, channelId, true);
    const name = fileName(req.headers['x-file-name']);
    const size = req.headers['content-length'];
    if (size !== undefined) checkSize(Number(size));
    if (this.activeUploads >= MAX_ACTIVE_UPLOADS) throw Errors.rateLimited(2);
    const rate = this.uploads.checkAndConsume(actor.id);
    if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
    this.activeUploads++;
    try {
      let length = 0;
      const buffers: Buffer[] = [];
      for await (const chunk of req.iterator({ destroyOnReturn: false })) {
        const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        length += buffer.length;
        if (length > MAX_FILE_BYTES) req.resume();
        checkSize(length);
        buffers.push(buffer);
      }
      checkSize(length);
      // A logout, block, mute, leave or channel deletion may have occurred
      // while this upload was streaming. Check again before committing.
      const current = authenticate();
      this.authorize(current, spaceId, channelId, true);
      return this.save(current, spaceId, channelId, '', { name, data: Buffer.concat(buffers, length) });
    } finally {
      this.activeUploads--;
    }
  }

  private save(actor: Actor, spaceId: string, channelId: string, text: string, file?: Upload) {
    const attachment = file ? {
      id: randomUUID(), name: file.name, sizeBytes: file.data.length, mimeType: detectMedia(file.data),
    } : undefined;
    const createdAt = new Date().toISOString();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const { lastInsertRowid } = this.db.prepare(`
        INSERT INTO space_messages (space_id, channel_id, user_id, nickname, text, created_at, attachment_id)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(spaceId, channelId, actor.id, actor.nickname, text, createdAt, attachment?.id ?? null);
      if (file && attachment) {
        this.db.prepare(`
          INSERT INTO space_files (id, name, mime_type, size_bytes, content) VALUES (?, ?, ?, ?, ?)
        `).run(attachment.id, attachment.name, attachment.mimeType, attachment.sizeBytes, file.data);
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
      SELECT f.name, f.mime_type, f.content
      FROM space_messages m JOIN space_files f ON f.id = m.attachment_id
      WHERE m.space_id = ? AND m.channel_id = ? AND f.id = ?
    `).get(spaceId, channelId, fileId);
    if (!file || !(file.content instanceof Uint8Array)) throw Errors.roomNotFound('找不到此文件');
    return { name: String(file.name), mimeType: String(file.mime_type), data: file.content };
  }
}
