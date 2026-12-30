import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import type { LiveKitGateway } from './livekit.js';
import { AnonymousMetricsTracker, type AnonymousMetricsSnapshot } from './metrics.js';
import {
  generateInviteCode,
  generateParticipantId,
  generateRoomId,
  signSessionToken,
  SlidingWindowRateLimiter,
  timingSafeStringEqual,
  verifySessionToken,
  type RoomRole,
} from './security.js';

export interface RoomMember {
  participantId: string;
  clientId: string;
  nickname: string;
  role: RoomRole;
  isHostMuted: boolean;
  joinedAt: string;
  joinedSeq: number;
}

interface RoomRecord {
  roomId: string;
  roomName: string;
  // A space call has no temporary invite. Only SpaceService can admit its members.
  spaceId?: string;
  isLocked: boolean;
  inviteActive: boolean;
  inviteCode: string | null;
  members: Map<string, RoomMember>; // keyed by participantId
  kickedClientIds: Set<string>;
  kickedParticipantIds: Set<string>;
  createdAt: string;
  nextJoinSeq: number;
}

export interface RequestEndpointContext {
  baseUrl: string;
  livekitUrl: string;
  clientIp: string;
}

export interface CreateRoomInput {
  nickname: unknown;
  clientId: unknown;
  roomName?: unknown;
  createSecret?: string;
}

export interface JoinRoomInput {
  inviteCode: unknown;
  nickname: unknown;
  clientId: unknown;
}

export interface RoomJoinResult {
  roomId: string;
  roomName: string;
  inviteCode?: string;
  inviteLink?: string;
  participantId: string;
  nickname: string;
  role: RoomRole;
  isLocked: boolean;
  isHostMuted: boolean;
  sessionToken: string;
  sessionExpiresAt: string;
  livekitUrl: string;
  livekitToken: string;
  serverVersion: string;
}

export interface RenewSessionResult {
  roomId: string;
  roomName: string;
  participantId: string;
  role: RoomRole;
  isLocked: boolean;
  isHostMuted: boolean;
  sessionToken: string;
  sessionExpiresAt: string;
  livekitUrl: string;
  livekitToken: string;
}

export interface RoomStateMemberView {
  participantId: string;
  nickname: string;
  role: RoomRole;
  isHostMuted: boolean;
  joinedAt: string;
}

export interface RoomStateResult {
  roomId: string;
  roomName: string;
  isLocked: boolean;
  inviteActive: boolean;
  inviteCode: string | null;
  members: RoomStateMemberView[];
}

const CONTROL_CHARS_RE = /[\u0000-\u001F\u007F]/;
const CLIENT_ID_RE = /^[A-Za-z0-9._-]{1,128}$/;

function validateNickname(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw Errors.invalidInput('昵称不能为空且必须为文本');
  }
  const trimmed = raw.trim();
  const charCount = [...trimmed].length;
  if (charCount < 1 || charCount > 24 || CONTROL_CHARS_RE.test(trimmed)) {
    throw Errors.invalidInput('昵称长度需为 1~24 个字符，且不能包含控制字符');
  }
  return trimmed;
}

function validateClientId(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw Errors.invalidInput('clientId 不能为空');
  }
  const trimmed = raw.trim();
  if (!CLIENT_ID_RE.test(trimmed)) {
    throw Errors.invalidInput('clientId 格式无效（仅允许 1~128 位字母、数字、点、下划线和短横线）');
  }
  return trimmed;
}

function validateRoomName(raw: unknown): string {
  if (raw === undefined || raw === null) {
    return '托梦小队';
  }
  if (typeof raw !== 'string') {
    throw Errors.invalidInput('房间名必须为文本');
  }
  const trimmed = raw.trim();
  if (trimmed === '') {
    return '托梦小队';
  }
  const charCount = [...trimmed].length;
  if (charCount > 40 || CONTROL_CHARS_RE.test(trimmed)) {
    throw Errors.invalidInput('房间名长度不能超过 40 个字符，且不能包含控制字符');
  }
  return trimmed;
}

function validateInviteCodeInput(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw Errors.invalidInput('邀请码不能为空');
  }
  const normalized = raw.trim().toUpperCase();
  if (!normalized || normalized.length > 64 || CONTROL_CHARS_RE.test(normalized)) {
    throw Errors.invalidInput('邀请码格式无效');
  }
  return normalized;
}

function buildInviteLink(baseUrl: string, inviteCode: string): string {
  return `tuomeng://join?server=${encodeURIComponent(baseUrl)}&code=${encodeURIComponent(inviteCode)}`;
}

export class RoomService {
  private readonly config: ServerConfig;
  private readonly livekit: LiveKitGateway;
  private readonly rateLimiter: SlidingWindowRateLimiter;
  private readonly metrics: AnonymousMetricsTracker;
  private readonly rooms = new Map<string, RoomRecord>();
  private readonly inviteCodeToRoomId = new Map<string, string>();
  private readonly nowProvider: () => number;

  constructor(
    config: ServerConfig,
    livekit: LiveKitGateway,
    options: { nowProvider?: () => number } = {},
  ) {
    this.config = config;
    this.livekit = livekit;
    this.rateLimiter = new SlidingWindowRateLimiter(
      config.joinRateLimitWindowMs,
      config.joinRateLimitMaxAttempts,
    );
    this.metrics = new AnonymousMetricsTracker(config.maxMembersPerRoom);
    this.nowProvider = options.nowProvider ?? (() => Date.now());
  }

  public getMetricsSnapshot(): AnonymousMetricsSnapshot {
    return this.metrics.snapshot();
  }

  private syncMetrics(): void {
    const counts: number[] = [];
    for (const room of this.rooms.values()) {
      counts.push(room.members.size);
    }
    this.metrics.syncRoomStats(counts);
  }

  private allocateUniqueInviteCode(previousCode?: string | null): string {
    for (let attempt = 0; attempt < 32; attempt += 1) {
      const candidate = generateInviteCode();
      if (candidate !== previousCode && !this.inviteCodeToRoomId.has(candidate)) {
        return candidate;
      }
    }
    throw Errors.internalError('无法生成唯一邀请码，请稍后重试');
  }

  private findMemberByClientId(room: RoomRecord, clientId: string): RoomMember | undefined {
    for (const member of room.members.values()) {
      if (member.clientId === clientId) {
        return member;
      }
    }
    return undefined;
  }

  private authenticateRoomMember(
    bearerToken: string,
    expectedRoomId: string | null,
    graceSeconds = 0,
  ): { room: RoomRecord; member: RoomMember } {
    const payload = verifySessionToken(bearerToken, this.config.sessionSigningSecret, {
      nowMs: this.nowProvider(),
      graceSeconds,
    });

    if (expectedRoomId !== null && payload.roomId !== expectedRoomId) {
      throw Errors.unauthorized('会话凭证与目标房间不匹配');
    }

    const room = this.rooms.get(payload.roomId);
    if (!room) {
      throw Errors.roomNotFound();
    }

    if (
      room.kickedClientIds.has(payload.clientId) ||
      room.kickedParticipantIds.has(payload.sub)
    ) {
      throw Errors.participantKicked();
    }

    const member = room.members.get(payload.sub);
    if (!member || member.clientId !== payload.clientId) {
      throw Errors.unauthorized('当前成员已离开房间或凭证失效');
    }

    return { room, member };
  }

  private authenticateHost(
    bearerToken: string,
    roomId: string,
  ): { room: RoomRecord; host: RoomMember } {
    const { room, member } = this.authenticateRoomMember(bearerToken, roomId, 0);
    if (member.role !== 'host') {
      throw Errors.forbiddenHostOnly();
    }
    return { room, host: member };
  }

  public async createRoom(
    input: CreateRoomInput,
    ctx: RequestEndpointContext,
  ): Promise<RoomJoinResult> {
    if (this.config.roomCreateSecret) {
      const provided = input.createSecret ?? '';
      if (!provided || !timingSafeStringEqual(provided, this.config.roomCreateSecret)) {
        throw Errors.createSecretRequired();
      }
    }

    return this.openRoom(
      validateNickname(input.nickname),
      validateClientId(input.clientId),
      validateRoomName(input.roomName),
      ctx,
    );
  }

  // Invoked only after the server has verified persistent membership. The
  // first caller hosts this call, independently of who owns the space.
  public async enterSpaceVoice(
    spaceId: string,
    name: string,
    actor: { id: string; nickname: string },
    ctx: RequestEndpointContext,
  ): Promise<RoomJoinResult> {
    const nickname = validateNickname(actor.nickname);
    const clientId = validateClientId(actor.id);
    const room = this.findSpaceRoom(spaceId);
    return room
      ? this.admitMember(room, nickname, clientId, ctx)
      : this.openRoom(nickname, clientId, validateRoomName(name), ctx, spaceId);
  }

  private findSpaceRoom(spaceId: string): RoomRecord | undefined {
    for (const room of this.rooms.values()) {
      if (room.spaceId === spaceId) return room;
    }
    return undefined;
  }

  private async openRoom(
    nickname: string,
    clientId: string,
    roomName: string,
    ctx: RequestEndpointContext,
    spaceId?: string,
  ): Promise<RoomJoinResult> {

    if (this.rooms.size >= this.config.maxActiveRooms) {
      throw Errors.roomFull('当前服务器活跃房间数已达上限，请稍后再试');
    }

    const roomId = generateRoomId();
    const participantId = generateParticipantId();
    const inviteCode = spaceId === undefined ? this.allocateUniqueInviteCode() : null;
    const nowIso = new Date(this.nowProvider()).toISOString();

    await this.livekit.ensureRoom(roomId, this.config.maxMembersPerRoom);

    const hostMember: RoomMember = {
      participantId,
      clientId,
      nickname,
      role: 'host',
      isHostMuted: false,
      joinedAt: nowIso,
      joinedSeq: 1,
    };

    const room: RoomRecord = {
      roomId,
      roomName,
      spaceId,
      isLocked: false,
      inviteActive: inviteCode !== null,
      inviteCode,
      members: new Map([[participantId, hostMember]]),
      kickedClientIds: new Set(),
      kickedParticipantIds: new Set(),
      createdAt: nowIso,
      nextJoinSeq: 2,
    };

    const session = signSessionToken(
      { sub: participantId, roomId, clientId, role: 'host' },
      this.config.sessionSigningSecret,
      this.config.sessionTtlSeconds,
      this.nowProvider(),
    );
    const livekitToken = await this.livekit.issueParticipantToken({
      roomId,
      participantId,
      nickname,
      role: 'host',
      isHostMuted: false,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    this.rooms.set(roomId, room);
    if (inviteCode) this.inviteCodeToRoomId.set(inviteCode, roomId);
    this.metrics.recordUserSeen(clientId);
    this.syncMetrics();

    return {
      roomId,
      roomName,
      ...(inviteCode ? { inviteCode, inviteLink: buildInviteLink(ctx.baseUrl, inviteCode) } : {}),
      participantId,
      nickname,
      role: 'host',
      isLocked: false,
      isHostMuted: false,
      sessionToken: session.token,
      sessionExpiresAt: session.expiresAt,
      livekitUrl: ctx.livekitUrl,
      livekitToken,
      serverVersion: this.config.serverVersion,
    };
  }

  public async joinRoom(
    input: JoinRoomInput,
    ctx: RequestEndpointContext,
  ): Promise<RoomJoinResult> {
    // Protocol §3.3 strict validation order:
    // 1. Input validity -> 2. Rate limit -> 3. Invite valid & active ->
    // 4. Room not locked (existing member reconnect bypasses lock) ->
    // 5. Not kicked -> 6. Room capacity.
    const inviteCode = validateInviteCodeInput(input.inviteCode);
    const nickname = validateNickname(input.nickname);
    const clientId = validateClientId(input.clientId);

    const rateResult = this.rateLimiter.checkAndConsume(ctx.clientIp, this.nowProvider());
    if (!rateResult.allowed) {
      throw Errors.rateLimited(rateResult.retryAfterSeconds);
    }

    const roomId = this.inviteCodeToRoomId.get(inviteCode);
    if (!roomId) {
      throw Errors.inviteInvalidOrRevoked();
    }

    const room = this.rooms.get(roomId);
    if (!room || room.spaceId !== undefined || !room.inviteActive || room.inviteCode !== inviteCode) {
      throw Errors.inviteInvalidOrRevoked();
    }

    return this.admitMember(room, nickname, clientId, ctx);
  }

  private async admitMember(
    room: RoomRecord,
    nickname: string,
    clientId: string,
    ctx: RequestEndpointContext,
  ): Promise<RoomJoinResult> {
    const existingMember = this.findMemberByClientId(room, clientId);

    if (room.isLocked && !existingMember) {
      throw Errors.roomLocked();
    }

    if (room.kickedClientIds.has(clientId)) {
      throw Errors.participantKicked();
    }

    if (!existingMember && room.members.size >= this.config.maxMembersPerRoom) {
      throw Errors.roomFull();
    }

    await this.livekit.ensureRoom(room.roomId, this.config.maxMembersPerRoom);
    if (this.rooms.get(room.roomId) !== room) throw Errors.roomNotFound();

    let member: RoomMember;
    if (existingMember) {
      existingMember.nickname = nickname;
      member = existingMember;
    } else {
      const participantId = generateParticipantId();
      member = {
        participantId,
        clientId,
        nickname,
        role: 'member',
        isHostMuted: false,
        joinedAt: new Date(this.nowProvider()).toISOString(),
        joinedSeq: room.nextJoinSeq,
      };
      room.nextJoinSeq += 1;
      room.members.set(participantId, member);
    }

    const session = signSessionToken(
      { sub: member.participantId, roomId: room.roomId, clientId: member.clientId, role: member.role },
      this.config.sessionSigningSecret,
      this.config.sessionTtlSeconds,
      this.nowProvider(),
    );

    const livekitToken = await this.livekit.issueParticipantToken({
      roomId: room.roomId,
      participantId: member.participantId,
      nickname: member.nickname,
      role: member.role,
      isHostMuted: member.isHostMuted,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    this.metrics.recordUserSeen(clientId);
    this.syncMetrics();

    const response: RoomJoinResult = {
      roomId: room.roomId,
      roomName: room.roomName,
      participantId: member.participantId,
      nickname: member.nickname,
      role: member.role,
      isLocked: room.isLocked,
      isHostMuted: member.isHostMuted,
      sessionToken: session.token,
      sessionExpiresAt: session.expiresAt,
      livekitUrl: ctx.livekitUrl,
      livekitToken,
      serverVersion: this.config.serverVersion,
    };

    if (member.role === 'host' && room.inviteActive && room.inviteCode) {
      response.inviteCode = room.inviteCode;
      response.inviteLink = buildInviteLink(ctx.baseUrl, room.inviteCode);
    }

    return response;
  }

  public async renewSession(
    bearerToken: string,
    ctx: RequestEndpointContext,
  ): Promise<RenewSessionResult> {
    const { room, member } = this.authenticateRoomMember(
      bearerToken,
      null,
      this.config.sessionRenewGraceSeconds,
    );

    await this.livekit.ensureRoom(room.roomId, this.config.maxMembersPerRoom);

    const session = signSessionToken(
      { sub: member.participantId, roomId: room.roomId, clientId: member.clientId, role: member.role },
      this.config.sessionSigningSecret,
      this.config.sessionTtlSeconds,
      this.nowProvider(),
    );

    const livekitToken = await this.livekit.issueParticipantToken({
      roomId: room.roomId,
      participantId: member.participantId,
      nickname: member.nickname,
      role: member.role,
      isHostMuted: member.isHostMuted,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    return {
      roomId: room.roomId,
      roomName: room.roomName,
      participantId: member.participantId,
      role: member.role,
      isLocked: room.isLocked,
      isHostMuted: member.isHostMuted,
      sessionToken: session.token,
      sessionExpiresAt: session.expiresAt,
      livekitUrl: ctx.livekitUrl,
      livekitToken,
    };
  }

  public getRoomState(bearerToken: string, roomId: string): RoomStateResult {
    const { room, member } = this.authenticateRoomMember(bearerToken, roomId, 0);

    const members: RoomStateMemberView[] = Array.from(room.members.values())
      .sort((a, b) => a.joinedSeq - b.joinedSeq)
      .map((m) => ({
        participantId: m.participantId,
        nickname: m.nickname,
        role: m.role,
        isHostMuted: m.isHostMuted,
        joinedAt: m.joinedAt,
      }));

    return {
      roomId: room.roomId,
      roomName: room.roomName,
      isLocked: room.isLocked,
      inviteActive: room.inviteActive,
      inviteCode: member.role === 'host' && room.inviteActive ? room.inviteCode : null,
      members,
    };
  }

  public async leaveRoom(bearerToken: string, roomId: string): Promise<{ ok: true }> {
    const { room, member } = this.authenticateRoomMember(bearerToken, roomId, 0);
    await this.detachMember(room, member);
    return { ok: true };
  }

  public leaveSpaceVoice(spaceId: string, clientId: string): void {
    const room = this.findSpaceRoom(spaceId);
    if (!room) return;
    const member = this.findMemberByClientId(room, clientId);
    if (member) void this.detachMember(room, member).catch(() => {});
  }

  private async detachMember(room: RoomRecord, member: RoomMember): Promise<void> {
    // Update local access and host succession before any network round trip.
    room.members.delete(member.participantId);
    const closed = room.members.size === 0;
    if (closed) {
      if (room.inviteCode) {
        this.inviteCodeToRoomId.delete(room.inviteCode);
      }
      this.rooms.delete(room.roomId);
    } else if (member.role === 'host') {
      const nextHost = Array.from(room.members.values()).sort(
        (a, b) => a.joinedSeq - b.joinedSeq,
      )[0];
      if (nextHost) {
        nextHost.role = 'host';
      }
    }

    this.syncMetrics();
    try {
      await this.livekit.removeParticipant(room.roomId, member.participantId);
    } catch {
      // The client may already have disconnected.
    }
    if (closed) await this.livekit.deleteRoom(room.roomId);
  }

  public setRoomLock(
    bearerToken: string,
    roomId: string,
    locked: unknown,
  ): { ok: true; isLocked: boolean } {
    const { room } = this.authenticateHost(bearerToken, roomId);
    if (typeof locked !== 'boolean') {
      throw Errors.invalidInput('locked 字段必须为布尔值');
    }
    room.isLocked = locked;
    return { ok: true, isLocked: room.isLocked };
  }

  public rotateInvite(
    bearerToken: string,
    roomId: string,
    ctx: RequestEndpointContext,
  ): { ok: true; inviteCode: string; inviteLink: string } {
    const { room } = this.authenticateHost(bearerToken, roomId);
    if (room.spaceId !== undefined) throw Errors.invalidInput('请使用服务器邀请码');
    const oldCode = room.inviteCode;
    if (oldCode) {
      this.inviteCodeToRoomId.delete(oldCode);
    }
    const newCode = this.allocateUniqueInviteCode(oldCode);
    room.inviteCode = newCode;
    room.inviteActive = true;
    this.inviteCodeToRoomId.set(newCode, room.roomId);

    return {
      ok: true,
      inviteCode: newCode,
      inviteLink: buildInviteLink(ctx.baseUrl, newCode),
    };
  }

  public revokeInvite(
    bearerToken: string,
    roomId: string,
  ): { ok: true; inviteActive: false } {
    const { room } = this.authenticateHost(bearerToken, roomId);
    if (room.spaceId !== undefined) throw Errors.invalidInput('请使用服务器邀请码');
    if (room.inviteCode) {
      this.inviteCodeToRoomId.delete(room.inviteCode);
    }
    room.inviteCode = null;
    room.inviteActive = false;
    return { ok: true, inviteActive: false };
  }

  public async kickParticipant(
    bearerToken: string,
    roomId: string,
    targetParticipantId: unknown,
  ): Promise<{ ok: true }> {
    const { room, host } = this.authenticateHost(bearerToken, roomId);
    if (typeof targetParticipantId !== 'string' || !targetParticipantId.trim()) {
      throw Errors.invalidInput('targetParticipantId 不能为空');
    }
    const targetId = targetParticipantId.trim();
    if (targetId === host.participantId) {
      throw Errors.invalidInput('房主不能踢出自己');
    }

    const target = room.members.get(targetId);
    if (!target) {
      throw Errors.invalidInput('目标成员不在当前房间内');
    }

    room.kickedClientIds.add(target.clientId);
    room.kickedParticipantIds.add(target.participantId);
    room.members.delete(target.participantId);
    this.syncMetrics();

    await this.livekit.removeParticipant(room.roomId, target.participantId);
    return { ok: true };
  }

  public async setParticipantHostMute(
    bearerToken: string,
    roomId: string,
    targetParticipantId: unknown,
    muted: unknown,
  ): Promise<{ ok: true; isHostMuted: boolean }> {
    const { room } = this.authenticateHost(bearerToken, roomId);
    if (typeof targetParticipantId !== 'string' || !targetParticipantId.trim()) {
      throw Errors.invalidInput('targetParticipantId 不能为空');
    }
    if (typeof muted !== 'boolean') {
      throw Errors.invalidInput('muted 字段必须为布尔值');
    }

    const targetId = targetParticipantId.trim();
    const target = room.members.get(targetId);
    if (!target) {
      throw Errors.invalidInput('目标成员不在当前房间内');
    }

    const previousState = target.isHostMuted;
    target.isHostMuted = muted;
    try {
      await this.livekit.setParticipantHostMuted(room.roomId, target.participantId, muted);
    } catch (err) {
      target.isHostMuted = previousState;
      throw err;
    }

    return { ok: true, isHostMuted: target.isHostMuted };
  }
}
