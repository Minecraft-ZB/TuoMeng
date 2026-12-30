import { randomBytes, randomUUID, scrypt, timingSafeEqual } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';
import { SlidingWindowRateLimiter } from './security.js';

export type SpaceRole = 'member' | 'admin' | 'owner';
type Rule = SpaceRole | 'roles';
type Values = Record<string, unknown>;

interface ChannelRules {
  kind: 'voice' | 'text';
  access: Rule;
  roles: string[];
  writeAccess: Rule;
  writeRoles: string[];
  digest: string | null;
}

export function permits(role: SpaceRole, rule: Rule, identities: string[], accepted: string[]): boolean {
  if (role === 'owner' || rule === 'member') return true;
  if (rule === 'roles') return identities.some(name => accepted.includes(name));
  return role === 'admin' && rule === 'admin';
}

function rule(value: unknown): Rule {
  if (value === 'owner' || value === 'admin' || value === 'member' || value === 'roles') return value;
  throw Errors.invalidInput('请选择有效的身份权限');
}

function validateRoles(value: unknown, available?: string[]): string[] {
  if (!Array.isArray(value) || value.length > 24) throw Errors.invalidInput('最多设置 24 个身份');
  const seen = new Set<string>();
  return value.map(raw => {
    if (typeof raw !== 'string' || !raw.trim() || [...raw.trim()].length > 24 ||
        /[\u0000-\u001f\u007f]/.test(raw)) throw Errors.invalidInput('身份名需为 1～24 个字');
    const name = raw.trim();
    const key = name.toLowerCase();
    if (seen.has(key) || ['房主', '服主', '管理员', '成员', 'owner', 'admin', 'member'].includes(key)) {
      throw Errors.invalidInput('身份名不能重复或与内置身份相同');
    }
    if (available && !available.includes(name)) throw Errors.invalidInput('身份已更改，请刷新后再试');
    seen.add(key);
    return name;
  });
}

function checkPassword(raw: unknown): asserts raw is string {
  if (typeof raw !== 'string' || !raw.trim() || [...raw].length > 64 ||
      /[\u0000-\u001f\u007f]/.test(raw)) throw Errors.invalidInput('密码需为 1～64 个字符，不能只包含空白');
}

// The service runs on a small shared machine. Use async scrypt with a bounded
// queue, a random salt per password, and a fixed, versioned work factor.
export class SpacePasswords {
  private active = 0;
  private readonly attempts = new SlidingWindowRateLimiter(60_000, 10);

  private async derive(actorId: string, plain: string, salt: Buffer): Promise<Buffer> {
    const limit = this.attempts.checkAndConsume(actorId);
    if (!limit.allowed) throw Errors.rateLimited(limit.retryAfterSeconds);
    if (this.active >= 3) throw Errors.rateLimited(2);
    this.active++;
    try {
      return await new Promise<Buffer>((resolve, reject) => {
        scrypt(plain, salt, 32, { N: 16384, r: 8, p: 5 }, (error, key) => error ? reject(error) : resolve(key));
      });
    } finally {
      this.active--;
    }
  }

  async encode(actorId: string, plain: unknown): Promise<string | null> {
    if (plain === '') return null;
    checkPassword(plain);
    const salt = randomBytes(16);
    const key = await this.derive(actorId, plain, salt);
    return ['scrypt-v1', salt.toString('hex'), key.toString('hex')].join(':');
  }

  async verify(actorId: string, plain: unknown, digest: string, subject: string) {
    if (plain === undefined || plain === '') throw Errors.roomLocked('请输入' + subject + '密码');
    checkPassword(plain);
    const parsed = /^scrypt-v1:([a-f0-9]{32}):([a-f0-9]{64})$/.exec(digest);
    if (!parsed) throw Errors.internalError('密码状态异常，请联系房主重新设置');
    const key = await this.derive(actorId, plain, Buffer.from(parsed[1]!, 'hex'));
    if (!timingSafeEqual(key, Buffer.from(parsed[2]!, 'hex'))) throw Errors.roomLocked(subject + '密码不正确');
  }
}

export class SpacePolicy {
  readonly passwords = new SpacePasswords();

  constructor(private readonly db: DatabaseSync) {
    this.atomic(() => {
      db.exec(`
        CREATE TABLE IF NOT EXISTS space_settings (
          space_id TEXT PRIMARY KEY REFERENCES spaces(id) ON DELETE CASCADE,
          invite_role TEXT NOT NULL CHECK (invite_role IN ('member','admin','owner')),
          password_digest TEXT
        ) STRICT;
        CREATE TABLE IF NOT EXISTS space_visitors (
          space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
          actor_id TEXT NOT NULL,
          PRIMARY KEY (space_id, actor_id)
        ) STRICT;
        CREATE TRIGGER IF NOT EXISTS remember_space_visitor AFTER INSERT ON space_members BEGIN
          INSERT OR IGNORE INTO space_visitors (space_id, actor_id) VALUES (new.space_id, new.actor_id);
        END;
        CREATE TABLE IF NOT EXISTS space_roles (
          space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          PRIMARY KEY (space_id, name)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS space_member_roles (
          space_id TEXT NOT NULL, actor_id TEXT NOT NULL, name TEXT NOT NULL,
          FOREIGN KEY (space_id, actor_id) REFERENCES space_members(space_id, actor_id) ON DELETE CASCADE,
          FOREIGN KEY (space_id, name) REFERENCES space_roles(space_id, name) ON DELETE CASCADE,
          PRIMARY KEY (space_id, actor_id, name)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS channel_settings (
          space_id TEXT NOT NULL, channel_id TEXT NOT NULL,
          kind TEXT NOT NULL CHECK(kind IN ('text','voice')),
          access TEXT NOT NULL, roles TEXT NOT NULL,
          write_access TEXT NOT NULL, write_roles TEXT NOT NULL,
          password_digest TEXT,
          FOREIGN KEY (space_id, channel_id) REFERENCES space_channels(space_id, id) ON DELETE CASCADE,
          PRIMARY KEY (space_id, channel_id)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS channel_unlocks (
          space_id TEXT NOT NULL, channel_id TEXT NOT NULL, actor_id TEXT NOT NULL,
          FOREIGN KEY (space_id, channel_id) REFERENCES space_channels(space_id, id) ON DELETE CASCADE,
          FOREIGN KEY (space_id, actor_id) REFERENCES space_members(space_id, actor_id) ON DELETE CASCADE,
          PRIMARY KEY (space_id, channel_id, actor_id)
        ) STRICT;
      `);
      // A missing settings row marks an old space even if the previous
      // software created it after a rollback. Never resurrect deleted channels.
      const legacy = db.prepare('SELECT id FROM spaces WHERE id NOT IN (SELECT space_id FROM space_settings)').all();
      for (const row of legacy) {
        const spaceId = String(row.id);
        this.initialize(spaceId, 'owner', null);
        // Logical identities only. Older leaves without any surviving evidence
        // cannot be reconstructed, and nicknames never identify an account.
        db.prepare(`INSERT OR IGNORE INTO space_visitors(space_id, actor_id)
            SELECT space_id, actor_id FROM space_members WHERE space_id = ?
            UNION SELECT space_id, actor_id FROM space_permissions WHERE space_id = ?
            UNION SELECT space_id, user_id FROM space_messages WHERE space_id = ?`)
          .run(spaceId, spaceId, spaceId);
      }
    });
  }

  atomic<T>(update: () => T): T {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const result = update();
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      if (this.db.isTransaction) this.db.exec('ROLLBACK');
      throw error;
    }
  }

  initialize(spaceId: string, invite: SpaceRole, digest: string | null): void {
    this.db.prepare('INSERT INTO space_settings(space_id, invite_role, password_digest) VALUES (?, ?, ?)')
      .run(spaceId, invite, digest);
    const id = randomUUID();
    const existing = this.db.prepare('SELECT 1 FROM space_channels WHERE space_id = ? AND name = ?');
    let name = '闲聊';
    for (let n = 2; existing.get(spaceId, name); n++) name = '闲聊 ' + n;
    this.db.prepare('INSERT INTO space_channels(space_id, id, name) VALUES (?, ?, ?)').run(spaceId, id, name);
    this.saveChannel(spaceId, id, {
      kind: 'text', access: 'member', roles: [], writeAccess: 'member', writeRoles: [], digest: null,
    });
  }

  roles(spaceId: string, actorId?: string): string[] {
    const rows = actorId === undefined
      ? this.db.prepare('SELECT name FROM space_roles WHERE space_id = ? ORDER BY rowid').all(spaceId)
      : this.db.prepare('SELECT name FROM space_member_roles WHERE space_id = ? AND actor_id = ? ORDER BY rowid')
          .all(spaceId, actorId);
    return rows.map(row => String(row.name));
  }

  assign(spaceId: string, actorId: string, raw: unknown): void {
    const names = validateRoles(raw, this.roles(spaceId));
    this.atomic(() => {
      this.db.prepare('DELETE FROM space_member_roles WHERE space_id = ? AND actor_id = ?').run(spaceId, actorId);
      const add = this.db.prepare('INSERT INTO space_member_roles (space_id, actor_id, name) VALUES (?, ?, ?)');
      for (const name of names) add.run(spaceId, actorId, name);
    });
  }

  change(spaceId: string, body: Values, digest?: string | null): void {
    if (body.roles !== undefined) {
      const roles = validateRoles(body.roles);
      const current = this.roles(spaceId);
      const remove = current.filter(r => !roles.includes(r));
      if (remove.length) {
        for (const row of this.db.prepare('SELECT roles, write_roles FROM channel_settings WHERE space_id = ?').all(spaceId)) {
          const used = [...JSON.parse(String(row.roles)), ...JSON.parse(String(row.write_roles))];
          if (remove.some(r => used.includes(r))) throw Errors.invalidInput('该身份仍用于频道权限，请先调整相关频道');
        }
        const drop = this.db.prepare('DELETE FROM space_roles WHERE space_id = ? AND name = ?');
        for (const name of remove) drop.run(spaceId, name);
      }
      const add = this.db.prepare('INSERT OR IGNORE INTO space_roles(space_id, name) VALUES (?, ?)');
      for (const name of roles) add.run(spaceId, name);
    }
    if (body.inviteRole !== undefined) {
      const invite = rule(body.inviteRole);
      if (invite === 'roles') throw Errors.invalidInput('邀请权限请选择成员、管理员或房主');
      this.db.prepare('UPDATE space_settings SET invite_role = ? WHERE space_id = ?').run(invite, spaceId);
    }
    if (digest !== undefined) {
      this.db.prepare('UPDATE space_settings SET password_digest = ? WHERE space_id = ?').run(digest, spaceId);
    }
  }

  forget(spaceId: string, actorId: string) {
    this.db.prepare('DELETE FROM channel_unlocks WHERE space_id = ? AND actor_id = ?').run(spaceId, actorId);
    this.db.prepare('DELETE FROM space_member_roles WHERE space_id = ? AND actor_id = ?').run(spaceId, actorId);
  }

  unlock(spaceId: string, channelId: string, actorId: string) {
    this.db.prepare('INSERT OR IGNORE INTO channel_unlocks(space_id, channel_id, actor_id) VALUES (?, ?, ?)')
      .run(spaceId, channelId, actorId);
  }

  channel(spaceId: string, channelId: string): ChannelRules {
    const row = this.db.prepare('SELECT * FROM channel_settings WHERE space_id = ? AND channel_id = ?')
      .get(spaceId, channelId);
    return row ? {
      kind: row.kind as ChannelRules['kind'], access: rule(row.access), roles: JSON.parse(String(row.roles)),
      writeAccess: rule(row.write_access), writeRoles: JSON.parse(String(row.write_roles)),
      digest: row.password_digest as string | null,
    } : { kind: 'voice', access: 'member', roles: [], writeAccess: 'member', writeRoles: [], digest: null };
  }

  status(spaceId: string, channelId: string, actorId: string, role: SpaceRole) {
    const { digest, ...policy } = this.channel(spaceId, channelId);
    const roles = this.roles(spaceId, actorId);
    const allowed = permits(role, policy.access, roles, policy.roles);
    const canWrite = permits(role, policy.writeAccess, roles, policy.writeRoles);
    const unlocked = digest === null || role === 'owner' ||
      !!this.db.prepare('SELECT 1 FROM channel_unlocks WHERE space_id = ? AND channel_id = ? AND actor_id = ?')
        .get(spaceId, channelId, actorId);
    return { ...policy, locked: digest !== null, allowed, unlocked, canWrite };
  }

  prepareChannel(spaceId: string, channelId: string, body: Values, digest?: string | null): ChannelRules {
    const old = this.channel(spaceId, channelId);
    const kind = body.kind === undefined ? old.kind : body.kind;
    if ((kind !== 'voice' && kind !== 'text') || (body.action !== 'create' && kind !== old.kind)) {
      throw Errors.invalidInput('频道类型应为语音或文字，创建后不可更改');
    }
    const access = rule(body.access === undefined ? old.access : body.access);
    const writeAccess = rule(body.writeAccess === undefined ? old.writeAccess : body.writeAccess);
    const identities = this.roles(spaceId);
    const roles = access === 'roles'
      ? validateRoles(body.roles === undefined ? old.roles : body.roles, identities) : [];
    const writeRoles = writeAccess === 'roles'
      ? validateRoles(body.writeRoles === undefined ? old.writeRoles : body.writeRoles, identities) : [];
    if ((access === 'roles' && !roles.length) || (writeAccess === 'roles' && !writeRoles.length)) {
      throw Errors.invalidInput('为该频道至少选择一个身份');
    }
    return { kind, access, roles, writeAccess, writeRoles, digest: digest === undefined ? old.digest : digest };
  }

  saveChannel(spaceId: string, id: string, policy: ChannelRules, reset = false) {
    this.db.prepare(`INSERT INTO channel_settings
      (space_id, channel_id, kind, access, roles, write_access, write_roles, password_digest)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(space_id, channel_id) DO UPDATE SET
      access = excluded.access, roles = excluded.roles, write_access = excluded.write_access,
      write_roles = excluded.write_roles, password_digest = excluded.password_digest`)
      .run(spaceId, id, policy.kind, policy.access, JSON.stringify(policy.roles),
        policy.writeAccess, JSON.stringify(policy.writeRoles), policy.digest);
    if (reset) this.db.prepare('DELETE FROM channel_unlocks WHERE space_id = ? AND channel_id = ?').run(spaceId, id);
  }
}
