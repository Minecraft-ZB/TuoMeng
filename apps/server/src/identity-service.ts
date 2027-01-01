import { createHash, randomBytes, randomInt } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';
import type { SocialProvider } from './social-provider.js';

export interface UserIdentity {
  id: string;
  nickname: string;
  avatarVersion?: string;
}

export interface LoginResult {
  user: UserIdentity;
  token: string;
}

const ATTEMPT_TTL_MS = 5 * 60 * 1000;
const SESSION_TTL_MS = 30 * 24 * 60 * 60 * 1000;
const MAX_ATTEMPTS = 256;

interface Attempt {
  provider: SocialProvider;
  state: string;
  expiresAt: number;
  result?: { subjectHash: string; nickname: string } | 'failed';
}

function digest(value: string): string {
  return createHash('sha256').update(value).digest('hex');
}

function loginExpired() {
  return Errors.unauthorized('登录请求已失效，请重新登录');
}

function validNickname(value: unknown): value is string {
  return typeof value === 'string' && !!value.trim() &&
    [...value.trim()].length <= 24 && !/[\u0000-\u001F\u007F]/.test(value);
}

/** The browser only receives state. The application alone holds the separate poll token. */
export class IdentityService {
  private readonly db: DatabaseSync;
  private readonly providers: SocialProvider[];
  private readonly now: () => number;
  private readonly pending = new Map<string, Attempt>();
  private readonly callbacks = new Map<string, Attempt>();

  constructor(db: DatabaseSync, providers: SocialProvider[], now: () => number = Date.now) {
    this.db = db;
    this.providers = providers;
    this.now = now;
    db.exec(`
      CREATE TABLE IF NOT EXISTS identity_users (
        id TEXT PRIMARY KEY,
        nickname TEXT NOT NULL,
        subject_hash TEXT UNIQUE
      ) STRICT;
      CREATE TABLE IF NOT EXISTS user_avatars (
        owner_id TEXT PRIMARY KEY REFERENCES identity_users(id) ON DELETE CASCADE,
        version TEXT NOT NULL,
        content BLOB NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS identity_sessions (
        token_hash TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES identity_users(id) ON DELETE CASCADE,
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS identity_expiry ON identity_sessions(expires_at);
      -- Devices outlive access sessions. Expiration cleanup must not delete them.
      CREATE TABLE IF NOT EXISTS identity_devices (
        device_hash TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES identity_users(id) ON DELETE CASCADE,
        session_hash TEXT NOT NULL UNIQUE
      ) STRICT;
      CREATE TABLE IF NOT EXISTS identity_recovery_notice (
        user_id TEXT PRIMARY KEY REFERENCES identity_users(id) ON DELETE CASCADE,
        used_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS identity_recovery (
        user_id TEXT PRIMARY KEY REFERENCES identity_users(id) ON DELETE CASCADE,
        code_hash TEXT NOT NULL UNIQUE
      ) STRICT;
    `);
  }

  start(provider: unknown): { authorizationUrl: string; pollToken: string } {
    const target = this.providers.find((item) => item.name === provider);
    if (!target) throw Errors.invalidInput('当前服务未启用此登录方式');
    const now = this.now();
    for (const [key, attempt] of this.pending) {
      if (attempt.expiresAt <= now) {
        this.pending.delete(key);
        this.callbacks.delete(attempt.state);
      }
    }
    if (this.pending.size >= MAX_ATTEMPTS) throw Errors.rateLimited(30);
    const state = randomBytes(16).toString('hex');
    const pollToken = randomBytes(32).toString('base64url');
    const authorizationUrl = target.authorizationUrl(state);
    const attempt: Attempt = { provider: target, state, expiresAt: now + ATTEMPT_TTL_MS };
    this.pending.set(digest(pollToken), attempt);
    this.callbacks.set(state, attempt);
    return { authorizationUrl, pollToken };
  }

  private consumeCallback(provider: string, state: string): Attempt {
    const attempt = this.callbacks.get(state);
    if (!attempt || attempt.provider.name !== provider || attempt.expiresAt <= this.now()) {
      throw loginExpired();
    }
    // Consume before any network I/O so concurrent callbacks cannot exchange twice.
    this.callbacks.delete(state);
    return attempt;
  }

  async complete(provider: string, state: string, code: string): Promise<void> {
    const attempt = this.consumeCallback(provider, state);
    try {
      if (!code || !code.trim() || code.length > 2048) throw loginExpired();
      const { subject, nickname } = await attempt.provider.exchange(code);
      if (!subject?.trim() || attempt.expiresAt <= this.now()) throw loginExpired();
      attempt.result = {
        subjectHash: digest(provider + '\0' + subject),
        nickname: validNickname(nickname) ? nickname.trim() : '梦友' + randomInt(1000, 10000),
      };
    } catch {
      attempt.result = 'failed';
      throw Errors.unauthorized('授权未完成，请重新登录');
    }
  }

  cancel(provider: string, state: string): void {
    this.consumeCallback(provider, state).result = 'failed';
  }

  poll(pollToken: unknown): LoginResult | null {
    if (typeof pollToken !== 'string' || pollToken.length !== 43) throw loginExpired();
    const key = digest(pollToken);
    const attempt = this.pending.get(key);
    if (!attempt) throw loginExpired();
    if (attempt.expiresAt <= this.now()) {
      this.pending.delete(key);
      this.callbacks.delete(attempt.state);
      throw loginExpired();
    }
    if (!attempt.result) return null;
    this.pending.delete(key);
    if (attempt.result === 'failed') throw Errors.unauthorized('授权已取消或失败，请重新登录');
    return this.issue(attempt.result.nickname, attempt.result.subjectHash);
  }

  /** The caller only enables this for local testing. Display names never identify accounts. */
  local(nickname: unknown): LoginResult {
    if (!validNickname(nickname)) throw Errors.invalidInput('请填写 1 到 24 个字符的昵称');
    return this.issue(nickname.trim(), null);
  }

  rename(userId: string, nickname: unknown): UserIdentity {
    if (!validNickname(nickname)) throw Errors.invalidInput('请填写 1 到 24 个字符的昵称');
    const value = nickname.trim();
    const result = this.db.prepare('UPDATE identity_users SET nickname = ? WHERE id = ?').run(value, userId);
    if (result.changes !== 1) throw loginExpired();
    return this.profile(userId, value);
  }

  private profile(id: string, nickname: string): UserIdentity {
    const row = this.db.prepare('SELECT version FROM user_avatars WHERE owner_id = ?').get(id);
    return { id, nickname, ...(row ? { avatarVersion: String(row.version) } : {}) };
  }

  private issue(nickname: string, subjectHash: string | null): LoginResult {
    // NULL is distinct, so local users get a fresh ID. Preserve the chosen nickname on re-login.
    const row = this.db.prepare(`
      INSERT INTO identity_users(id, nickname, subject_hash) VALUES (?, ?, ?)
      ON CONFLICT(subject_hash) DO UPDATE SET subject_hash = excluded.subject_hash
      RETURNING id, nickname
    `).get('u_' + randomBytes(16).toString('hex'), nickname, subjectHash);
    if (!row || typeof row.id !== 'string' || typeof row.nickname !== 'string') throw Errors.internalError();
    return this.session({ id: row.id, nickname: row.nickname });
  }

  private session(user: UserIdentity): LoginResult {
    const now = this.now();
    const token = randomBytes(32).toString('base64url');
    this.db.prepare('DELETE FROM identity_sessions WHERE expires_at <= ?').run(now);
    this.db.prepare(
      'INSERT INTO identity_sessions(token_hash, user_id, expires_at) VALUES (?, ?, ?)',
    ).run(digest(token), user.id, now + SESSION_TTL_MS);
    return { user: this.profile(user.id, user.nickname), token };
  }

  private localActor(token: string): UserIdentity {
    const user = this.authenticate(token);
    if (!this.db.prepare('SELECT 1 FROM identity_users WHERE id = ? AND subject_hash IS NULL').get(user.id)) {
      throw Errors.invalidInput('第三方账号请使用原来的登录方式。');
    }
    return user;
  }

  // Enroll the existing session, including valid pre-upgrade local accounts.
  // A retry replaces the single key for this session, never another device.
  remember(token: string): { deviceKey: string } {
    const user = this.localActor(token);
    const deviceKey = 'dk_' + randomBytes(32).toString('base64url');
    this.db.prepare(`
      INSERT INTO identity_devices(device_hash, user_id, session_hash) VALUES (?, ?, ?)
      ON CONFLICT(session_hash) DO UPDATE SET device_hash = excluded.device_hash
    `).run(digest(deviceKey), user.id, digest(token));
    return { deviceKey };
  }

  renew(deviceKey: string): LoginResult {
    if (!/^dk_[A-Za-z0-9_-]{43}$/.test(deviceKey)) throw loginExpired();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const hash = digest(deviceKey);
      const row = this.db.prepare(`
        SELECT u.id, u.nickname, d.session_hash FROM identity_devices d
        JOIN identity_users u ON u.id = d.user_id
        WHERE d.device_hash = ? AND u.subject_hash IS NULL
      `).get(hash);
      if (!row) throw loginExpired();
      this.db.prepare('DELETE FROM identity_sessions WHERE token_hash = ?').run(String(row.session_hash));
      const login = this.session({ id: String(row.id), nickname: String(row.nickname) });
      this.db.prepare('UPDATE identity_devices SET session_hash = ? WHERE device_hash = ?')
        .run(digest(login.token), hash);
      this.db.exec('COMMIT');
      return login;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  rotateRecovery(token: string): { recoveryCode: string } {
    const user = this.localActor(token);
    const code = randomBytes(16).toString('hex').toUpperCase();
    this.db.prepare(`
      INSERT INTO identity_recovery(user_id, code_hash) VALUES (?, ?)
      ON CONFLICT(user_id) DO UPDATE SET code_hash = excluded.code_hash
    `).run(user.id, digest('recovery:' + code));
    return { recoveryCode: 'DLR-' + code.match(/.{4}/g)!.join('-') };
  }

  recover(value: unknown): LoginResult {
    const code = typeof value === 'string' && value.length <= 100
      ? value.replace(/[\s-]/g, '').toUpperCase() : '';
    const row = /^DLR[A-F0-9]{32}$/.test(code) && this.db.prepare(`
      SELECT u.id, u.nickname FROM identity_recovery r
      JOIN identity_users u ON u.id = r.user_id
      WHERE r.code_hash = ? AND u.subject_hash IS NULL
    `).get(digest('recovery:' + code.slice(3)));
    if (!row) throw Errors.unauthorized('恢复码无效、已使用或已更换，请重新生成。');
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const consumed=this.db.prepare('DELETE FROM identity_recovery WHERE user_id=? AND code_hash=?').run(String(row.id),digest('recovery:' + code.slice(3)));
      if(!consumed.changes)throw Errors.unauthorized('恢复码已使用');
      this.db.prepare('INSERT OR REPLACE INTO identity_recovery_notice VALUES(?,?)').run(String(row.id),this.now());
      const result=this.session({ id: String(row.id), nickname: String(row.nickname) });
      this.db.exec('COMMIT');
      return result;
    } catch(e) {
      this.db.exec('ROLLBACK');
      throw e;
    }
  }

  sessions(token:string, remove?:unknown): {recoveredAt?:number,devices:{id:string,current:boolean,created:number}[]} {
    const user=this.authenticate(token);
    const current=digest(token);
    const rows=this.db.prepare(`SELECT s.token_hash AS key,s.expires_at FROM identity_sessions s
      WHERE user_id=? AND expires_at>? UNION ALL SELECT d.session_hash AS key,0 AS expires_at FROM identity_devices d
      WHERE d.user_id=? AND NOT EXISTS (SELECT 1 FROM identity_sessions s WHERE s.token_hash=d.session_hash AND s.expires_at>?)`)
      .all(user.id,this.now(),user.id,this.now());
    const publicId=(key:string)=>digest('manage-device:'+key).slice(0,24);
    if(remove!==undefined){
      const revoke=rows.filter(r=>r.key!==current && (remove==='others'||publicId(String(r.key))===remove));
      if(!revoke.length && remove!=='others')throw Errors.invalidInput('该设备的登录已变化，请刷新');
      this.db.exec('BEGIN IMMEDIATE');
      try {
        for(const row of revoke){
          this.db.prepare('DELETE FROM identity_sessions WHERE user_id=? AND token_hash=?').run(user.id,row.key!);
          this.db.prepare('DELETE FROM identity_devices WHERE user_id=? AND session_hash=?').run(user.id,row.key!);
        }
        this.db.prepare('DELETE FROM identity_recovery WHERE user_id=?').run(user.id);
        this.db.exec('COMMIT');
      }catch(e){this.db.exec('ROLLBACK');throw e;}
      return this.sessions(token) as {devices:{id:string,current:boolean,created:number}[]};
    }
    const notice=this.db.prepare('SELECT used_at FROM identity_recovery_notice WHERE user_id=?').get(user.id);
    return {...(notice?{recoveredAt:Number(notice.used_at)}:{}),devices: rows.map(r=>({id:publicId(String(r.key)),current:r.key===current,
        created:r.expires_at?Number(r.expires_at)-SESSION_TTL_MS:0}))};
  }

  authenticate(token: string): UserIdentity {
    if (typeof token !== 'string' || token.length !== 43) throw loginExpired();
    const row = this.db.prepare(`
      SELECT u.id, u.nickname, a.version FROM identity_sessions s
      JOIN identity_users u ON s.user_id = u.id
      LEFT JOIN user_avatars a ON a.owner_id = u.id
      WHERE s.token_hash = ? AND s.expires_at > ?
    `).get(digest(token), this.now());
    if (!row) throw Errors.unauthorized('登录状态已过期，请重新登录');
    return {
      id: String(row.id), nickname: String(row.nickname),
      ...(row.version ? { avatarVersion: String(row.version) } : {}),
    };
  }

  logout(token: string): void {
    if (!/^(?:dk_)?[A-Za-z0-9_-]{43}$/.test(token)) return;
    const hash = digest(token);
    if (!this.db.prepare(`
      SELECT 1 FROM identity_sessions WHERE token_hash = ?
      UNION ALL SELECT 1 FROM identity_devices WHERE device_hash = ? OR session_hash = ? LIMIT 1
    `).get(hash, hash, hash)) return;
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const device = this.db.prepare(
        'DELETE FROM identity_devices WHERE device_hash = ? OR session_hash = ? RETURNING session_hash',
      ).get(hash, hash);
      this.db.prepare('DELETE FROM identity_sessions WHERE token_hash = ?')
        .run(device ? String(device.session_hash) : hash);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }
}
