import { createHash, randomBytes, randomInt } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';
import type { SocialProvider } from './social-provider.js';

export interface UserIdentity {
  id: string;
  nickname: string;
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
      CREATE TABLE IF NOT EXISTS identity_sessions (
        token_hash TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES identity_users(id) ON DELETE CASCADE,
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE INDEX IF NOT EXISTS identity_expiry ON identity_sessions(expires_at);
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
    return { id: userId, nickname: value };
  }

  private issue(nickname: string, subjectHash: string | null): LoginResult {
    const now = this.now();
    const token = randomBytes(32).toString('base64url');
    // NULL is distinct, so local users get a fresh ID. Preserve the chosen nickname on re-login.
    const row = this.db.prepare(`
      INSERT INTO identity_users(id, nickname, subject_hash) VALUES (?, ?, ?)
      ON CONFLICT(subject_hash) DO UPDATE SET subject_hash = excluded.subject_hash
      RETURNING id, nickname
    `).get('u_' + randomBytes(16).toString('hex'), nickname, subjectHash);
    if (!row || typeof row.id !== 'string' || typeof row.nickname !== 'string') throw Errors.internalError();
    this.db.prepare('DELETE FROM identity_sessions WHERE expires_at <= ?').run(now);
    this.db.prepare(
      'INSERT INTO identity_sessions(token_hash, user_id, expires_at) VALUES (?, ?, ?)',
    ).run(digest(token), row.id, now + SESSION_TTL_MS);
    return { user: { id: row.id, nickname: row.nickname }, token };
  }

  authenticate(token: string): UserIdentity {
    if (typeof token !== 'string' || token.length !== 43) throw loginExpired();
    const row = this.db.prepare(`
      SELECT u.id, u.nickname FROM identity_sessions s
      JOIN identity_users u ON s.user_id = u.id
      WHERE s.token_hash = ? AND s.expires_at > ?
    `).get(digest(token), this.now());
    if (!row) throw Errors.unauthorized('登录状态已过期，请重新登录');
    return { id: String(row.id), nickname: String(row.nickname) };
  }

  logout(token: string): void {
    this.db.prepare('DELETE FROM identity_sessions WHERE token_hash = ?').run(digest(token));
  }
}
