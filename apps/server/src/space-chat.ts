import { Moderation } from './moderation.js';
import sharp from 'sharp';
import { once } from 'node:events';
import { ChatParts, buffers, partBytes, plainMessage, reserveSpace, validText, type Transfer } from './chat-parts.js';
import type { IncomingMessage, ServerResponse } from 'node:http';
import type { DatabaseSync, SQLOutputValue } from 'node:sqlite';
import { Errors } from './errors.js';
import { SlidingWindowRateLimiter } from './security.js';
import type { Actor } from './space-service.js';
import { mentionTargets } from './mention-targets.js';

const MAX_ACTIVE_UPLOADS = 12;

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

const loadedMessage = `SELECT m.*,
    (SELECT nickname FROM identity_users WHERE id=m.user_id) AS current_name,
    f.name, f.mime_type, f.size_bytes, x.reply_to,x.revision,x.deleted,x.edited,
    CASE WHEN q.id IS NOT NULL THEN substr(q.text,1,96) END AS quoted
    FROM space_messages m LEFT JOIN space_files f ON f.id=m.attachment_id
    LEFT JOIN space_message_meta x ON x.id=m.id
    LEFT JOIN space_messages q ON q.id=x.reply_to AND q.space_id=m.space_id AND q.channel_id=m.channel_id`;
function message(row: Record<string, SQLOutputValue>) {
  return {
    id: Number(row.id), userId: String(row.user_id), nickname: String(row.current_name ?? row.nickname),
    text: String(row.text), createdAt: String(row.created_at),
    ...(row.reply_to?{replyTo:Number(row.reply_to),quote:String(row.quoted || '附件或已撤回的消息')} : {}),
    ...(row.revision?{edited:!!row.edited && !row.deleted,deleted:!!row.deleted}:{}),
    ...(row.attachment_id ? {
      attachment: {
        id: String(row.attachment_id), name: String(row.name),
        sizeBytes: Number(row.size_bytes), mimeType: String(row.mime_type),
        ...(String(row.mime_type).startsWith('image/')?{preview:true}:{}),
      },
    } : {}),
  };
}

export class SpaceChat {
  private activeUploads = 0;
  private searching = new Set<string>();
  private previews=0;
  private readonly thumbnails=new Map<string,Buffer>();
  private readonly inFlight = new Map<string, number>();
  private readonly partRate = new SlidingWindowRateLimiter(10_000, 512);
  private readonly posts = new SlidingWindowRateLimiter(10_000, 30);
  private readonly uploads = new SlidingWindowRateLimiter(10_000, 60);
  private readonly parts: ChatParts;

  constructor(
    private readonly db: DatabaseSync,
    private readonly authorize: (actor: Actor, spaceId: string, channelId: string, write: boolean) => { textMuted: boolean, moderate?: boolean },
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
      CREATE TABLE IF NOT EXISTS space_message_meta(
        id INTEGER PRIMARY KEY REFERENCES space_messages(id) ON DELETE CASCADE,
        reply_to INTEGER REFERENCES space_messages(id) ON DELETE SET NULL,
        revision INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE TABLE IF NOT EXISTS space_reads (
        space_id TEXT NOT NULL, channel_id TEXT NOT NULL, actor_id TEXT NOT NULL, last_seen INTEGER NOT NULL,
        PRIMARY KEY(space_id,channel_id,actor_id),
        FOREIGN KEY(space_id,channel_id) REFERENCES space_channels(space_id,id) ON DELETE CASCADE,
        FOREIGN KEY(space_id,actor_id) REFERENCES space_members(space_id,actor_id) ON DELETE CASCADE
      ) STRICT, WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS space_mentions (
        space_id TEXT NOT NULL, channel_id TEXT NOT NULL, actor_id TEXT NOT NULL,
        message_id INTEGER NOT NULL REFERENCES space_messages(id) ON DELETE CASCADE,
        PRIMARY KEY(space_id,channel_id,actor_id),
        FOREIGN KEY(space_id,actor_id) REFERENCES space_members(space_id,actor_id) ON DELETE CASCADE
      ) STRICT, WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS mentions_by_message ON space_mentions(message_id);
      CREATE TABLE IF NOT EXISTS chat_initial_cursor (
        singleton INTEGER PRIMARY KEY CHECK (singleton=1), last_seen INTEGER NOT NULL
      ) STRICT;
      INSERT OR IGNORE INTO chat_initial_cursor SELECT 1,coalesce(max(id),0) FROM space_messages;
      CREATE INDEX IF NOT EXISTS chat_revisions ON space_message_meta(revision);
      CREATE INDEX IF NOT EXISTS chat_replies ON space_message_meta(reply_to);
      CREATE TABLE IF NOT EXISTS space_files (
        id TEXT PRIMARY KEY REFERENCES space_messages(attachment_id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        content BLOB NOT NULL
      ) STRICT;
    `);
    if (!db.prepare("SELECT 1 FROM pragma_table_info('space_message_meta') WHERE name='edited'").get()) {
      db.exec('ALTER TABLE space_message_meta ADD COLUMN edited INTEGER NOT NULL DEFAULT 0');
    }
    this.parts = new ChatParts(db);
  }

  private nextCollect = 0;
  private collecting = false;
  public async expireUploads() {
    this.parts.sweep();
    if (this.collecting || Date.now() < this.nextCollect) return;
    this.collecting = true;
    try {
      await this.parts.storage.collect();
      this.nextCollect = Date.now() + 6 * 3600_000;
    } finally {
      this.collecting = false;
    }
  }

  // Called only after channel authorization. Saturate the label at 99+,
  // so a long absence is never a full history scan for every channel.
  public badges(actor: Actor, space: string, channel: string) {
    const row = this.db.prepare(`SELECT
      (SELECT coalesce(max(id),0) FROM space_messages WHERE space_id=? AND channel_id=?) AS latest,
      (SELECT message_id FROM space_mentions WHERE space_id=? AND channel_id=? AND actor_id=?) AS mention,
      count(*) AS total FROM (
      SELECT 1 FROM space_messages m LEFT JOIN space_message_meta x ON x.id=m.id
      WHERE m.space_id=? AND m.channel_id=? AND m.id>coalesce(
        (SELECT last_seen FROM space_reads WHERE space_id=? AND channel_id=? AND actor_id=?),
        (SELECT last_seen FROM chat_initial_cursor WHERE singleton=1)
      ) AND m.user_id<>? AND coalesce(x.deleted,0)=0 LIMIT 100)`)
      .get(space, channel, space, channel, actor.id, space, channel, space, channel, actor.id, actor.id)!;
    return {
      unread: Number(row.total),
      latestMessageId: Number(row.latest),
      latestMentionId: Number(row.mention ?? 0),
    };
  }

  // Resolve recipients at send time. Keep one numeric pointer per member
  // and channel, without copying text, or exposing another account's mentions.
  private mentions(sender: Actor, space: string, channel: string, message: number, text: string) {
    if (!text.includes('@')) return;
    const members = this.db.prepare(`
      SELECT m.actor_id AS id, u.nickname FROM space_roster m
      JOIN identity_users u ON u.id=m.actor_id WHERE m.space_id=? AND m.blocked=0
    `).all(space).map(r => ({ id: String(r.id), nickname: String(r.nickname) }));
    const record = this.db.prepare(`INSERT INTO space_mentions VALUES (?,?,?,?)
      ON CONFLICT(space_id,channel_id,actor_id) DO UPDATE SET message_id=excluded.message_id`);
    for (const target of mentionTargets(text, members)) {
      if (target.id === sender.id) continue;
      try { this.authorize(target, space, channel, false); }
      catch { continue; } // No notice for a restricted or password-locked channel.
      record.run(space, channel, target.id, message);
    }
  }

  public seen(actor: Actor, space: string, channel: string, cursor: unknown) {
    this.authorize(actor,space,channel,false);
    if (typeof cursor!=='number' || !Number.isSafeInteger(cursor) ||
        !this.db.prepare('SELECT 1 FROM space_messages WHERE id=? AND space_id=? AND channel_id=?')
          .get(cursor,space,channel)) throw Errors.invalidInput('消息编号有误');
    this.db.prepare(`INSERT INTO space_reads VALUES(?,?,?,?)
      ON CONFLICT(space_id,channel_id,actor_id) DO UPDATE SET last_seen=excluded.last_seen
      WHERE excluded.last_seen>last_seen`).run(space,channel,actor.id,cursor);
    return {ok:true};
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
      ${loadedMessage}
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
    const checkpoint = Number(this.db.prepare('SELECT max(revision) AS v FROM space_message_meta').get()?.v ?? 0);
    const since = integerParam(query,'since',checkpoint);
    const changes = since<checkpoint && after ? this.db.prepare(`${loadedMessage} WHERE m.space_id=? AND m.channel_id=?
      AND m.id<=? AND x.revision>? ORDER BY x.revision LIMIT 50`).all(spaceId,channelId,cursor,since) : [];
    const revision = changes.length===50?Number(changes.at(-1)!.revision):checkpoint;
    return { messages: after ? page : page.reverse(), hasMore, textMuted,revision,
      ...(changes.length?{changes:changes.map(message),moreChanges:changes.length===50}:{}) };
  }

  private find(space:string,channel:string,id:unknown) {
    if(typeof id!=='number'||!Number.isSafeInteger(id))throw Errors.invalidInput('消息编号有误');
    const row=this.db.prepare(`${loadedMessage} WHERE m.space_id=? AND m.channel_id=? AND m.id=?`).get(space,channel,id);
    if(!row||row.deleted)throw Errors.roomNotFound('消息已撤回或不存在');
    return row;
  }
  // Search long posts from the same checked blocks as download. Keep only
  // a boundary overlap in memory and never hold a SQLite cursor over await.
  public async search(authenticate:()=>Actor,space:string,channel:string,query:unknown){
    const actor=authenticate();
    this.authorize(actor,space,channel,false);
    if(typeof query!=='string'||!query.trim())throw Errors.invalidInput('请输入关键词');
    if(this.searching.has(actor.id))throw Errors.rateLimited(1);
    this.searching.add(actor.id);
    try{
      const needle=query.toLowerCase();
      const found=new Map<number,string>();
      const check=()=>this.authorize(authenticate(),space,channel,false);
      const candidates=this.db.prepare(`SELECT m.id,m.attachment_id,f.mime_type,f.size_bytes,f.name
        FROM space_messages m LEFT JOIN space_files f ON m.attachment_id=f.id
        WHERE m.space_id=? AND m.channel_id=? AND m.id<? AND
        (instr(lower(m.text),lower(?))>0 OR instr(lower(f.name),lower(?))>0 OR f.mime_type=?)
        ORDER BY m.id DESC LIMIT 50`);
      let before=Number.MAX_SAFE_INTEGER;
      while(found.size<50){
        const batch=candidates.all(space,channel,before,query,query,plainMessage);
        if(!batch.length)break;
        for(const row of batch){
          before=Number(row.id);
          if(row.mime_type===plainMessage && !String(row.name).toLowerCase().includes(needle)){
            let tail='';
            for(let offset=0;offset<Number(row.size_bytes);){
              check();
              const part=await this.parts.get(String(row.attachment_id),offset);
              offset+=part.length;
              const chunk=tail+Buffer.from(part).toString('utf8');
              const position=chunk.toLowerCase().indexOf(needle);
              if(position!==-1){
                found.set(before,chunk.slice(Math.max(0,position-80),position+256));
                break;
              }
              tail=needle.length>1?chunk.slice(1-needle.length):'';
            }
          }else found.set(before,'');
          if(found.size===50)break;
        }
        if(batch.length<50)break;
      }
      check();
      const messages=[];
      for(const [id,excerpt] of found){
        const row=this.db.prepare(`${loadedMessage} WHERE m.space_id=? AND m.channel_id=? AND m.id=?`).get(space,channel,id);
        if(!row || row.deleted)continue;
        const text=String(row.text);
        const start=Math.max(0,text.toLowerCase().indexOf(needle)-80);
        messages.push({...message(row),text:excerpt || text.slice(start,start+2048)});
      }
      return {messages};
    }finally{this.searching.delete(actor.id);}
  }

  public change(actor:Actor,space:string,channel:string,id:number,body:Record<string,unknown>){
    const remove=body.action==='delete';
    const rights=this.authorize(actor,space,channel,!remove);
    const row=this.find(space,channel,id);
    if(row.user_id!==actor.id && (!remove||!rights.moderate))throw Errors.forbiddenHostOnly('不能修改这条消息');
    const text=remove?'':body.text;
    if(typeof text!=='string'||(!remove && (!text.trim()||row.attachment_id||body.action!=='edit'||text.length>128*1024))){
      throw Errors.invalidInput('请编辑普通文字消息');
    }
    validText(text);
    this.db.exec('BEGIN IMMEDIATE');
    try{
      if(remove && row.attachment_id)this.db.prepare('DELETE FROM space_files WHERE id=?').run(row.attachment_id);
      this.db.prepare('UPDATE space_messages SET text=?,attachment_id=NULL WHERE id=?').run(text,id);
      this.db.prepare('DELETE FROM space_mentions WHERE message_id=?').run(id);
      this.db.prepare(`INSERT INTO space_message_meta(id,revision,deleted,edited)
        VALUES(?,(SELECT coalesce(max(revision),0)+1 FROM space_message_meta),?,1)
        ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,deleted=excluded.deleted,edited=1`).run(id,+remove);
      // Update quoted previews without retaining an extra copy of the original.
      this.db.prepare(`WITH revisions AS MATERIALIZED (
        SELECT id,(SELECT max(revision) FROM space_message_meta)+row_number() OVER (ORDER BY id) AS seq
        FROM space_message_meta WHERE reply_to=?
      ) UPDATE space_message_meta SET revision=revisions.seq
        FROM revisions WHERE space_message_meta.id=revisions.id`).run(id);
      if(remove)new Moderation(this.db).record(space,actor.id,String(row.user_id),'deleteMessage');
      this.db.exec('COMMIT');
    }catch(e){if(this.db.isTransaction)this.db.exec('ROLLBACK');throw e;}
    const updated=this.db.prepare(`${loadedMessage} WHERE m.id=?`).get(id)!;
    return message(updated);
  }

  public post(actor: Actor, spaceId: string, channelId: string, text: unknown, replyTo?:unknown) {
    this.authorize(actor, spaceId, channelId, true);
    if (typeof text !== 'string' || !text.trim()) throw Errors.invalidInput('不能发送空白消息');
    validText(text);
    if (text.length > 128 * 1024 || Buffer.byteLength(JSON.stringify({text})) > 384 * 1024) {
      throw Errors.invalidInput('请使用支持长消息分块的客户端发送，文字内容可以保留');
    }
    reserveSpace(this.db, Buffer.byteLength(text));
    const rate = this.posts.checkAndConsume(actor.id);
    if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
    if(replyTo!==undefined)this.find(spaceId,channelId,replyTo);
    return this.save(actor, spaceId, channelId, text,undefined,replyTo as number|undefined);
  }

  public async upload(authenticate: () => Actor, spaceId: string, channelId: string, req: IncomingMessage) {
    const result = await this.receive(authenticate, spaceId, channelId, req, false);
    if ('uploadId' in result) throw Errors.invalidInput('文件不完整');
    return result;
  }

  public status(actor:Actor, spaceId:string, channelId:string, id:string) {
    this.authorize(actor,spaceId,channelId,false);
    return this.parts.status(actor.id,spaceId,channelId,id);
  }
  public cancel(actor:Actor, spaceId:string, channelId:string, id:string) {
    this.authorize(actor,spaceId,channelId,false);
    this.parts.cancel(actor.id,spaceId,channelId,id);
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
    const busy = this.inFlight.get(actor.id) ?? 0;
    if (busy >= 2 || this.activeUploads >= MAX_ACTIVE_UPLOADS) throw Errors.rateLimited(2);
    const partQuota = this.partRate.checkAndConsume(actor.id);
    if (!partQuota.allowed) throw Errors.rateLimited(partQuota.retryAfterSeconds);
    const key = multipart ? req.headers['x-transfer-key'] : undefined;
    if (key !== undefined && (typeof key !== 'string' || !/^[a-f0-9]{32}$/.test(key))) throw Errors.invalidInput('传输标识无效');
    const id = multipart && req.headers['x-upload-id'];
    const total = multipart ? Number(req.headers['x-upload-size']) : Number(req.headers['content-length'] ?? 0);
    const offset = multipart ? Number(req.headers['x-upload-offset']) : 0;
    if (multipart && (!Number.isSafeInteger(total) || total < 1 ||
        !Number.isSafeInteger(offset) || offset < 0 || offset >= total || (!!id !== !!offset))) {
      throw Errors.invalidInput('传输进度无效');
    }
    if(!multipart && (req.headers['transfer-encoding'] || (!total && req.socket))) {
      throw Errors.invalidInput('请使用分块传输或提供文件大小');
    }
    let t: Transfer;
    const previous = key && this.db.prepare(`SELECT t.* FROM space_upload_receipts r JOIN space_transfers t
      ON r.transfer=t.id WHERE r.actor=? AND r.key=?`).get(actor.id,key);
    if (previous) {
      if(previous.space !== spaceId || previous.channel !== channelId || previous.total !== total ||
          (id && id !== previous.id)) throw Errors.invalidInput('上传内容不匹配');
      if (Number(previous.received) > offset) {
        let block: Buffer|undefined;
        for await (const data of buffers(req,true)) block=data;
        if (!block || !block.equals(await this.parts.get(String(previous.id),offset))) throw Errors.invalidInput('重传内容不一致');
        check();
        if(previous.touched === null) {
          const row = this.db.prepare(`SELECT m.*,f.name,f.mime_type,f.size_bytes FROM space_messages m JOIN space_files f ON f.id=m.attachment_id
            WHERE m.space_id=? AND m.channel_id=? AND m.attachment_id=?`).get(spaceId,channelId,String(previous.id));
          if (!row) throw Errors.roomNotFound();
          return message(row);
        }
        return {uploadId:String(previous.id),received:offset+block.length};
      }
    }
    if (previous || (id && typeof id === 'string')) {
      t = this.parts.resume(previous ? String(previous.id) : String(id), actor.id, spaceId, channelId, offset, total);
    } else {
      const name = multipart && req.headers['x-chat-text'] === '1' ? '' : fileName(req.headers['x-file-name']);
      const rate = (name ? this.uploads : this.posts).checkAndConsume(actor.id);
      if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
      t = this.parts.start(actor.id, spaceId, channelId, name, total);
      if (key) this.db.prepare('INSERT INTO space_upload_receipts VALUES(?,?,?)').run(actor.id,key,t.id);
    }
    this.activeUploads++;
    this.inFlight.set(actor.id,busy+1);
    const stop = () => req.destroy();
    const deadline = setTimeout(stop, multipart ? 60_000 : 15*60_000).unref();
    req.setTimeout?.(30_000,stop);
    try {
      let part: Buffer | undefined;
      for await (const data of buffers(req, multipart)) {
        check();
        if (multipart && t.received + data.length < total && data.length < partBytes - 3) {
          throw Errors.invalidInput('传输分块不完整');
        }
        if (!t.received && t.name) t.mime = detectMedia(data);
        // Hold a single part until EOF. An oversized request must never
        // advance its acknowledged offset or destroy earlier good blocks.
        if (multipart) part = data;
        else await this.parts.put(t, data,check);
      }
      if (part) await this.parts.put(t,part,check);
      if (t.received === offset) throw Errors.invalidInput('不能发送空文件');
      const current = check();
      if (multipart && t.received < total) return { uploadId: t.id, received: t.received };
      return this.save(current, spaceId, channelId, t.preview, t);
    } catch (error) {
      if (!multipart || !t.received) this.parts.discard(t);
      throw error;
    } finally {
      clearTimeout(deadline);
      req.off('timeout',stop);
      req.setTimeout?.(0);
      this.activeUploads--;
      const left = this.inFlight.get(actor.id)! - 1;
      if(left) this.inFlight.set(actor.id,left);
      else this.inFlight.delete(actor.id);
    }
  }

  private save(actor: Actor, spaceId: string, channelId: string, text: string, file?: Transfer, replyTo?:number) {
    const attachment = file ? {
      id: file.id, name: file.name || '长消息.txt', sizeBytes: file.received, mimeType: file.mime,
      ...(file.mime.startsWith('image/')?{preview:true}:{}),
    } : undefined;
    const createdAt = new Date().toISOString();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const { lastInsertRowid } = this.db.prepare(`
        INSERT INTO space_messages (space_id, channel_id, user_id, nickname, text, created_at, attachment_id)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(spaceId, channelId, actor.id, actor.nickname, text, createdAt, attachment?.id ?? null);
      if(replyTo)this.db.prepare('INSERT INTO space_message_meta(id,reply_to) VALUES (?,?)').run(lastInsertRowid,replyTo);
      if (!file) this.mentions(actor, spaceId, channelId, Number(lastInsertRowid), text);
      if (file && attachment) {
        this.parts.finish(file);
        this.db.prepare(`
          INSERT INTO space_files (id, name, mime_type, size_bytes, content) VALUES (?, ?, ?, ?, ?)
        `).run(attachment.id, attachment.name, attachment.mimeType, attachment.sizeBytes, Buffer.alloc(0));
      }
      this.db.exec('COMMIT');
      if(replyTo)return message(this.find(spaceId,channelId,Number(lastInsertRowid)));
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

  public async preview(res:ServerResponse,authenticate:()=>Actor,spaceId:string,channelId:string,fileId:string){
    const file=this.download(authenticate(),spaceId,channelId,fileId);
    if(!file.mimeType.startsWith('image/') || file.size>32*1024*1024)throw Errors.invalidInput('请另存原件查看');
    let data=this.thumbnails.get(fileId);
    if(!data){
      if(this.previews>=2)throw Errors.rateLimited(1);
      this.previews++;
      try{
        const bytes=Buffer.allocUnsafe(file.size);
        if(file.data.length)bytes.set(file.data);
        else for(let pos=0;pos<file.size;){
          this.authorize(authenticate(),spaceId,channelId,false);
          const block=await this.parts.get(fileId,pos);
          bytes.set(block,pos);
          pos+=block.length;
        }
        if(detectMedia(bytes)!==file.mimeType)throw Errors.invalidInput('图片格式有误');
        data=await sharp(bytes,{limitInputPixels:32_000_000,failOn:'error',pages:1})
          .autoOrient().resize(768,768,{fit:'inside',withoutEnlargement:true}).webp({quality:83}).toBuffer()
          .catch(()=>{throw Errors.invalidInput('无法生成缩略图');});
        if(data.length<512*1024){
          if(this.thumbnails.size>=24)this.thumbnails.delete(this.thumbnails.keys().next().value!);
          this.thumbnails.set(fileId,data);
        }
      }finally{this.previews--;}
    }
    this.download(authenticate(),spaceId,channelId,fileId);
    res.writeHead(200,{'Content-Type':'image/webp','Content-Length':data.length,'Cache-Control':'private, no-store','X-Content-Type-Options':'nosniff'});
    res.end(data);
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
      const chunk = await this.parts.get(fileId, offset);
      this.authorize(authenticate(),spaceId,channelId,false);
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
