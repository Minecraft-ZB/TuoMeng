import { Moderation } from './moderation.js';
import { randomUUID } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import type { RequestEndpointContext, RoomJoinResult, RoomService } from './room-service.js';
import { generateInviteCode, timingSafeStringEqual } from './security.js';
import { SpaceChat } from './space-chat.js';
import { permits, SpacePolicy, type SpaceRole } from './space-policy.js';

export type Actor = { id: string; nickname: string };
export interface Space {
  id: string;
  name: string;
  avatarVersion?: string;
  role: 'owner' | 'admin' | 'member';
  inviteCode?: string;
  joinId?: string;
  inviteRole: SpaceRole;
  locked: boolean;
  totalMembers: number;
  memberCount: number;
}

const DEFAULT_CHANNEL = 'default';
type Action = Record<string, unknown>;

// Persistent channels and policy survive restarts. Call membership and
// pending moves always belong to a particular live RoomService participant.
export class SpaceService {
  private readonly pending = new Map<string, Promise<void>>();
  private readonly policy: SpacePolicy;
  private readonly moderation: Moderation;
  public readonly chat: SpaceChat;

  constructor(
    private readonly db: DatabaseSync,
    private readonly rooms: RoomService,
    private readonly config: ServerConfig,
  ) {
    db.exec(`
      PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS spaces (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        owner_id TEXT NOT NULL,
        invite_code TEXT NOT NULL UNIQUE
      ) STRICT;
      CREATE TABLE IF NOT EXISTS space_avatars (
        owner_id TEXT PRIMARY KEY REFERENCES spaces(id) ON DELETE CASCADE,
        version TEXT NOT NULL,
        content BLOB NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS space_members (
        space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
        actor_id TEXT NOT NULL,
        PRIMARY KEY (space_id, actor_id)
      ) STRICT;
      CREATE INDEX IF NOT EXISTS space_members_actor ON space_members(actor_id);
      CREATE TABLE IF NOT EXISTS space_channels (
        space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
        id TEXT NOT NULL,
        name TEXT NOT NULL,
        PRIMARY KEY (space_id, id),
        UNIQUE (space_id, name COLLATE NOCASE)
      ) STRICT;
      INSERT OR IGNORE INTO space_channels (space_id, id, name)
        SELECT id, 'default', '大厅' FROM spaces;
      CREATE TABLE IF NOT EXISTS space_permissions (
        space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
        actor_id TEXT NOT NULL,
        admin INTEGER NOT NULL DEFAULT 0,
        voice_muted INTEGER NOT NULL DEFAULT 0,
        text_muted INTEGER NOT NULL DEFAULT 0,
        blocked INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (space_id, actor_id)
      ) STRICT;
      CREATE VIEW IF NOT EXISTS space_roster AS
        SELECT m.space_id, m.actor_id, m.rowid AS joined,
          CASE WHEN s.owner_id = m.actor_id THEN 'owner'
               WHEN p.admin = 1 THEN 'admin' ELSE 'member' END AS role,
          coalesce(p.voice_muted, 0) AS voice_muted,
          coalesce(p.text_muted, 0) AS text_muted,
          coalesce(p.blocked, 0) AS blocked
        FROM space_members m JOIN spaces s ON s.id = m.space_id
        LEFT JOIN space_permissions p ON p.space_id = m.space_id AND p.actor_id = m.actor_id;
    `);
    if (!db.prepare("SELECT 1 FROM pragma_table_info('space_permissions') WHERE name='deafened'").get()) {
      db.exec('ALTER TABLE space_permissions ADD COLUMN deafened INTEGER NOT NULL DEFAULT 0');
    }
    this.moderation = new Moderation(db);
    this.chat = new SpaceChat(db, (actor, spaceId, channelId, write) => {
      const member = this.requireMember(spaceId, actor.id);
      const channel = this.authorizeChannel(spaceId, channelId, actor.id, member.role as SpaceRole);
      if (channel.kind !== 'text') throw Errors.invalidInput('语音频道只用于通话，请到文字频道收发消息和文件');
      const textMuted = Boolean(member.text_muted) || !channel.canWrite;
      if (write && textMuted) throw Errors.forbiddenHostOnly('你没有权限在该频道发送消息或附件');
      return { textMuted, moderate:member.role!=='member' };
    });
    this.policy = new SpacePolicy(db);
    rooms.onSpaceMute = async (spaceId, host, target, muted) => {
      await this.changeMember({ id: host.clientId, nickname: host.nickname }, spaceId,
        { action: 'voiceMute', userId: target.clientId, enabled: muted });
    };
  }

  public restoreSeat(spaceId: string, channelId: string, actorId: string) {
    const current = this.requireMember(spaceId, actorId);
    const channel = this.authorizeChannel(spaceId, channelId, actorId, current.role as SpaceRole, true);
    const profile = this.db.prepare('SELECT nickname FROM identity_users WHERE id = ?').get(actorId);
    if (!profile) throw Errors.roomNotFound();
    return {
      roomName: channel.name, nickname: String(profile.nickname),
      role: current.role === 'owner' ? 'host' as const : 'member' as const,
      isHostMuted: !!current.voice_muted || !channel.canWrite,
      textMuted: !!current.text_muted || !channel.canWrite,
      deafened: !!current.deafened,
    };
  }

  public list(actor: Actor): Space[] {
    return this.lookup(actor);
  }

  private lookup(actor: Actor, spaceId?: string): Space[] {
    const rows = this.db.prepare(`
      SELECT s.id, s.name, m.role, s.invite_code, a.invite_role, a.password_digest IS NOT NULL AS locked, i.version,
             (SELECT count(*) FROM space_visitors WHERE space_id = s.id) AS visitor_count,
             (SELECT count(*) FROM space_roster WHERE space_id = s.id AND blocked = 0) AS member_count
      FROM space_roster m JOIN spaces s ON s.id = m.space_id
      JOIN space_settings a ON a.space_id = s.id
      LEFT JOIN space_avatars i ON i.owner_id = s.id
      WHERE m.actor_id = ? AND m.blocked = 0 AND (? IS NULL OR m.space_id = ?) ORDER BY m.joined
    `).all(actor.id, spaceId ?? null, spaceId ?? null);
    return rows.map(row => ({
      id: String(row.id),
      name: String(row.name),
      ...(row.version ? { avatarVersion: String(row.version) } : {}),
      memberCount: Number(row.member_count),
      totalMembers: Number(row.visitor_count),
      locked: !!row.locked,
      inviteRole: row.invite_role as SpaceRole,
      role: row.role as Space['role'],
      ...(permits(row.role as SpaceRole, row.invite_role as SpaceRole, [], []) ? { joinId: String(row.invite_code) } : {}),
      ...(row.role === 'owner' ? { inviteCode: String(row.invite_code) } : {}),
    }));
  }

  private requireSpace(actor: Actor, spaceId: string): Space {
    this.requireMember(spaceId, actor.id);
    const space = this.lookup(actor, spaceId)[0];
    if (!space) throw Errors.roomNotFound('服务器不存在或你尚未加入');
    return space;
  }

  private requireMember(spaceId: string, actorId: string, allowBlocked = false) {
    const row = this.db.prepare('SELECT * FROM space_roster WHERE space_id = ? AND actor_id = ?')
      .get(spaceId, actorId);
    if (!row) throw Errors.roomNotFound('服务器不存在或你尚未加入');
    if (row.blocked && !allowBlocked) throw Errors.participantKicked('你已被此服务器拉黑');
    const deafened = this.db.prepare('SELECT deafened FROM space_permissions WHERE space_id=? AND actor_id=?').get(spaceId,actorId)?.deafened;
    return { ...row, deafened, role: row.role, voice_muted: row.voice_muted, text_muted: row.text_muted, blocked:row.blocked };
  }

  public authorizeAvatar(actor: Actor, spaceId: string, memberId: string | undefined, write: boolean) {
    const current = this.requireMember(spaceId, actor.id);
    if (memberId !== undefined) {
      if (write) throw Errors.forbiddenHostOnly('只能修改自己的头像');
      if (current.role !== 'member' &&
          this.db.prepare('SELECT 1 FROM space_visitors WHERE space_id=? AND actor_id=?').get(spaceId,memberId)) return;
      this.requireMember(spaceId, memberId);
    } else if (write && current.role !== 'owner') {
      throw Errors.forbiddenHostOnly('只有房主可以修改服务器头像');
    }
  }

  private requireChannel(spaceId: string, id: unknown) {
    if (typeof id !== 'string') throw Errors.invalidInput('请选择频道');
    const row = this.db.prepare('SELECT name FROM space_channels WHERE space_id = ? AND id = ?')
      .get(spaceId, id);
    if (!row) throw Errors.roomNotFound('频道不存在或已被删除');
    return { id, name: String(row.name) };
  }

  private authorizeChannel(spaceId: string, id: unknown, actorId: string, role: SpaceRole, voice = false) {
    const channel = this.requireChannel(spaceId, id);
    const status = this.policy.status(spaceId, channel.id, actorId, role);
    if (voice && status.kind === 'text') throw Errors.invalidInput('文字频道不支持语音通话');
    if (!status.allowed) throw Errors.forbiddenHostOnly('你的身份不能进入此频道');
    if (!status.unlocked) throw Errors.roomLocked('请先输入频道密码');
    return { ...channel, ...status };
  }

  public voiceOnly(actor:Actor,id:string,channel:string) {
    const member=this.requireMember(id,actor.id);
    return this.authorizeChannel(id,channel,actor.id,member.role as SpaceRole).kind==='voice';
  }
  public canObserve(actor:Actor,id:string,channel?:string) {
    const member=this.requireMember(id,actor.id);
    if(channel){
      try{return this.authorizeChannel(id,channel,actor.id,member.role as SpaceRole).kind==='text';}
      catch{return false;}
    }
    return true;
  }

  public details(actor: Actor, spaceId: string) {
    const space = this.requireSpace(actor, spaceId);
    const online = this.rooms.spaceVoices(spaceId);
    const counts = new Map<string, number>();
    for (const { channelId } of online.values()) counts.set(channelId, (counts.get(channelId) ?? 0) + 1);
    const channels = this.db.prepare(`SELECT c.id, c.name FROM space_channels c
        LEFT JOIN channel_settings p ON p.space_id = c.space_id AND p.channel_id = c.id
        WHERE c.space_id = ? ORDER BY coalesce(p.kind, 'voice') = 'text', c.rowid`)
      .all(spaceId).map(row => {
        const id=String(row.id);
        const status=this.policy.status(spaceId,id,actor.id,space.role);
        return {
          id, name:String(row.name), ...status,
          ...(status.kind==='text' && status.allowed && status.unlocked
            ? this.chat.badges(actor,spaceId,id) : {}),
          isDefault:row.id===DEFAULT_CHANNEL, voiceCount:counts.get(id) ?? 0,
        };
      });
    const assigned=new Map<string,string[]>();
    for (const r of this.db.prepare('SELECT actor_id,name FROM space_member_roles WHERE space_id=? ORDER BY rowid').iterate(spaceId)) {
      const key=String(r.actor_id);
      if (!assigned.has(key)) assigned.set(key,[]);
      assigned.get(key)!.push(String(r.name));
    }
    const members = this.db.prepare(`
      SELECT r.*, u.nickname, a.version, p.deafened FROM space_roster r LEFT JOIN identity_users u ON u.id = r.actor_id
      LEFT JOIN space_permissions p ON p.space_id=r.space_id AND p.actor_id=r.actor_id
      LEFT JOIN user_avatars a ON a.owner_id = r.actor_id
      WHERE r.space_id = ? AND (r.blocked = 0 OR ? != 'member')
      ORDER BY r.blocked, r.joined
    `).all(spaceId, space.role).map(row => ({
      id: String(row.actor_id), nickname: String(row.nickname ?? '梦友'), role: row.role as Space['role'],
      deafened: !!row.deafened,
      ...(row.version ? { avatarVersion: String(row.version) } : {}),
      roles: assigned.get(String(row.actor_id)) ?? [],
      voiceMuted: !!row.voice_muted, textMuted: !!row.text_muted, blocked: !!row.blocked,
      ...online.get(String(row.actor_id)),
    }));
    const formerMembers = space.role === 'member' ? [] : this.db.prepare(`
      SELECT v.actor_id, u.nickname,a.version FROM space_visitors v
      LEFT JOIN user_avatars a ON a.owner_id=v.actor_id
      LEFT JOIN identity_users u ON u.id = v.actor_id
      LEFT JOIN space_members m ON m.space_id = v.space_id AND m.actor_id = v.actor_id
      WHERE v.space_id = ? AND m.actor_id IS NULL ORDER BY v.rowid
    `).all(spaceId).map(row => ({ id: String(row.actor_id), nickname: String(row.nickname ?? '梦友'),...(row.version?{avatarVersion:String(row.version)}:{}) }));
    return { ...space, events:true, selfId: actor.id, channels, members, roles: this.policy.roles(spaceId), formerMembers };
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
    return this.insertSpace(actor, name, createSecret, null);
  }

  public async createWithPassword(actor: Actor, name: unknown, secret: string | undefined, password: unknown) {
    this.validateCreation(name, secret);
    const digest = password === undefined ? null : await this.policy.passwords.encode(actor.id, password);
    return this.insertSpace(actor, name, secret, digest);
  }

  private validateCreation(name: unknown, createSecret?: string): asserts name is string {
    if (this.config.roomCreateSecret &&
        (typeof createSecret !== 'string' ||
          !timingSafeStringEqual(createSecret, this.config.roomCreateSecret))) {
      throw Errors.createSecretRequired('创建服务器需要有效的创建口令');
    }
    this.validateName(name);
  }

  private validateName(name: unknown): asserts name is string {
    if (typeof name !== 'string' || !name.trim() || [...name.trim()].length > 40 ||
        /[\u0000-\u001f\u007f]/.test(name)) {
      throw Errors.invalidInput('服务器名称需为 1～40 个字符，且不能包含控制字符');
    }
  }

  private insertSpace(actor: Actor, name: unknown, secret: string | undefined, digest: string | null) {
    this.validateCreation(name, secret);
    const id = randomUUID();
    this.policy.atomic(() => {
      this.db.prepare('INSERT INTO spaces (id, name, owner_id, invite_code) VALUES (?, ?, ?, ?)')
        .run(id, name.trim(), actor.id, this.newInvite());
      this.db.prepare('INSERT INTO space_members (space_id, actor_id) VALUES (?, ?)').run(id, actor.id);
      this.db.prepare("INSERT INTO space_channels (space_id, id, name) VALUES (?, 'default', '大厅')").run(id);
      this.policy.initialize(id, 'member', digest);
    });
    return this.requireSpace(actor, id);
  }

  public join(actor: Actor, inviteCode: unknown): Space {
    const { id, digest, existing } = this.invited(actor, inviteCode);
    if (!existing && digest) throw Errors.roomLocked('请输入服务器密码');
    return this.insertMember(actor, id);
  }

  private invited(actor: Actor, inviteCode: unknown) {
    if (typeof inviteCode !== 'string' || !inviteCode.trim()) {
      throw Errors.invalidInput('请输入服务器邀请码');
    }
    const space = this.db.prepare(`SELECT s.id, a.password_digest FROM spaces s
      JOIN space_settings a ON a.space_id = s.id WHERE s.invite_code = ?`)
      .get(inviteCode.trim().toUpperCase());
    if (!space) throw Errors.inviteInvalidOrRevoked('服务器邀请码无效或已更换');
    const id = String(space.id);
    const existing = this.db.prepare('SELECT blocked FROM space_roster WHERE space_id = ? AND actor_id = ?')
      .get(id, actor.id);
    if (existing?.blocked) throw Errors.participantKicked('你已被此服务器拉黑');
    return { id, digest: space.password_digest as string | null, existing: !!existing };
  }

  public async joinWithPassword(actor: Actor, inviteCode: unknown, password: unknown) {
    const { id, digest, existing } = this.invited(actor, inviteCode);
    if (!existing && digest) {
      await this.policy.passwords.verify(actor.id, password, digest, '服务器');
      const current = this.invited(actor, inviteCode);
      if (id !== current.id || digest !== current.digest) throw Errors.roomLocked('服务器密码已更改，请重新输入');
    }
    return this.insertMember(actor, id);
  }

  private insertMember(actor: Actor, id: string) {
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
    // Leaving revokes administration but cannot be used to shed a mute.
    this.db.prepare('UPDATE space_permissions SET admin = 0 WHERE space_id = ? AND actor_id = ?')
      .run(spaceId, actor.id);
    this.db.prepare('DELETE FROM space_members WHERE space_id = ? AND actor_id = ?')
      .run(spaceId, actor.id);
    this.rooms.leaveSpaceVoice(spaceId, actor.id);
  }

  public settings(actor: Actor, spaceId: string, body: Action) {
    return this.serialize(spaceId, async () => {
      const space = this.requireSpace(actor, spaceId);
      if (space.role !== 'owner') throw Errors.forbiddenHostOnly('只有房主可以修改服务器设置');
      const { name } = body;
      if (name !== undefined) this.validateName(name);
      const digest = body.password === undefined ? undefined : await this.policy.passwords.encode(actor.id, body.password);
      this.policy.atomic(() => {
        if (name !== undefined) {
          this.db.prepare('UPDATE spaces SET name = ? WHERE id = ? AND owner_id = ?').run(name.trim(), spaceId, actor.id);
        }
        this.policy.change(spaceId, body, digest);
        // Narrowing invitation rights also invalidates any previously copied ID.
        if ((space.inviteRole === 'member' && body.inviteRole === 'admin') ||
            (space.inviteRole !== 'owner' && body.inviteRole === 'owner')) this.rotate(actor, spaceId);
      });
      return this.details(actor, spaceId);
    });
  }

  public deleteSpace(actor: Actor, spaceId: string, confirmName: unknown) {
    return this.serialize(spaceId, async () => {
      const space = this.requireSpace(actor, spaceId);
      if (space.role !== 'owner') throw Errors.forbiddenHostOnly('只有房主可以删除服务器');
      if (space.name !== confirmName) throw Errors.invalidInput('请输入完整、准确的服务器名称');
      if (this.rooms.spaceVoices(spaceId,true).size) {
        throw Errors.invalidInput('还有成员在语音中，请等所有人离开通话后再删除');
      }
      this.db.prepare('DELETE FROM spaces WHERE id = ? AND owner_id = ?').run(spaceId, actor.id);
      return { ok: true };
    });
  }

  private async unlock(actor: Actor, spaceId: string, body: Action) {
    const { id } = this.requireChannel(spaceId, body.channelId);
    const member = this.requireMember(spaceId, actor.id);
    const state = this.policy.status(spaceId, id, actor.id, member.role as SpaceRole);
    if (!state.allowed) throw Errors.forbiddenHostOnly('你的身份不能进入此频道');
    const { digest } = this.policy.channel(spaceId, id);
    if (!state.unlocked && digest) {
      await this.policy.passwords.verify(actor.id, body.password, digest, '频道');
      this.requireChannel(spaceId, id);
      if (this.policy.channel(spaceId, id).digest !== digest) {
        throw Errors.invalidInput('频道密码已变更，请重新输入');
      }
      const current = this.requireMember(spaceId, actor.id);
      if (!this.policy.status(spaceId, id, actor.id, current.role as SpaceRole).allowed) {
        throw Errors.forbiddenHostOnly('你的身份不能进入此频道');
      }
      this.policy.unlock(spaceId, id, actor.id);
    }
    return this.details(actor, spaceId);
  }

  public changeChannel(actor: Actor, spaceId: string, body: Action) {
    // Password work can take hundreds of ms. All checks and the grant after
    // it run synchronously, against current membership and current rules.
    if (body.action === 'unlock') return this.unlock(actor, spaceId, body);
    return this.serialize(spaceId, async () => {
      const role = this.requireMember(spaceId, actor.id).role as SpaceRole;
      if (role === 'member') throw Errors.forbiddenHostOnly('只有房主或管理员可以调整频道');
      const { action } = body;
      const current = action === 'create' ? null : this.authorizeChannel(spaceId, body.channelId, actor.id, role);
      if (current && !current.canWrite) throw Errors.forbiddenHostOnly('不能修改无发言权限的频道');
      if (action === 'delete') {
        const { id } = current!;
        if (id === DEFAULT_CHANNEL) throw Errors.invalidInput('默认频道不能删除');
        if (current!.kind==='text' && !this.db.prepare("SELECT 1 FROM channel_settings WHERE space_id=? AND kind='text' AND channel_id<>?").get(spaceId,id)) {
          throw Errors.invalidInput('请至少保留一个文字频道');
        }
        for (const voice of this.rooms.spaceVoices(spaceId,true).values()) {
          if (voice.channelId === id || voice.pendingChannelId === id) {
            throw Errors.invalidInput('此频道有人正在通话或等待转入，暂时不能删除');
          }
        }
        const history = this.db.prepare('SELECT 1 FROM space_messages WHERE space_id = ? AND channel_id = ? LIMIT 1')
          .get(spaceId, id);
        if (history) {
          if (role !== 'owner') throw Errors.forbiddenHostOnly('有聊天记录的频道仅能由房主删除');
          if (body.confirmHistory !== true) throw Errors.invalidInput('请确认一并删除频道内的聊天记录和文件');
        }
        this.db.prepare('DELETE FROM space_channels WHERE space_id = ? AND id = ?').run(spaceId, id);
      } else if (action === 'create' || action === 'rename' || action === 'settings') {
        const name = body.name === undefined && action === 'settings' ? current?.name : body.name;
        if (typeof name !== 'string' || !name.trim() || [...name.trim()].length > 40 ||
            /[\u0000-\u001f\u007f]/.test(name)) {
          throw Errors.invalidInput('频道名需为 1～40 个字，且不能包含控制字符');
        }
        const id = current?.id ?? randomUUID();
        const existing = this.db.prepare('SELECT id FROM space_channels WHERE space_id = ? AND name = ? COLLATE NOCASE')
          .get(spaceId, name.trim());
        if (existing && existing.id !== id) throw Errors.invalidInput('同名频道已存在');
        const digest = body.password === undefined ? undefined : await this.policy.passwords.encode(actor.id, body.password);
        if (this.requireMember(spaceId, actor.id).role !== role) throw Errors.forbiddenHostOnly();
        const policy = this.policy.prepareChannel(spaceId, id, body, digest);
        if (role !== 'owner' && (policy.access === 'owner' || policy.writeAccess === 'owner')) {
          throw Errors.forbiddenHostOnly('只有房主可以配置房主专属权限');
        }
        this.policy.atomic(() => {
          if (action === 'create') {
            this.db.prepare('INSERT INTO space_channels (space_id, id, name) VALUES (?, ?, ?)')
              .run(spaceId, id, name.trim());
          } else {
            this.db.prepare('UPDATE space_channels SET name = ? WHERE space_id = ? AND id = ?')
              .run(name.trim(), spaceId, id);
          }
          this.policy.saveChannel(spaceId, id, policy, digest !== undefined);
          if (!this.policy.status(spaceId, id, actor.id, role).allowed) {
            throw Errors.forbiddenHostOnly('请保留自己进入该频道的权限');
          }
          if (digest) this.policy.unlock(spaceId, id, actor.id);
        });
        this.rooms.renameChannel(spaceId, id, name.trim());
        if (action === 'settings' || action === 'rename') await this.reconcileCalls(spaceId);
      } else throw Errors.invalidInput('频道操作无效');
      this.moderation.record(spaceId,actor.id,'',action);
      return this.details(actor, spaceId);
    });
  }

  public audit(actor:Actor,spaceId:string){
    if(this.requireMember(spaceId,actor.id).role==='member')throw Errors.forbiddenHostOnly();
    return {events:this.moderation.events(spaceId)};
  }

  public async expireLimits() {
    for(const row of this.moderation.due()){
      const id=String(row.space), target=String(row.actor);
      await this.serialize(id,async()=>{
        if(this.moderation.expire(id,target,String(row.kind),Number(row.until_ms))) await this.reconcileCalls(id,target);
      });
    }
  }

  public changeMember(actor: Actor, spaceId: string, body: Action) {
    return this.serialize(spaceId, async () => {
      const { role } = this.requireMember(spaceId, actor.id);
      if (role === 'member') throw Errors.forbiddenHostOnly('只有房主或管理员可以管理成员');
      const { userId, action, enabled } = body;
      if (typeof userId !== 'string' || !userId) throw Errors.invalidInput('请选择成员');
      if (action === 'block' && enabled === true &&
          !this.db.prepare('SELECT 1 FROM space_members WHERE space_id=? AND actor_id=?').get(spaceId,userId)) {
        if (!this.db.prepare('SELECT 1 FROM space_visitors WHERE space_id=? AND actor_id=?').get(spaceId,userId)) {
          throw Errors.roomNotFound('没有该成员的访问记录');
        }
        this.policy.atomic(() => {
          this.db.prepare('INSERT INTO space_permissions (space_id,actor_id,blocked) VALUES (?,?,1) ON CONFLICT(space_id,actor_id) DO UPDATE SET blocked=1, admin=0').run(spaceId,userId);
          this.db.prepare('INSERT INTO space_members(space_id,actor_id) VALUES (?,?)').run(spaceId,userId);
        });
      }
      const target = this.requireMember(spaceId, userId, true);
      if (target.role === 'owner' || (role !== 'owner' && (target.role === 'admin' || action === 'admin'))) {
        throw Errors.forbiddenHostOnly('无权对该成员执行此操作');
      }
      if (target.blocked && action !== 'block') throw Errors.invalidInput('请先解除拉黑');
      if (action==='transferOwner') {
        if(role!=='owner') throw Errors.forbiddenHostOnly();
        if(body.confirmName!==this.requireSpace(actor,spaceId).name)throw Errors.invalidInput('请输入完整服务器名确认转让');
        this.policy.atomic(()=>{
          this.db.prepare('UPDATE spaces SET owner_id=? WHERE id=? AND owner_id=?').run(userId,spaceId,actor.id);
          this.db.prepare('DELETE FROM space_permissions WHERE space_id=? AND actor_id=?').run(spaceId,userId);
          this.db.prepare('DELETE FROM moderation_limits WHERE space=? AND actor=?').run(spaceId,userId);
        });
        await this.rooms.blockSpaceVoice(spaceId,actor.id);
        await this.rooms.blockSpaceVoice(spaceId,userId);
      } else if (action==='disconnect'||action==='kick'){
        if(action==='kick'){
          this.policy.forget(spaceId,userId);
          this.db.prepare('UPDATE space_permissions SET admin=0 WHERE space_id=? AND actor_id=?').run(spaceId,userId);
          this.db.prepare('DELETE FROM space_members WHERE space_id=? AND actor_id=?').run(spaceId,userId);
        }
        await this.rooms.blockSpaceVoice(spaceId,userId);
      } else if(action==='deafen') {
        if(typeof enabled!=='boolean')throw Errors.invalidInput('请选择是否闭耳');
        this.db.prepare('INSERT INTO space_permissions(space_id,actor_id,deafened) VALUES (?,?,?) ON CONFLICT(space_id,actor_id) DO UPDATE SET deafened=excluded.deafened').run(spaceId,userId,+enabled);
        await this.reconcileCalls(spaceId,userId);
      } else if (action === 'move') {
        const source = this.rooms.spaceVoices(spaceId).get(userId);
        if (!source) throw Errors.invalidInput('成员已离开语音');
        this.authorizeChannel(spaceId, source.channelId, actor.id, role as SpaceRole, true);
        const channel = this.authorizeChannel(spaceId, body.channelId, userId, target.role as SpaceRole, true);
        this.authorizeChannel(spaceId, channel.id, actor.id, role as SpaceRole, true);
        this.rooms.requestMove(spaceId, userId, channel.id);
      } else if (action === 'roles') {
        if (role !== 'owner') throw Errors.forbiddenHostOnly('只有房主可以分配身份');
        this.policy.assign(spaceId, userId, body.roles);
        await this.reconcileCalls(spaceId, userId);
      } else {
        if (typeof enabled !== 'boolean') throw Errors.invalidInput('请指定启用或关闭');
        if (action !== 'admin' && action !== 'voiceMute' && action !== 'textMute' && action !== 'block') {
          throw Errors.invalidInput('成员操作无效');
        }
        if(action==='voiceMute'||action==='textMute')this.moderation.limit(spaceId,userId,action,enabled?body.minutes:undefined);
        const blocked = action === 'block' ? enabled : !!target.blocked;
        const admin = !blocked && (action === 'admin' ? enabled : target.role === 'admin');
        const voice = action === 'voiceMute' ? enabled : !!target.voice_muted;
        const text = action === 'textMute' ? enabled : !!target.text_muted;
        this.db.prepare(
          'INSERT INTO space_permissions (space_id, actor_id, admin, voice_muted, text_muted, blocked) ' +
          'VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(space_id, actor_id) DO UPDATE SET ' +
          'admin = excluded.admin, voice_muted = excluded.voice_muted, ' +
          'text_muted = excluded.text_muted, blocked = excluded.blocked',
        ).run(spaceId, userId, Number(admin), Number(voice), Number(text), Number(blocked));
        if (blocked) {
          this.policy.forget(spaceId, userId);
          await this.rooms.blockSpaceVoice(spaceId, userId);
        } else if (action === 'block' && target.blocked) {
          this.db.prepare('DELETE FROM space_members WHERE space_id=? AND actor_id=?').run(spaceId,userId);
        } else await this.reconcileCalls(spaceId, userId);
      }
      this.moderation.record(spaceId,actor.id,userId,action,enabled,body.minutes);
      return this.details(actor, spaceId);
    });
  }

  private async reconcileCalls(spaceId: string, targetId?: string) {
    const live = this.rooms.spaceVoices(spaceId,true);
    const updated = await Promise.allSettled(Array.from(live, async ([id, voice]) => {
      if (targetId && id !== targetId) return;
      const member = this.requireMember(spaceId, id);
      const state = (channelId: string) => this.policy.status(spaceId, channelId, id, member.role as SpaceRole);
      const current = state(voice.channelId);
      if (!current.allowed || !current.unlocked) {
        await this.rooms.blockSpaceVoice(spaceId, id);
        return;
      }
      if (voice.pendingChannelId) {
        const next = state(voice.pendingChannelId);
        if (!next.allowed || !next.unlocked) this.rooms.requestMove(spaceId, id, voice.channelId);
      }
      await this.rooms.updateSpaceMute(spaceId, id, !!member.voice_muted || !current.canWrite,
        !!member.text_muted || !current.canWrite, !!member.deafened);
    }));
    const failed = updated.find(r => r.status === 'rejected');
    if (failed) throw failed.reason;
  }

  private async serialize<T>(spaceId: string, task: () => Promise<T>): Promise<T> {
    const previous = this.pending.get(spaceId) ?? Promise.resolve();
    const admission = previous.then(task);
    const done = admission.then(() => {}, () => {});
    this.pending.set(spaceId, done);
    try {
      return await admission;
    } finally {
      if (this.pending.get(spaceId) === done) this.pending.delete(spaceId);
    }
  }

  public voice(actor: Actor, spaceId: string, ctx: RequestEndpointContext,
    channelId: unknown = DEFAULT_CHANNEL,
    transfer: { moved?: unknown; expectedParticipantId?: unknown } = {}): Promise<RoomJoinResult> {
    return this.serialize('voice:'+actor.id,()=>this.serialize(spaceId, async () => {
      const member = this.requireMember(spaceId, actor.id);
      // A delayed server-directed move must never reclaim an account's call
      // after an explicit join from another device. Check the source and the
      // intended destination inside the same admission queue as normal joins.
      const { moved, expectedParticipantId } = transfer;
      if (moved !== undefined || expectedParticipantId !== undefined) {
        if (moved !== true || typeof expectedParticipantId !== 'string' || !expectedParticipantId) {
          throw Errors.invalidInput('自动转移需要指定原通话成员');
        }
        const source = this.rooms.spaceVoices(spaceId).get(actor.id);
        if (source?.participantId !== expectedParticipantId) throw Errors.voiceReplaced();
        if (!source.pendingChannelId || source.pendingChannelId !== channelId) {
          throw Errors.invalidInput('频道调动已经更改或取消');
        }
      }
      const channel = this.authorizeChannel(spaceId, channelId, actor.id, member.role as SpaceRole, true);
      const session = await this.rooms.enterSpaceVoice({
        spaceId, channelId: channel.id, owner: member.role === 'owner',
        voiceMuted: !!member.voice_muted || !channel.canWrite, textMuted: !!member.text_muted || !channel.canWrite,
        deafened: !!member.deafened,
      }, channel.name, actor, ctx);
      try {
        const current = this.requireMember(spaceId, actor.id);
        const now = this.authorizeChannel(spaceId, channelId, actor.id, current.role as SpaceRole, true);
        if (now.canWrite !== channel.canWrite) throw Errors.roomLocked('频道权限刚刚改变，请重新加入');
        // A different device can rename the account while admission is pending.
        const profile = this.db.prepare('SELECT nickname FROM identity_users WHERE id = ?').get(actor.id);
        if (typeof profile?.nickname === 'string' && profile.nickname !== session.nickname) {
          this.rooms.renameSpaceMember(actor.id, profile.nickname);
          session.nickname = profile.nickname;
        }
      } catch (error) {
        this.rooms.leaveSpaceVoice(spaceId, actor.id);
        throw error;
      }
      return session;
    }));
  }
}
