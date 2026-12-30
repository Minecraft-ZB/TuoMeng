import assert from 'node:assert/strict';
import { mkdtempSync, rmdirSync, unlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';
import { loadConfig } from '../config.js';
import type { LiveKitGateway } from '../livekit.js';
import { RoomService } from '../room-service.js';
import { SpaceService } from '../space-service.js';

const owner = { id: 'u_owner', nickname: '队长' };
const member = { id: 'u_member', nickname: '队员' };
const guest = { id: 'u_guest', nickname: '新朋友' };
const ctx = {
  baseUrl: 'https://voice.example.com',
  livekitUrl: 'wss://voice.example.com',
  clientIp: '127.0.0.1',
};
const config = loadConfig({ TUOMENG_ALLOW_DEV_DEFAULTS: 'true' });

function setup(db: DatabaseSync, gateway: Partial<LiveKitGateway> = {}) {
  const rooms = new RoomService(config, {
    async isReady() { return true; },
    async ensureRoom() {},
    async deleteRoom() {},
    async removeParticipant() {},
    async setParticipantHostMuted() {},
    async issueParticipantToken() { return 'mock-media'; },
    ...gateway,
  });
  return { rooms, spaces: new SpaceService(db, rooms, config) };
}

test('server membership and rotated invitations survive closing and reopening SQLite', () => {
  const dir = mkdtempSync(join(tmpdir(), 'tuomeng-spaces-'));
  const file = join(dir, 'test.sqlite');
  let db = new DatabaseSync(file);
  try {
    const { spaces } = setup(db);
    assert.throws(() => spaces.create(owner, '  '), { code: 'INVALID_INPUT' });
    const original = spaces.create(owner, ' 晚间小队 ');
    assert.match(original.inviteCode!, /^TS-[A-Z\d]{4}-[A-Z\d]{4}$/);
    const joined = spaces.join(member, original.inviteCode!.toLowerCase());
    assert.deepEqual(joined, { id: original.id, name: '晚间小队', role: 'member', memberCount: 2 });
    assert.deepEqual(spaces.join(member, original.inviteCode), joined);
    assert.throws(() => spaces.rotate(member, original.id), { code: 'FORBIDDEN_HOST_ONLY' });
    assert.throws(() => spaces.leave(owner, original.id), { code: 'INVALID_INPUT' });
    const rotated = spaces.rotate(owner, original.id);
    assert.notEqual(rotated.inviteCode, original.inviteCode);
    db.close();
    db = new DatabaseSync(file);
    const restarted = setup(db).spaces;
    assert.deepEqual(restarted.list(owner), [rotated]);
    assert.deepEqual(restarted.list(member), [joined]);
    assert.deepEqual(restarted.list(guest), []);
    assert.throws(() => restarted.join(guest, original.inviteCode), { code: 'INVITE_INVALID_OR_REVOKED' });
    assert.equal(restarted.join(guest, rotated.inviteCode).memberCount, 3);
  } finally {
    if (db.isOpen) db.close();
    unlinkSync(file);
    rmdirSync(dir);
  }
});

test('concurrent callers share one call, independent host and owner, no temporary invite', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces, rooms } = setup(db);
  const space = spaces.create(owner, '五排');
  spaces.join(member, space.inviteCode);
  await assert.rejects(spaces.voice(guest, space.id, ctx), { code: 'ROOM_NOT_FOUND' });
  const [first, second, reconnect] = await Promise.all([
    spaces.voice(member, space.id, ctx),
    spaces.voice(owner, space.id, ctx),
    spaces.voice(member, space.id, ctx),
  ]);
  assert.equal(first.roomId, second.roomId);
  assert.equal(first.participantId, reconnect.participantId);
  assert.equal(first.role, 'host');
  assert.equal(second.role, 'member');
  assert.equal(spaces.list(owner)[0]?.role, 'owner');
  for (const call of [first, second, reconnect]) {
    assert.equal('inviteCode' in call, false);
    assert.equal('inviteLink' in call, false);
  }
  const state = rooms.getRoomState(first.sessionToken, first.roomId);
  assert.equal(state.members.length, 2);
  assert.equal(state.inviteActive, false);
  assert.equal(state.inviteCode, null);
  assert.throws(() => rooms.rotateInvite(first.sessionToken, first.roomId, ctx), { code: 'INVALID_INPUT' });
  assert.throws(() => rooms.revokeInvite(first.sessionToken, first.roomId), { code: 'INVALID_INPUT' });
  for (const inviteCode of [space.inviteCode, space.id, first.roomId]) {
    await assert.rejects(rooms.joinRoom({ inviteCode, nickname: guest.nickname, clientId: guest.id }, ctx),
      { code: 'INVITE_INVALID_OR_REVOKED' });
  }
  await rooms.leaveRoom(first.sessionToken, first.roomId);
  assert.equal((await rooms.renewSession(second.sessionToken, ctx)).role, 'host');
  await rooms.leaveRoom(second.sessionToken, second.roomId);
  assert.equal(spaces.list(owner)[0]?.memberCount, 2);
  const reopened = await spaces.voice(member, space.id, ctx);
  assert.notEqual(reopened.roomId, first.roomId);
});

test('space voice respects locks and host mutes, leaving a space also leaves the active call', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const removed: string[] = [];
  const { spaces, rooms } = setup(db, {
    async removeParticipant(_roomId, participantId) { removed.push(participantId); },
  });
  const space = spaces.create(owner, '开黑');
  spaces.join(member, space.inviteCode);
  const host = await spaces.voice(owner, space.id, ctx);
  rooms.setRoomLock(host.sessionToken, host.roomId, true);
  await assert.rejects(spaces.voice(member, space.id, ctx), { code: 'ROOM_LOCKED' });
  rooms.setRoomLock(host.sessionToken, host.roomId, false);
  const call = await spaces.voice(member, space.id, ctx);
  await rooms.setParticipantHostMute(host.sessionToken, host.roomId, call.participantId, true);
  assert.equal((await spaces.voice(member, space.id, ctx)).isHostMuted, true);
  spaces.leave(member, space.id);
  assert.deepEqual(removed, [call.participantId]);
  assert.deepEqual(spaces.list(member), []);
  assert.equal(rooms.getRoomState(host.sessionToken, host.roomId).members.length, 1);
  await assert.rejects(rooms.renewSession(call.sessionToken, ctx), { code: 'UNAUTHORIZED' });
  await assert.rejects(spaces.voice(member, space.id, ctx), { code: 'ROOM_NOT_FOUND' });
});

test('leaving while the first voice request is in flight does not leave an active membership', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  let leaveDuringSetup: (() => void) | undefined;
  const { spaces, rooms } = setup(db, {
    async ensureRoom() {
      leaveDuringSetup?.();
      leaveDuringSetup = undefined;
    },
  });
  const space = spaces.create(owner, '开黑');
  spaces.join(member, space.inviteCode);
  leaveDuringSetup = () => spaces.leave(member, space.id);
  await assert.rejects(spaces.voice(member, space.id, ctx), { code: 'ROOM_NOT_FOUND' });
  const first = await spaces.voice(owner, space.id, ctx);
  assert.equal(first.role, 'host');
  assert.equal(rooms.getRoomState(first.sessionToken, first.roomId).members.length, 1);
});
