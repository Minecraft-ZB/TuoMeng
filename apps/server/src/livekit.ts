import { AccessToken, ParticipantInfo_State, RoomServiceClient, ServerError, TrackSource } from 'livekit-server-sdk';
import type { RoomRole } from './security.js';
import { Errors } from './errors.js';

// Only microphone and screen sharing are valid live sources. A manually
// muted mic is independent of the share. A moderator's mute blocks both.
function allowedSources(screenShare?: boolean) {
  return screenShare
    ? [TrackSource.MICROPHONE, TrackSource.SCREEN_SHARE, TrackSource.SCREEN_SHARE_AUDIO]
    : [TrackSource.MICROPHONE];
}

export const displayId = (id: string) => id + '.display-audio';

export interface IssueLiveKitTokenParams {
  shareVersion?: 2;
  displayAudioOf?: string;
  screenShare?: boolean;
  roomId: string;
  participantId: string;
  nickname: string;
  role: RoomRole;
  isHostMuted: boolean;
  textMuted?: boolean;
  deafened?: boolean;
  ttlSeconds: number;
}

export interface LiveKitGateway {
  isReady(): Promise<boolean>;
  sharingScreen?(roomId: string, participantId: string): Promise<boolean>;
  connectedSeats?(): Promise<number>;
  ensureRoom(roomId: string, maxParticipants: number): Promise<void>;
  deleteRoom(roomId: string): Promise<void>;
  removeParticipant(roomId: string, participantId: string): Promise<void>;
  participantConnected?(roomId: string, participantId: string): Promise<boolean | undefined>;
  renameParticipant?(roomId: string, participantId: string, nickname: string): Promise<void>;
  setParticipantHostMuted(roomId: string, participantId: string, muted: boolean, textMuted?: boolean, deafened?:boolean, screenShare?:boolean): Promise<void>;
  issueParticipantToken(params: IssueLiveKitTokenParams): Promise<string>;
}

function isNotFoundError(err: unknown): boolean {
  if (typeof err !== 'object' || err === null) {
    return false;
  }
  const record = err as Record<string, unknown>;
  if (record.status === 404 || record.statusCode === 404) {
    return true;
  }
  const code = typeof record.code === 'string' ? record.code.toLowerCase() : '';
  if (code === 'not_found' || code === 'notfound') {
    return true;
  }
  const message = typeof record.message === 'string' ? record.message.toLowerCase() : '';
  return (
    message.includes('not found') ||
    message.includes('does not exist') ||
    message.includes('participant does not exist') ||
    message.includes('requested room does not exist')
  );
}

async function withTimeout<T>(promise: Promise<T>, timeoutMs: number): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const timeoutPromise = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      reject(new Error(`LiveKit request timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    timer.unref();
  });
  try {
    return await Promise.race([promise, timeoutPromise]);
  } finally {
    if (timer) {
      clearTimeout(timer);
    }
  }
}

export class LiveKitServiceGateway implements LiveKitGateway {
  private readonly client: RoomServiceClient;
  private readonly apiKey: string;
  private readonly apiSecret: string;
  private readonly healthTimeoutMs: number;

  constructor(
    internalUrl: string,
    apiKey: string,
    apiSecret: string,
    healthTimeoutMs = 2000,
  ) {
    this.apiKey = apiKey;
    this.apiSecret = apiSecret;
    this.healthTimeoutMs = healthTimeoutMs;
    this.client = new RoomServiceClient(internalUrl, apiKey, apiSecret);
  }

  public async connectedSeats(): Promise<number> {
    const rooms = await withTimeout(this.client.listRooms([]), this.healthTimeoutMs);
    return rooms.reduce((sum, room) => sum + room.numParticipants, 0);
  }

  public async isReady(): Promise<boolean> {
    try {
      await withTimeout(this.client.listRooms([]), this.healthTimeoutMs);
      return true;
    } catch {
      return false;
    }
  }

  public async participantConnected(roomId: string, participantId: string): Promise<boolean | undefined> {
    try {
      const participant = await withTimeout(
        this.client.getParticipant(roomId, participantId),
        this.healthTimeoutMs,
      );
      if (participant.identity !== participantId) return undefined;
      if (participant.state === ParticipantInfo_State.ACTIVE) return true;
      if (participant.state === ParticipantInfo_State.DISCONNECTED) return false;
      // A stalled transition cannot be treated as healthy indefinitely. A
      // fresh handshake still gets a grace period and a second client probe.
      if (participant.state === ParticipantInfo_State.JOINING ||
          participant.state === ParticipantInfo_State.JOINED) {
        const joined = Number(participant.joinedAt) * 1000;
        if (joined > 0 && Date.now()-joined>15000) return false;
      }
      return undefined;
    } catch (err) {
      // A proxy 404 or a timeout is not evidence that the caller lost their seat.
      if (err instanceof ServerError && err.status === 404 && err.code === 'not_found') return false;
      return undefined;
    }
  }

  public async sharingScreen(roomId: string, participantId: string): Promise<boolean> {
    try {
      const p = await withTimeout(this.client.getParticipant(roomId, participantId), 1500);
      return p.identity === participantId && p.state === ParticipantInfo_State.ACTIVE &&
        p.permission?.canPublish === true &&
        p.tracks.some(track => track.source === TrackSource.SCREEN_SHARE && !track.muted);
    } catch (err) {
      if (isNotFoundError(err)) return false;
      throw Errors.livekitUnavailable();
    }
  }

  public async ensureRoom(roomId: string, maxParticipants: number): Promise<void> {
    try {
      await withTimeout(
        this.client.createRoom({
          name: roomId,
          emptyTimeout: 300,
          departureTimeout: 60,
          // The room service enforces the people limit. Reserve one
          // publish-only playback connection per person, never a voice seat.
          maxParticipants: 2 * maxParticipants,
        }),
        5000,
      );
    } catch {
      throw Errors.livekitUnavailable();
    }
  }

  public async deleteRoom(roomId: string): Promise<void> {
    try {
      await withTimeout(this.client.deleteRoom(roomId), 5000);
    } catch (err) {
      if (isNotFoundError(err)) {
        return;
      }
      // Best-effort cleanup on leave; do not crash caller
    }
  }

  public async removeParticipant(roomId: string, participantId: string): Promise<void> {
    try {
      await withTimeout(this.client.removeParticipant(roomId, participantId), 5000);
    } catch (err) {
      if (isNotFoundError(err)) {
        return;
      }
      throw Errors.livekitUnavailable();
    }
  }

  public async setParticipantHostMuted(
    roomId: string,
    participantId: string,
    muted: boolean,
    textMuted = false,
    deafened = false,
    screenShare = false,
  ): Promise<void> {
    try {
      await withTimeout(
        this.client.updateParticipant(roomId, participantId, {
          permission: {
            canPublish: !muted,
            canPublishSources: muted ? [] : allowedSources(screenShare),
            canSubscribe: !deafened,
            canPublishData: !textMuted,
            canUpdateMetadata: false,
          },
        }),
        5000,
      );
    } catch (err) {
      if (isNotFoundError(err)) {
        // Participant is not actively connected to LiveKit yet; state + future tokens enforce canPublish.
        return;
      }
      throw Errors.livekitUnavailable();
    }

    if (!muted) {
      return;
    }

    try {
      const participant = await withTimeout(
        this.client.getParticipant(roomId, participantId),
        5000,
      );
      const tracks = participant.tracks ?? [];
      for (const track of tracks) {
        if (track.sid && !track.muted) {
          try {
            await withTimeout(
              this.client.mutePublishedTrack(roomId, participantId, track.sid, true),
              5000,
            );
          } catch (trackErr) {
            if (!isNotFoundError(trackErr)) {
              throw trackErr;
            }
          }
        }
      }
    } catch (err) {
      if (isNotFoundError(err)) {
        return;
      }
      throw Errors.livekitUnavailable();
    }
  }

  public async renameParticipant(roomId: string, participantId: string, nickname: string): Promise<void> {
    await withTimeout(this.client.updateParticipant(roomId, participantId, { name: nickname }), 3000);
  }

  public async issueParticipantToken(params: IssueLiveKitTokenParams): Promise<string> {
    const playback = params.displayAudioOf !== undefined;
    if (playback && (!params.displayAudioOf || params.participantId !== displayId(params.displayAudioOf) ||
        params.isHostMuted || params.role !== 'member')) throw Errors.unauthorized();
    const token = new AccessToken(this.apiKey, this.apiSecret, {
      identity: params.participantId,
      name: params.nickname,
      metadata: JSON.stringify({
        role: params.role,
        isHostMuted: params.isHostMuted,
        screenShare: !playback && params.screenShare === true,
        shareVersion: params.shareVersion,
        displayAudioOf: params.displayAudioOf,
      }),
      ttl: playback ? Math.min(45, params.ttlSeconds) : params.ttlSeconds,
    });

    token.addGrant({
      roomJoin: true,
      room: params.roomId,
      roomRecord: false,
      canPublish: !params.isHostMuted,
      canPublishSources: playback ? [TrackSource.SCREEN_SHARE_AUDIO] :
        params.isHostMuted ? [] : allowedSources(params.screenShare),
      canSubscribe: !playback && !params.deafened,
      canPublishData: !playback && !params.textMuted,
      canUpdateOwnMetadata: false,
    });

    return token.toJwt();
  }
}
