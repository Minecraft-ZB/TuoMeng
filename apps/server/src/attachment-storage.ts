import { createHash, randomUUID } from 'node:crypto';
import { mkdir, readFile, writeFile, link, unlink, readdir, stat } from 'node:fs/promises';
import { join } from 'node:path';
import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';

export const checksum = (bytes: Uint8Array) => createHash('sha256').update(bytes).digest('hex');

// Only application-generated digests are used for paths. The committed
// SQLite reference, never the presence of bytes, grants access.
export class AttachmentStorage {
  readonly root: string | undefined;
  constructor(private db: DatabaseSync) {
    const path = db.location();
    if (path) this.root = path + '.blocks';
    db.exec(`CREATE TABLE IF NOT EXISTS space_file_blocks (
      transfer TEXT NOT NULL REFERENCES space_transfers(id) ON DELETE CASCADE,
      pos INTEGER NOT NULL, digest TEXT NOT NULL, size INTEGER NOT NULL,
      PRIMARY KEY (transfer, pos)
    ) STRICT, WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS file_block_lookup ON space_file_blocks(digest);`);
  }
  private path(hash: string) {
    if (!this.root || !/^[0-9a-f]{64}$/.test(hash)) throw Errors.roomNotFound('找不到附件');
    return join(this.root, hash.slice(0, 2), hash);
  }
  async stage(bytes: Uint8Array) {
    if (!this.root) return;
    const hash = checksum(bytes);
    const path = this.path(hash);
    await mkdir(join(this.root, hash.slice(0, 2)), {recursive:true, mode:0o700});
    const temp = path + '.' + randomUUID() + '.part';
    try {
      await writeFile(temp, bytes, { flag:'wx', mode:0o600, flush:true });
      try { await link(temp,path); }
      catch (e) { if ((e as NodeJS.ErrnoException).code !== 'EEXIST') throw e; }
      await this.read(hash,bytes.byteLength);
      return hash;
    } finally {
      await unlink(temp).catch(e => { if(e.code !== 'ENOENT') throw e; });
    }
  }
  async read(hash: string, length: number) {
    const bytes = await readFile(this.path(hash));
    if (bytes.length !== length || hash !== checksum(bytes)) throw Errors.roomNotFound('附件校验失败，请联系管理员');
    return bytes;
  }
  record(id: string, offset: number, bytes: Uint8Array, hash?: string) {
    if (!hash) this.db.prepare('INSERT INTO space_file_parts VALUES(?,?,?)').run(id,offset,bytes);
    else this.db.prepare('INSERT INTO space_file_blocks VALUES(?,?,?,?)').run(id,offset,hash,bytes.length);
  }
  // Run exclusively offline. A crash leaves each block in either a readable
  // inline row or a verified file. The same command can safely be restarted.
  async convert(direction: 'external'|'inline'|'verify') {
    if (!this.root) throw new Error('需要文件数据库');
    const external = direction === 'external';
    const table = external ? 'space_file_parts' : 'space_file_blocks';
    let id = '', pos = -1, count = 0;
    for (;;) {
      const row = this.db.prepare(`SELECT * FROM ${table} WHERE (transfer,pos) > (?,?) ORDER BY transfer,pos LIMIT 1`).get(id,pos);
      if (!row) break;
      id = String(row.transfer);
      pos = Number(row.pos);
      const bytes = external ? row.content as Uint8Array : await this.read(String(row.digest),Number(row.size));
      if (direction !== 'verify') {
        const hash = external ? await this.stage(bytes) : undefined;
        this.db.exec('BEGIN IMMEDIATE');
        try {
          this.record(id,pos,bytes,hash);
          this.db.prepare(`DELETE FROM ${table} WHERE transfer=? AND pos=?`).run(id,pos);
          this.db.exec('COMMIT');
        } catch (e) {
          if (this.db.isTransaction) this.db.exec('ROLLBACK');
          throw e;
        }
      }
      count++;
    }
    return count;
  }
  private writers = 0;
  private removing?: Promise<void>;
  // A reused block may be older than the grace period. Never unlink it
  // between linking the file and committing the corresponding reference.
  async whileWriting<T>(work: () => Promise<T>): Promise<T> {
    this.writers++;
    try {
      if (this.removing) await this.removing;
      return await work();
    } finally {
      this.writers--;
    }
  }

  // Leave a grace period for interrupted writes and backup snapshots.
  async collect(graceMs = 24*3600000) {
    if (!this.root) return 0;
    const before = Date.now()-graceMs;
    let count=0;
    for(const dir of await readdir(this.root,{withFileTypes:true}).catch(e=>{if (e.code==='ENOENT')return []; throw e;})){
      if (!dir.isDirectory() || !/^[a-f0-9]{2}$/.test(dir.name)) continue;
      const base=join(this.root,dir.name);
      for (const item of await readdir(base,{withFileTypes:true})) {
        if(!item.isFile() || !/^[a-f0-9]{64}(?:\.[a-f0-9-]{36}\.part)?$/.test(item.name)) continue;
        const path=join(base,item.name);
        const info = await stat(path).catch(error => {
          if (error.code !== 'ENOENT') throw error;
          return undefined;
        });
        if (!info || info.mtimeMs >= before || this.writers || this.removing) continue;
        if (!this.db.isOpen) return count;
        if(!this.db.prepare('SELECT 1 FROM space_file_blocks WHERE digest=? LIMIT 1').get(item.name)){
          this.removing = unlink(path);
          try { await this.removing; count++; }
          finally { this.removing = undefined; }
        }
      }
    }
    return count;
  }
}
