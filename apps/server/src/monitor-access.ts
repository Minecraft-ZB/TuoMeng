import { randomBytes, createHash } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';

const lifetime = 8 * 3600_000;
export const digest = (value: string) => createHash('sha256').update(value).digest('hex');
export const alias = (value: string) => digest(value).slice(0, 10);
export const monitorFile = (identity: string) =>
  identity === ':memory:' ? identity : identity + '.monitor.sqlite';

// Operator access is deliberately independent of any server or channel role.
// Only the deployment CLI can pin an operator or issue a local console code.
export class MonitorAccess {
  private sessions = new Map<string, { until: number; owner: string }>();
  constructor(private db: DatabaseSync) {
    db.exec(`
      CREATE TABLE IF NOT EXISTS operator (slot INTEGER PRIMARY KEY CHECK(slot=1), owner TEXT NOT NULL) STRICT;
      CREATE TABLE IF NOT EXISTS login_code (hash TEXT PRIMARY KEY, owner TEXT NOT NULL, expires INTEGER NOT NULL) STRICT;
    `);
  }

  configure(account: string) {
    this.db
      .prepare('INSERT INTO operator VALUES(1,?) ON CONFLICT DO UPDATE SET owner=excluded.owner')
      .run(digest(account));
  }

  private owner() {
    return this.db.prepare('SELECT owner FROM operator WHERE slot=1').get()?.owner;
  }

  allowed(account: string) {
    return this.owner() === digest(account);
  }

  issue(account?: string) {
    if (account !== undefined && !this.allowed(account))
      throw Errors.forbiddenHostOnly('仅服务运维账号可访问');
    const code = randomBytes(24).toString('base64url');
    const owner = this.owner();
    if (typeof owner !== 'string') throw Errors.forbiddenHostOnly('尚未配置运维账号');
    this.db.prepare('DELETE FROM login_code WHERE expires<=?').run(Date.now());
    this.db.prepare('INSERT INTO login_code VALUES(?,?,?)').run(digest(code), owner, Date.now() + 180_000);
    return code;
  }

  exchange(code: unknown) {
    if (typeof code !== 'string' || !/^[\w-]{32}$/.test(code))
      throw Errors.unauthorized('请重新打开运行监控');
    const row = this.db
      .prepare('DELETE FROM login_code WHERE hash=? RETURNING owner,expires')
      .get(digest(code));
    const now = Date.now();
    if (!row || Number(row.expires) <= now || row.owner !== this.owner()) {
      throw Errors.unauthorized('登录码已使用或已过期，请重新打开运行监控');
    }
    for (const [key, s] of this.sessions)
      if (s.until <= now || this.sessions.size >= 32) this.sessions.delete(key);
    const token = randomBytes(32).toString('base64url');
    const expiresAt = now + lifetime;
    this.sessions.set(digest(token), { until: expiresAt, owner: String(row.owner) });
    return { token, expiresAt };
  }

  verify(token: string, logout = false) {
    const key = digest(token);
    const grant = this.sessions.get(key);
    if (logout) this.sessions.delete(key);
    if (!grant || grant.until <= Date.now() || grant.owner !== this.owner()) {
      this.sessions.delete(key);
      throw Errors.unauthorized('请通过托梦运行监控重新登录');
    }
  }
}
