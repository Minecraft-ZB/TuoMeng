import { randomUUID } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import type { RequestEndpointContext, RoomJoinResult, RoomService } from './room-service.js';
import { generateInviteCode, timingSafeStringEqual } from './security.js';

export type Actor = { id: string; nickname: string };
export interface Space {
  id: string;
  name: string;
  role: 'owner' | 'member';
  inviteCode?: string;
  memberCount: number;
}

// Only persistent identity and membership belong in SQLite. Live calls are
// short-lived and use the same RoomService as the original temporary rooms.
export class SpaceService {
  private readonly pending = new Map<string, Promise<void>>();

  constructor(
    private readonly db: DatabaseSync,
    private readonly rooms: RoomService,
    private readonly config: ServerConfig,
  ) {
    db.exec(`
      CREATE TABLE IF NOT EXISTS spaces (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        owner_id TEXT NOT NULL,
        invite_code TEXT NOT NULL UNIQUE
      ) STRICT;
      CREATE TABLE IF NOT EXISTS space_members (
        space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
        actor_id TEXT NOT NULL,
        PRIMARY KEY (space_id, actor_id)
      ) STRICT;
      CREATE INDEX IF NOT EXISTS space_members_actor ON space_members(actor_id);
    `);
  }

  public list(actor: Actor): Space[] {
    return this.lookup(actor);
  }

  private lookup(actor: Actor, spaceId?: string): Space[] {
    const rows = this.db.prepare(`
      SELECT s.id, s.name, s.owner_id, s.invite_code,
             (SELECT count(*) FROM space_members WHERE space_id = s.id) AS member_count
      FROM space_members m JOIN spaces s ON s.id = m.space_id
      WHERE m.actor_id = ? AND (? IS NULL OR m.space_id = ?) ORDER BY m.rowid
    `).all(actor.id, spaceId ?? null, spaceId ?? null);
    return rows.map(row => ({
      id: String(row.id),
      name: String(row.name),
      memberCount: Number(row.member_count),
      ...(row.owner_id === actor.id
        ? { role: 'owner' as const, inviteCode: String(row.invite_code) }
        : { role: 'member' as const }),
    }));
  }

  private requireSpace(actor: Actor, spaceId: string): Space {
    const space = this.lookup(actor, spaceId)[0];
    if (!space) throw Errors.roomNotFound('服务器不存在或你尚未加入');
    return space;
  }

  private newInvite(previous?: string): string {
    const lookup = this.db.prepare('SELECT 1 FROM spaces WHERE invite_code = ?');
    for (let i = 0; i < 32; i++) {
      const candidate = generateInviteCode().replace(/^TM-/, 'TS-');
      if (candidate !== previous && !lookup.get(candidate)) return candidate;
    }
    throw Errors.internalError('暂时无法创建服务器邀请码，请稍后重试');
  }

  public create(actor: Actor, name: unknown, createSecret?: string): Space {
    if (this.config.roomCreateSecret &&
        (typeof createSecret !== 'string' ||
          !timingSafeStringEqual(createSecret, this.config.roomCreateSecret))) {
      throw Errors.createSecretRequired('创建服务器需要有效的创建口令');
    }
    if (typeof name !== 'string' || !name.trim() || [...name.trim()].length > 40 ||
        /[\u0000-\u001f\u007f]/.test(name)) {
      throw Errors.invalidInput('服务器名称需为 1～40 个字符，且不能包含控制字符');
    }
    const id = randomUUID();
    this.db.exec('BEGIN IMMEDIATE');
    try {
      this.db.prepare('INSERT INTO spaces (id, name, owner_id, invite_code) VALUES (?, ?, ?, ?)')
        .run(id, name.trim(), actor.id, this.newInvite());
      this.db.prepare('INSERT INTO space_members (space_id, actor_id) VALUES (?, ?)').run(id, actor.id);
      this.db.exec('COMMIT');
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
    return this.requireSpace(actor, id);
  }

  public join(actor: Actor, inviteCode: unknown): Space {
    if (typeof inviteCode !== 'string' || !inviteCode.trim()) {
      throw Errors.invalidInput('请输入服务器邀请码');
    }
    const space = this.db.prepare('SELECT id FROM spaces WHERE invite_code = ?')
      .get(inviteCode.trim().toUpperCase());
    if (!space) throw Errors.inviteInvalidOrRevoked('服务器邀请码无效或已更换');
    const id = String(space.id);
    this.db.prepare('INSERT OR IGNORE INTO space_members (space_id, actor_id) VALUES (?, ?)')
      .run(id, actor.id);
    return this.requireSpace(actor, id);
  }

  public rotate(actor: Actor, spaceId: string): Space {
    const space = this.requireSpace(actor, spaceId);
    if (space.role !== 'owner') throw Errors.forbiddenHostOnly('仅服主可以更换服务器邀请码');
    this.db.prepare('UPDATE spaces SET invite_code = ? WHERE id = ?')
      .run(this.newInvite(space.inviteCode), spaceId);
    return this.requireSpace(actor, spaceId);
  }

  public leave(actor: Actor, spaceId: string): void {
    const space = this.requireSpace(actor, spaceId);
    if (space.role === 'owner') throw Errors.invalidInput('服主暂时不能退出自己创建的服务器');
    this.db.prepare('DELETE FROM space_members WHERE space_id = ? AND actor_id = ?')
      .run(spaceId, actor.id);
    this.rooms.leaveSpaceVoice(spaceId, actor.id);
  }

  public async voice(actor: Actor, spaceId: string, ctx: RequestEndpointContext): Promise<RoomJoinResult> {
    // Serialize admissions for a single space. Concurrent first callers must
    // not start separate rooms while LiveKit is provisioning the first one.
    const previous = this.pending.get(spaceId) ?? Promise.resolve();
    const admission = previous.then(async () => {
      const space = this.requireSpace(actor, spaceId);
      const session = await this.rooms.enterSpaceVoice(spaceId, space.name, actor, ctx);
      // A leave may have happened while awaiting LiveKit.
      if (!this.db.prepare('SELECT 1 FROM space_members WHERE space_id = ? AND actor_id = ?')
          .get(spaceId, actor.id)) {
        this.rooms.leaveSpaceVoice(spaceId, actor.id);
        throw Errors.roomNotFound('你已退出该服务器');
      }
      return session;
    });
    const done = admission.then(() => {}, () => {});
    this.pending.set(spaceId, done);
    try {
      return await admission;
    } finally {
      if (this.pending.get(spaceId) === done) this.pending.delete(spaceId);
    }
  }
}
