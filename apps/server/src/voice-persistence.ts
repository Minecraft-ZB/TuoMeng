import type { DatabaseSync } from 'node:sqlite';
import { isAppError } from './errors.js';
import type { RoomMember, RoomRecord, RoomService } from './room-service.js';
import type { SpaceService } from './space-service.js';

type Seat = Pick<
  RoomMember,
  'participantId' | 'clientId' | 'screenShare' | 'shareVersion' | 'deviceKind' | 'joinedAt' | 'joinedSeq' | 'sessionExp' | 'pendingChannelId'
>;
interface SavedRoom {
  roomId: string;
  channelId: string;
  spaceId: string;
  isLocked: boolean;
  createdAt: string;
  nextJoinSeq: number;
  kicked: string[];
  members: Seat[];
}

// Keep just the current seats, never their tokens. An atomic replacement on
// admission, transfer, renewal or departure also retires the previous device.
export function bindVoicePersistence(db: DatabaseSync, rooms: RoomService, spaces: SpaceService) {
  db.exec(
    'CREATE TABLE IF NOT EXISTS current_voice (singleton INTEGER PRIMARY KEY CHECK (singleton=1), entries TEXT NOT NULL) STRICT',
  );
  const save = db.prepare(
    'INSERT INTO current_voice VALUES(1,?) ON CONFLICT(singleton) DO UPDATE SET entries=excluded.entries',
  );
  let previous = String(db.prepare('SELECT entries FROM current_voice').get()?.entries ?? '[]');
  const restored: RoomRecord[] = [];
  for (const r of JSON.parse(previous) as SavedRoom[]) {
    const members = new Map<string, RoomMember>();
    let roomName = '';
    for (const m of r.members) {
      if (r.kicked.includes(m.clientId)) continue;
      try {
        const { roomName: name, ...grants } = spaces.restoreSeat(r.spaceId, r.channelId, m.clientId);
        roomName = name;
        members.set(m.participantId, { ...m, ...grants });
      } catch (e) {
        if (!isAppError(e)) throw e;
        // Removed member, changed password, access policy or deleted channel.
      }
    }
    if (members.size)
      restored.push({
        roomId: r.roomId,
        spaceId: r.spaceId,
        channelId: r.channelId,
        createdAt: r.createdAt,
        nextJoinSeq: r.nextJoinSeq,
        isLocked: r.isLocked,
        roomName,
        inviteActive: false,
        inviteCode: null,
        members,
        kickedClientIds: new Set(r.kicked),
        kickedParticipantIds: new Set(),
      });
  }
  rooms.onVoiceChange = (active) => {
    const next: SavedRoom[] = [];
    for (const r of active) {
      if (!r.spaceId || !r.channelId || !r.members.size) continue;
      const members = Array.from(r.members.values(), (m) => ({
        clientId: m.clientId,
        participantId: m.participantId,
        deviceKind: m.deviceKind,
        screenShare: m.screenShare,
        shareVersion: m.shareVersion,
        joinedAt: m.joinedAt,
        joinedSeq: m.joinedSeq,
        sessionExp: m.sessionExp,
        pendingChannelId: m.pendingChannelId,
      }));
      next.push({
        roomId: r.roomId,
        spaceId: r.spaceId,
        channelId: r.channelId,
        createdAt: r.createdAt,
        nextJoinSeq: r.nextJoinSeq,
        isLocked: r.isLocked,
        kicked: [...r.kickedClientIds],
        members,
      });
    }
    const data = JSON.stringify(next);
    if (data !== previous) {
      save.run(data);
      previous = data;
    }
  };
  rooms.resumeSpaces(restored);
}
