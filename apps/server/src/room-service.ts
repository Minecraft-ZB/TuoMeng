import { VoicePresence } from './voice-presence.js';
import type { ServerConfig } from './config.js';
import { Errors, isAppError } from './errors.js';
import { displayId, type LiveKitGateway } from './livekit.js';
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

type VoiceDevice = 'mobile' | 'desktop';

export interface RoomMember {
  screenShare?: boolean;
  shareVersion?: 2;
  deviceKind?: VoiceDevice;
  participantId: string;
  clientId: string;
  nickname: string;
  role: RoomRole;
  isHostMuted: boolean;
  textMuted?: boolean;
  deafened?: boolean;
  pendingChannelId?: string;
  sessionExp?: number;
  joinedAt: string;
  joinedSeq: number;
}

interface SpaceVoiceOptions {
  spaceId: string;
  channelId: string;
  owner: boolean;
  voiceMuted: boolean;
  textMuted: boolean;
  deafened?: boolean;
}

interface SpaceVoicePresence {
  deviceKind?: VoiceDevice;
  channelId: string;
  participantId: string;
  pendingChannelId?: string;
}

export interface RoomRecord {
  roomId: string;
  roomName: string;
  // A space call has no temporary invite. Only SpaceService can admit its members.
  spaceId?: string;
  channelId?: string;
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
  screenShare?: boolean;
  shareVersion?: 2;
  deviceKind?: VoiceDevice;
  baseUrl: string;
  livekitUrl: string;
  clientIp: string;
}

// Display hint only. A missing/older client never inherits a previous device.
export function voiceContext(ctx: RequestEndpointContext, kind: unknown): RequestEndpointContext {
  return { ...ctx, deviceKind: kind === 'mobile' || kind === 'desktop' ? kind : undefined };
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
  channelId?: string;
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
  actorId?: string;
  deviceKind?: VoiceDevice;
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
  voiceConnected?: boolean;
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
  // Older clients use the temporary-room mute endpoint. In a space this
  // must pass through the same authorization and persistent policy as chat.
  public onSpaceMute?: (spaceId: string, host: RoomMember, target: RoomMember, muted: boolean) => Promise<void>;
  private readonly config: ServerConfig;
  private readonly livekit: LiveKitGateway;
  private readonly rateLimiter: SlidingWindowRateLimiter;
  private readonly metrics: AnonymousMetricsTracker;
  private readonly rooms = new Map<string, RoomRecord>();
  // Keep a reason for retired voice identities only until their last possible
  // renewal. Device logins and space memberships are completely independent.
  private readonly replaced = new Map<string, number>();
  private readonly transfers = new Map<string, { completion: Promise<void>; leaveRequested: boolean }>();
  private readonly inviteCodeToRoomId = new Map<string, string>();
  private readonly nowProvider: () => number;
  private readonly presence: VoicePresence;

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
    this.presence = new VoicePresence(livekit,this.nowProvider);
  }

  private get displayTtl() { return Math.min(this.config.livekitTokenTtlSeconds, 45); }

  public close() { this.presence.close(); }
  public async checkPresence() {
    this.pruneExpiredSpaceVoices();
    await this.presence.sweep(this.rooms.values(),id=>this.transfers.has(id));
  }

  public getMetricsSnapshot(): AnonymousMetricsSnapshot {
    return this.metrics.snapshot();
  }

  public onVoiceChange?: (rooms: Iterable<RoomRecord>) => void;

  // Only the active, unexpired seats verified by the space policy are restored.
  // No admission or credential is issued by the restore itself.
  public resumeSpaces(saved: RoomRecord[]): void {
    const cutoff = Math.floor(this.nowProvider() / 1000) - this.config.sessionRenewGraceSeconds;
    for (const room of saved) {
      if (!room.spaceId || !room.channelId || this.rooms.has(room.roomId)) continue;
      for (const member of room.members.values()) {
        if ((member.sessionExp ?? 0) < cutoff) {
          room.members.delete(member.participantId);
        } else if (member.deviceKind === 'mobile' && member.shareVersion === 2 && member.screenShare) {
          this.presence.playback.restore(room.roomId, member.participantId, member.isHostMuted, this.displayTtl);
        }
      }
      if (room.members.size) this.rooms.set(room.roomId, room);
    }
    this.syncMetrics();
  }

  private syncMetrics(persist = true): void {
    const counts: number[] = [];
    for (const room of this.rooms.values()) {
      counts.push(room.members.size);
    }
    this.metrics.syncRoomStats(counts);
    if (persist) this.onVoiceChange?.(this.rooms.values());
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

    if (this.replaced.has(payload.sub)) throw Errors.voiceReplaced();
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

  // Persistent ownership follows the account, even when someone else is first.
  public async enterSpaceVoice(
    options: SpaceVoiceOptions,
    name: string,
    actor: { id: string; nickname: string },
    ctx: RequestEndpointContext,
  ): Promise<RoomJoinResult> {
    const nickname = validateNickname(actor.nickname);
    const clientId = validateClientId(actor.id);
    const { spaceId, channelId } = options;
    this.pruneExpiredSpaceVoices();
    const room = this.findSpaceRoom(spaceId, channelId);
    const previous = room && this.findMemberByClientId(room, clientId);
    const admit = (destination?: RoomRecord) => destination
      ? this.admitMember(destination, nickname, clientId, ctx, options)
      : this.openRoom(nickname, clientId, validateRoomName(name), ctx, options);
    let result: RoomJoinResult;
    try {
      result = await admit(room);
    } catch (error) {
      // The previous device may have voluntarily left during ensureRoom or
      // token issuance, even closing a one-person room. Recheck once as a new
      // admission with today's lock, capacity and kick rules.
      if (!room || !previous || !isAppError(error) || error.code !== 'ROOM_NOT_FOUND' ||
          room.kickedClientIds.has(clientId) || room.members.has(previous.participantId)) throw error;
      result = await admit(this.findSpaceRoom(spaceId, channelId));
    }
    // Do not drop the current call if the destination is full or locked.
    const active = this.rooms.get(result.roomId)?.members.get(result.participantId);
    if (!active) throw Errors.roomNotFound();
    delete active.pendingChannelId;
    try {
      for(const oldRoom of [...this.rooms.values()]){
        if (!oldRoom.spaceId || oldRoom.roomId===result.roomId) continue;
        const prior=this.findMemberByClientId(oldRoom,clientId);
        if (!prior)continue;
        // Complete the old media removal before giving out a fresh ticket.
        this.markReplaced(prior);
        await this.detachMember(oldRoom,prior,true);
        this.presence.retryRemoval(oldRoom.roomId,prior.participantId,3000);
      }
    }catch(e){
      const destination = this.rooms.get(result.roomId);
      if (destination?.members.get(result.participantId) === active) await this.detachMember(destination,active);
      throw e;
    }
    this.onVoiceChange?.(this.rooms.values());
    return { ...result, channelId };
  }

  private findSpaceRoom(spaceId: string, channelId: string): RoomRecord | undefined {
    for (const room of this.rooms.values()) {
      if (room.spaceId === spaceId && room.channelId === channelId) return room;
    }
    return undefined;
  }

  // A crashed app cannot send leave. Use the same second-level cutoff as
  // renewSession, including its entire grace period. No timer per caller.
  private pruneExpiredSpaceVoices(spaceId?: string): void {
    const cutoff = Math.floor(this.nowProvider() / 1000) - this.config.sessionRenewGraceSeconds;
    for (const room of this.rooms.values()) {
      if (spaceId && room.spaceId !== spaceId) continue;
      for (const member of room.members.values()) {
        if (member.sessionExp !== undefined && member.sessionExp < cutoff) {
          void this.detachMember(room, member).catch(() => console.warn('voice.cleanup.expire'));
        }
      }
    }
  }

  public spaceVoices(spaceId: string, includeInactive=false): Map<string, SpaceVoicePresence> {
    this.pruneExpiredSpaceVoices(spaceId);
    const result = new Map<string, SpaceVoicePresence>();
    for (const room of this.rooms.values()) {
      if (room.spaceId !== spaceId || !room.channelId) continue;
      for (const member of room.members.values()) {
        if(!includeInactive && !this.presence.visible(member)) continue;
        result.set(member.clientId, {
          channelId: room.channelId,
          ...(member.deviceKind ? { deviceKind: member.deviceKind } : {}),
          participantId: member.participantId,
          ...(member.pendingChannelId ? { pendingChannelId: member.pendingChannelId } : {}),
        });
      }
    }
    return result;
  }

  public renameChannel(spaceId: string, channelId: string, name: string): void {
    const room = this.findSpaceRoom(spaceId, channelId);
    if (room) room.roomName = name;
  }

  // The persistent profile is authoritative. A delayed LiveKit update must
  // not hold up saving it or touch unrelated guest calls with a matching ID.
  public renameSpaceMember(userId: string, nickname: string): void {
    for (const room of this.rooms.values()) {
      if (!room.spaceId) continue;
      const member = this.findMemberByClientId(room, userId);
      if (!member || member.nickname === nickname) continue;
      member.nickname = nickname;
      void this.livekit.renameParticipant?.(room.roomId, member.participantId, nickname).catch(() => console.warn('voice.cleanup.rename'));
    }
  }

  public requestMove(spaceId: string, clientId: string, channelId: string): void {
    const presence = this.spaceVoices(spaceId,true).get(clientId);
    if (!presence) throw Errors.invalidInput('成员当前不在语音频道');
    const source = this.findSpaceRoom(spaceId, presence.channelId)!;
    const member = source.members.get(presence.participantId)!;
    if (channelId === presence.channelId) {
      delete member.pendingChannelId;
      this.onVoiceChange?.(this.rooms.values());
      return;
    }
    const destination = this.findSpaceRoom(spaceId, channelId);
    if (destination?.isLocked) throw Errors.roomLocked();
    if (destination?.kickedClientIds.has(clientId)) throw Errors.participantKicked();
    if (destination && destination.members.size >= this.config.maxMembersPerRoom) throw Errors.roomFull();
    // A client must fetch its own ticket. Never give another user its credentials.
    member.pendingChannelId = channelId;
    this.onVoiceChange?.(this.rooms.values());
  }

  public async updateSpaceMute(
    spaceId: string, clientId: string, voiceMuted: boolean, textMuted: boolean, deafened = false,
  ): Promise<void> {
    const presence = this.spaceVoices(spaceId,true).get(clientId);
    if (!presence) return;
    const room = this.findSpaceRoom(spaceId, presence.channelId)!;
    const member = room.members.get(presence.participantId)!;
    if (member.isHostMuted === voiceMuted && member.textMuted === textMuted && !!member.deafened === deafened) return;
    member.isHostMuted = voiceMuted;
    member.textMuted = textMuted;
    member.deafened = deafened;
    try {
      await Promise.all([
        this.livekit.setParticipantHostMuted(room.roomId, member.participantId, voiceMuted, textMuted, deafened, member.screenShare),
        voiceMuted ? this.presence.playback.stop(member.participantId) : undefined,
      ]);
    } catch (error) {
      // A partially applied media grant must not survive a failed change.
      if (room.members.get(member.participantId) === member) await this.detachMember(room, member);
      throw error;
    }
  }

  private async openRoom(
    nickname: string,
    clientId: string,
    roomName: string,
    ctx: RequestEndpointContext,
    options?: SpaceVoiceOptions,
  ): Promise<RoomJoinResult> {

    const spaceId = options?.spaceId;
    if (this.rooms.size >= this.config.maxActiveRooms) {
      throw Errors.roomFull('当前服务器活跃房间数已达上限，请稍后再试');
    }

    const roomId = generateRoomId();
    const participantId = generateParticipantId();
    const inviteCode = spaceId === undefined ? this.allocateUniqueInviteCode() : null;
    const nowIso = new Date(this.nowProvider()).toISOString();

    await this.livekit.ensureRoom(roomId, this.config.maxMembersPerRoom);

    const firstMember: RoomMember = {
      deviceKind: ctx.deviceKind,
      screenShare: ctx.screenShare,
      shareVersion: options ? ctx.shareVersion : undefined,
      participantId,
      clientId,
      nickname,
      role: !options || options.owner ? 'host' : 'member',
      isHostMuted: options?.voiceMuted ?? false,
      textMuted: options?.textMuted,
      deafened: options?.deafened,
      joinedAt: nowIso,
      joinedSeq: 1,
    };

    const room: RoomRecord = {
      roomId,
      roomName,
      spaceId,
      channelId: options?.channelId,
      isLocked: false,
      inviteActive: inviteCode !== null,
      inviteCode,
      members: new Map([[participantId, firstMember]]),
      kickedClientIds: new Set(),
      kickedParticipantIds: new Set(),
      createdAt: nowIso,
      nextJoinSeq: 2,
    };

    const session = signSessionToken(
      { sub: participantId, roomId, clientId, role: firstMember.role },
      this.config.sessionSigningSecret,
      this.config.sessionTtlSeconds,
      this.nowProvider(),
    );
    const livekitToken = await this.livekit.issueParticipantToken({
      roomId,
      participantId,
      nickname,
      role: firstMember.role,
      isHostMuted: firstMember.isHostMuted,
      screenShare: firstMember.screenShare,
      shareVersion: firstMember.shareVersion,
      textMuted: firstMember.textMuted,
      deafened: firstMember.deafened,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    firstMember.sessionExp = session.exp;
    this.presence.touch(firstMember);
    this.rooms.set(roomId, room);
    if (inviteCode) this.inviteCodeToRoomId.set(inviteCode, roomId);
    this.metrics.recordUserSeen(clientId);
    this.syncMetrics(!options);

    return {
      roomId,
      roomName,
      ...(inviteCode ? { inviteCode, inviteLink: buildInviteLink(ctx.baseUrl, inviteCode) } : {}),
      participantId,
      nickname,
      role: firstMember.role,
      isLocked: false,
      isHostMuted: firstMember.isHostMuted,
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
    options?: SpaceVoiceOptions,
  ): Promise<RoomJoinResult> {
    const existingMember = this.findMemberByClientId(room, clientId);

    if (room.isLocked && !existingMember && !options?.owner) {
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
    if (existingMember && options) {
      // Every explicit space admission gets a new voice identity. A delayed
      // leave or renew from a previous device can never target this one.
      member = {
        ...existingMember,
        participantId: generateParticipantId(),
        nickname,
        isHostMuted: options.voiceMuted,
        textMuted: options.textMuted,
      deafened: options.deafened,
      };
    } else if (existingMember) {
      if (!room.members.has(existingMember.participantId)) throw Errors.roomNotFound();
      existingMember.nickname = nickname;
      member = existingMember;
    } else {
      const participantId = generateParticipantId();
      member = {
        participantId,
        clientId,
        nickname,
        role: options?.owner ? 'host' : 'member',
        isHostMuted: options?.voiceMuted ?? false,
        textMuted: options?.textMuted,
      deafened: options?.deafened,
        joinedAt: new Date(this.nowProvider()).toISOString(),
        joinedSeq: room.nextJoinSeq,
      };
      room.nextJoinSeq += 1;
      if (!options) room.members.set(participantId, member);
    }

    member.deviceKind = ctx.deviceKind;
    member.screenShare = ctx.screenShare;
    member.shareVersion = options ? ctx.shareVersion : undefined;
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
      screenShare: member.screenShare,
      shareVersion: member.shareVersion,
      textMuted: member.textMuted,
      deafened: member.deafened,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    if (options) {
      if (this.rooms.get(room.roomId) !== room) throw Errors.roomNotFound();
      if (room.kickedClientIds.has(clientId)) throw Errors.participantKicked();
      if (existingMember) {
        if (room.members.get(existingMember.participantId) !== existingMember) throw Errors.roomNotFound();
        // Only retire the previous account's call after admission, permission
        // checks and token issuance succeed. Never remove a replacement by ID.
        // A LiveKit removal can take up to five seconds or fail. An outgoing
        // client may already be submitting /leave in response to the media
        // disconnect. Protect the incoming seat immediately, but do not report
        // a successful takeover to a polling client until removal succeeds.
        const transfer = {
          completion: Promise.resolve().then(() =>
            this.removeMedia(room, existingMember)),
          leaveRequested: false,
        };
        this.transfers.set(existingMember.participantId, transfer);
        try {
          await transfer.completion;
        } catch {
          if (transfer.leaveRequested && room.members.get(existingMember.participantId) === existingMember) {
            void this.detachMember(room, existingMember).catch(() => console.warn('voice.cleanup.transfer_leave'));
          }
          throw Errors.livekitUnavailable('未能切换语音设备，请稍后再试');
        } finally {
          this.transfers.delete(existingMember.participantId);
        }
        if (room.members.get(existingMember.participantId) !== existingMember) throw Errors.roomNotFound();
        this.markReplaced(existingMember);
        room.members.delete(existingMember.participantId);
        // A previous join may still be completing the media handshake. Sweep
        // that old, unrepeatable identity once more after it settles.
        this.presence.retryRemoval(room.roomId,existingMember.participantId,3000);
      }
      member.sessionExp = session.exp;
      room.members.set(member.participantId, member);
    }
    member.sessionExp=session.exp;
    this.presence.touch(member);
    this.metrics.recordUserSeen(clientId);
    this.syncMetrics(!options);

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

  // A second Android audio device cannot live on the microphone connection.
  // Bind its short grant to one current seat, never to a client-provided ID.
  public async issueDisplayAudio(token: string): Promise<{ livekitToken: string }> {
    const { room, member } = this.authenticateRoomMember(token, null);
    const allowed = () => {
      const active = this.authenticateRoomMember(token, room.roomId);
      if (active.member !== member || !room.spaceId || !member.screenShare || member.shareVersion !== 2 ||
          member.deviceKind !== 'mobile' || member.isHostMuted || this.transfers.has(member.participantId)) {
        throw Errors.unauthorized('当前语音没有共享设备声音的权限');
      }
    };
    allowed();
    for (let i = 0; ; i++) {
      if (await this.livekit.sharingScreen?.(room.roomId, member.participantId)) break;
      if (i >= 4) throw Errors.livekitUnavailable('画面尚未开始共享');
      await new Promise(resolve => setTimeout(resolve, 150 * (i + 1)));
      allowed();
    }
    allowed();
    const livekitToken = await this.livekit.issueParticipantToken({
      roomId: room.roomId, participantId: displayId(member.participantId),
      displayAudioOf: member.participantId, nickname: '共享声音', role: 'member',
      isHostMuted: false, textMuted: true, deafened: true, shareVersion: 2,
      ttlSeconds: this.displayTtl,
    });
    await this.presence.playback.issued(room.roomId, member.participantId, this.displayTtl, allowed);
    allowed();
    return { livekitToken };
  }

  private async removeMedia(room: RoomRecord, member: RoomMember): Promise<void> {
    await Promise.all([
      this.livekit.removeParticipant(room.roomId, member.participantId),
      this.presence.playback.stop(member.participantId),
    ]);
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

    // The gateway bounds removal time. Never issue or return credentials while
    // the outgoing voice identity is in transit. Re-check membership after
    // every asynchronous boundary, including failed transfers.
    const recheck = () => this.authenticateRoomMember(bearerToken, room.roomId, this.config.sessionRenewGraceSeconds);
    const initial = this.transfers.get(member.participantId);
    if (initial) {
      await initial.completion.catch(() => console.warn('voice.cleanup.transfer_wait'));
      recheck();
    }
    await this.livekit.ensureRoom(room.roomId, this.config.maxMembersPerRoom);
    const pending = this.transfers.get(member.participantId);
    if (pending) await pending.completion.catch(() => console.warn('voice.cleanup.renew_wait'));
    recheck();
    const { isHostMuted, textMuted, deafened } = member;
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
      isHostMuted,
      screenShare: member.screenShare,
      shareVersion: member.shareVersion,
      textMuted, deafened,
      ttlSeconds: this.config.livekitTokenTtlSeconds,
    });

    const current = this.transfers.get(member.participantId);
    if (current) await current.completion.catch(() => console.warn('voice.cleanup.renew_result'));
    recheck();
    if (isHostMuted !== member.isHostMuted || textMuted !== member.textMuted || deafened !== member.deafened) {
      throw Errors.livekitUnavailable('语音权限刚刚改变，请重新连接');
    }
    member.sessionExp = session.exp;
    this.presence.touch(member);
    if (room.spaceId) {
      this.onVoiceChange?.(this.rooms.values());
    }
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

  public async getRoomStateWithVoice(bearerToken: string, roomId: string): Promise<RoomStateResult> {
    const { member } = this.authenticateRoomMember(bearerToken, roomId);
    const { participantId } = member;
    if (!this.livekit.participantConnected || this.transfers.has(participantId)) {
      return this.getRoomState(bearerToken, roomId);
    }
    const connected = await this.livekit.participantConnected(roomId, participantId).catch(() => undefined);
    // Re-authenticate after the lookup. A kick, revocation or takeover during
    // the request invalidates the old caller's entire response, even on timeout.
    const state = this.getRoomState(bearerToken, roomId);
    if (typeof connected === 'boolean' && !this.transfers.has(participantId)) {
      state.voiceConnected = connected;
    }
    return state;
  }

  public getRoomState(bearerToken: string, roomId: string): RoomStateResult {
    const { room, member } = this.authenticateRoomMember(bearerToken, roomId, 0);
    if (room.spaceId) this.pruneExpiredSpaceVoices(room.spaceId);

    this.presence.touch(member);
    const members: RoomStateMemberView[] = Array.from(room.members.values())
      .filter(m=>this.presence.visible(m))
      .sort((a, b) => a.joinedSeq - b.joinedSeq)
      .map((m) => ({
        participantId: m.participantId,
        ...(room.spaceId ? {actorId: m.clientId} : {}),
        nickname: m.nickname,
        ...(m.deviceKind ? { deviceKind: m.deviceKind } : {}),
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
    const transfer = this.transfers.get(member.participantId);
    if (transfer) {
      transfer.leaveRequested = true;
      throw Errors.voiceReplaced();
    }
    await this.detachMember(room, member);
    return { ok: true };
  }

  public leaveSpaceVoice(spaceId: string, clientId: string, exceptRoom?: string): void {
    for (const room of this.rooms.values()) {
      if (room.spaceId !== spaceId || room.roomId === exceptRoom) continue;
      const member = this.findMemberByClientId(room, clientId);
      if (member) {
        if (exceptRoom) this.markReplaced(member);
        void this.detachMember(room, member).catch(() => console.warn('voice.cleanup.detach'));
      }
    }
  }

  private markReplaced(member: RoomMember) {
    const now = Math.floor(this.nowProvider() / 1000);
    for (const [id, until] of this.replaced) {
      if (until < now || this.replaced.size >= 4096) this.replaced.delete(id);
    }
    this.replaced.set(member.participantId, (member.sessionExp ?? now) + this.config.sessionRenewGraceSeconds);
  }

  public async revokeAccountVoice(actorId:string) {
    for (const room of this.rooms.values()) if (room.spaceId) {
      const member=this.findMemberByClientId(room,actorId);
      if (member)await this.detachMember(room,member,true);
    }
  }

  public async blockSpaceVoice(spaceId: string, clientId: string): Promise<void> {
    for(const room of this.rooms.values()){
      if(room.spaceId!==spaceId) continue;
      const member=this.findMemberByClientId(room,clientId);
      if(member) await this.detachMember(room,member,true);
    }
  }

  private async detachMember(room: RoomRecord, member: RoomMember, blocking = false): Promise<void> {
    // Update local access and host succession before any network round trip.
    room.members.delete(member.participantId);
    const closed = room.members.size === 0;
    if (closed) {
      if (room.inviteCode) {
        this.inviteCodeToRoomId.delete(room.inviteCode);
      }
      this.rooms.delete(room.roomId);
    } else if (!room.spaceId && member.role === 'host') {
      const nextHost = Array.from(room.members.values()).sort(
        (a, b) => a.joinedSeq - b.joinedSeq,
      )[0];
      if (nextHost) {
        nextHost.role = 'host';
      }
    }

    this.syncMetrics();
    try {
      await this.removeMedia(room, member);
    } catch {
      if (blocking) {
        // Membership is already revoked. Never report an unconfirmed media
        // disconnection as successful, and only retry the old participant ID.
        this.presence.retryRemoval(room.roomId,member.participantId,2000);
        if (closed) void this.livekit.deleteRoom(room.roomId).catch(() => console.warn('voice.cleanup.delete_room'));
        throw Errors.livekitUnavailable('已撤回此账号的频道权限，但还没确认语音断开，正在重试');
      }
      // Best effort for a voluntary disconnect.
    }
    if (closed) await this.livekit.deleteRoom(room.roomId);
  }

  public setRoomLock(
    bearerToken: string,
    roomId: string,
    locked: unknown,
  ): { ok: true; isLocked: boolean } {
    const { room } = this.authenticateHost(bearerToken, roomId);
    if (room.spaceId) throw Errors.invalidInput('请使用频道设置管理服务器频道');
    if (typeof locked !== 'boolean') {
      throw Errors.invalidInput('locked 字段必须为布尔值');
    }
    room.isLocked = locked;
    if (room.spaceId) this.onVoiceChange?.(this.rooms.values());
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
    if (room.spaceId) throw Errors.invalidInput('请使用服务器成员管理');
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

    await this.removeMedia(room, target);
    return { ok: true };
  }

  public async setParticipantHostMute(
    bearerToken: string,
    roomId: string,
    targetParticipantId: unknown,
    muted: unknown,
  ): Promise<{ ok: true; isHostMuted: boolean }> {
    const { room, host } = this.authenticateHost(bearerToken, roomId);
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

    if (room.spaceId) {
      if (!this.onSpaceMute) throw Errors.forbiddenHostOnly();
      await this.onSpaceMute(room.spaceId, host, target, muted);
      return { ok: true, isHostMuted: muted };
    }
    const previousState = target.isHostMuted;
    target.isHostMuted = muted;
    try {
      await this.livekit.setParticipantHostMuted(room.roomId, target.participantId, muted, target.textMuted, target.deafened, target.screenShare);
    } catch (err) {
      target.isHostMuted = previousState;
      throw err;
    }

    return { ok: true, isHostMuted: target.isHostMuted };
  }
}
