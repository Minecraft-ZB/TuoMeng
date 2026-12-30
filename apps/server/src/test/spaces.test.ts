import assert from 'node:assert/strict';
import { mkdtempSync, rmdirSync, unlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import test from 'node:test';
import { Readable } from 'node:stream';
import type { IncomingMessage } from 'node:http';
import { TokenVerifier } from 'livekit-server-sdk';
import { loadConfig } from '../config.js';
import { IdentityService } from '../identity-service.js';
import { LiveKitServiceGateway, type LiveKitGateway } from '../livekit.js';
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

function setup(db: DatabaseSync, gateway: Partial<LiveKitGateway> = {}, nowProvider?: () => number) {
  new IdentityService(db, []);
  for (const { id, nickname } of [owner, member, guest]) {
    db.prepare('INSERT OR IGNORE INTO identity_users(id, nickname) VALUES (?, ?)').run(id, nickname);
  }
  const rooms = new RoomService(config, {
    async isReady() { return true; },
    async ensureRoom() {},
    async deleteRoom() {},
    async removeParticipant() {},
    async setParticipantHostMuted() {},
    async issueParticipantToken() { return 'mock-media'; },
    ...gateway,
  }, { nowProvider });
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

test('concurrent callers share one call, only the persistent owner hosts, no temporary invite', async t => {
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
  assert.equal(first.role, 'member');
  assert.equal(second.role, 'host');
  assert.equal(spaces.list(owner)[0]?.role, 'owner');
  for (const call of [first, second, reconnect]) {
    assert.equal('inviteCode' in call, false);
    assert.equal('inviteLink' in call, false);
  }
  const state = rooms.getRoomState(first.sessionToken, first.roomId);
  assert.equal(state.members.length, 2);
  assert.equal(state.inviteActive, false);
  assert.equal(state.inviteCode, null);
  assert.throws(() => rooms.rotateInvite(first.sessionToken, first.roomId, ctx), { code: 'FORBIDDEN_HOST_ONLY' });
  assert.throws(() => rooms.revokeInvite(second.sessionToken, second.roomId), { code: 'INVALID_INPUT' });
  for (const inviteCode of [space.inviteCode, space.id, first.roomId]) {
    await assert.rejects(rooms.joinRoom({ inviteCode, nickname: guest.nickname, clientId: guest.id }, ctx),
      { code: 'INVITE_INVALID_OR_REVOKED' });
  }
  assert.equal((await rooms.renewSession(second.sessionToken, ctx)).role, 'host');
  await rooms.leaveRoom(second.sessionToken, second.roomId);
  assert.equal((await rooms.renewSession(first.sessionToken, ctx)).role, 'member');
  await rooms.leaveRoom(first.sessionToken, first.roomId);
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

test('legacy SQLite gets exactly one default channel, retains owner, roles and moderation on restart', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  db.exec(`
    CREATE TABLE spaces (id TEXT PRIMARY KEY, name TEXT NOT NULL, owner_id TEXT NOT NULL, invite_code TEXT NOT NULL UNIQUE) STRICT;
    CREATE TABLE space_members (space_id TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE, actor_id TEXT NOT NULL,
      PRIMARY KEY(space_id, actor_id)) STRICT;
    INSERT INTO spaces VALUES ('a1', '老小队', 'u_owner', 'TS-AAAA-BBBB');
    INSERT INTO space_members VALUES ('a1','u_member'), ('a1','u_owner'), ('a1','u_guest');
  `);
  const { spaces } = setup(db);
  assert.equal(spaces.details(owner, 'a1').role, 'owner');
  await spaces.changeChannel(owner, 'a1', { action: 'rename', channelId: 'default', name: '休息区' });
  await spaces.changeMember(owner, 'a1', { action: 'admin', userId: member.id, enabled: true });
  await spaces.changeMember(member, 'a1', { action: 'textMute', userId: guest.id, enabled: true });
  await spaces.changeMember(member, 'a1', { action: 'block', userId: guest.id, enabled: true });
  const restarted = setup(db).spaces;
  assert.deepEqual(restarted.details(member, 'a1').channels.map(c => c.name), ['休息区']);
  assert.deepEqual(restarted.list(member), [{ id: 'a1', name: '老小队', role: 'admin', memberCount: 2 }]);
  assert.throws(() => restarted.join(guest, 'TS-AAAA-BBBB'), { code: 'PARTICIPANT_KICKED' });
  await restarted.changeMember(member, 'a1', { action: 'block', userId: guest.id, enabled: false });
  restarted.leave(guest, 'a1');
  restarted.join(guest, 'TS-AAAA-BBBB');
  assert.throws(() => restarted.chat.post(guest, 'a1', 'default', '测试'), { code: 'FORBIDDEN_HOST_ONLY' });
  const poll = () => restarted.chat.history(guest, 'a1', 'default', new URLSearchParams('after=1'));
  assert.equal(poll().textMuted, true);
  assert.equal(restarted.chat.history(member, 'a1', 'default', new URLSearchParams()).textMuted, false);
  await restarted.changeMember(member, 'a1', { action: 'textMute', userId: guest.id, enabled: false });
  assert.equal(poll().textMuted, false);
  restarted.leave(member, 'a1');
  assert.equal(restarted.join(member, 'TS-AAAA-BBBB').role, 'member');
});

test('only owners appoint admins, moves require live members and preserve calls until admission succeeds', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { rooms, spaces } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '小队');
  spaces.join(member, inviteCode);
  spaces.join(guest, inviteCode);
  const forbidden = { code: 'FORBIDDEN_HOST_ONLY' };
  const invalid = { code: 'INVALID_INPUT' };
  const promote = { action: 'admin', userId: member.id, enabled: true };
  const create = { action: 'create', name: '第二频道' };
  await assert.rejects(spaces.changeMember(member, id, promote), forbidden);
  await assert.rejects(spaces.changeChannel(member, id, create), forbidden);
  await spaces.changeMember(owner, id, promote);
  await assert.rejects(spaces.changeMember(member, id, { ...promote, userId: guest.id }), forbidden);
  for (const target of [owner, member]) {
    await assert.rejects(spaces.changeMember(member, id, { userId: target.id, action: 'block', enabled: true }), forbidden);
  }
  const { channels } = await spaces.changeChannel(member, id, create);
  const channelId = channels[1]!.id;
  const move = { action: 'move', userId: guest.id, channelId };
  const remove = { action: 'delete', channelId };
  await assert.rejects(spaces.changeChannel(member, id, create), invalid);
  await assert.rejects(spaces.changeChannel(member, id, { ...remove, channelId: 'default' }), invalid);
  await assert.rejects(spaces.changeMember(member, id, move), invalid);
  const before = await spaces.voice(guest, id, ctx);
  const other = await spaces.voice(owner, id, ctx, channelId);
  assert.equal(before.channelId, 'default');
  assert.notEqual(before.roomId, other.roomId);
  const details = await spaces.changeMember(member, id, move);
  const pending = details.members.find(m => m.id === guest.id)!;
  assert.equal(pending.pendingChannelId, channelId);
  assert.equal(pending.participantId, before.participantId);
  assert.equal(pending.channelId, 'default');
  rooms.setRoomLock(other.sessionToken, other.roomId, true);
  await assert.rejects(spaces.voice(guest, id, ctx, channelId), { code: 'ROOM_LOCKED' });
  assert.equal(rooms.getRoomState(before.sessionToken, before.roomId).members.length, 1);
  rooms.setRoomLock(other.sessionToken, other.roomId, false);
  const switched = await spaces.voice(guest, id, ctx, channelId);
  assert.equal(switched.roomId, other.roomId);
  assert.throws(() => rooms.getRoomState(before.sessionToken, before.roomId), { code: 'ROOM_NOT_FOUND' });
  assert.equal(spaces.details(guest, id).members.find(m => m.id === guest.id)?.pendingChannelId, undefined);
  const renamed = await spaces.changeChannel(member, id, { action: 'rename', channelId, name: '改名' });
  assert.deepEqual(renamed.channels.map(c => c.voiceCount), [0, 2]);
  assert.equal(rooms.getRoomState(other.sessionToken, other.roomId).roomName, '改名');
  await assert.rejects(spaces.changeChannel(member, id, remove), invalid);
  await rooms.leaveRoom(other.sessionToken, other.roomId);
  await rooms.leaveRoom(switched.sessionToken, switched.roomId);
  assert.equal((await spaces.changeChannel(member, id, remove)).channels.length, 1);
  await spaces.changeMember(owner, id, { ...promote, enabled: false });
  await assert.rejects(spaces.changeChannel(member, id, create), forbidden);
});

test('admin mutes immediately reach media, survive renew and rejoin, and blocking revokes access', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const grants: Array<[boolean, boolean]> = [];
  const removed: string[] = [];
  // Exercise production JWT generation and verification offline, mock only the media transport.
  const signer = new LiveKitServiceGateway(ctx.baseUrl, config.livekitApiKey, config.livekitApiSecret);
  const verifier = new TokenVerifier(config.livekitApiKey, config.livekitApiSecret);
  const { rooms, spaces } = setup(db, {
    async issueParticipantToken(params) { return signer.issueParticipantToken(params); },
    async removeParticipant(_room, id) { removed.push(id); },
    async setParticipantHostMuted(_room, _id, voice, text) { grants.push([voice, !!text]); },
  });
  const { id, inviteCode } = spaces.create(owner, '周末');
  spaces.join(member, inviteCode);
  spaces.join(guest, inviteCode);
  await spaces.changeMember(owner, id, { action: 'admin', userId: member.id, enabled: true });
  const act = (action: string, enabled: boolean) => spaces.changeMember(member, id, { action, enabled, userId: guest.id });
  const call = await spaces.voice(guest, id, ctx);
  assert.equal((await verifier.verify(call.livekitToken)).video?.canPublish, true);
  await act('voiceMute', true);
  await act('textMute', true);
  assert.deepEqual(grants, [[true, false], [true, true]]);
  const renew = await rooms.renewSession(call.sessionToken, ctx);
  assert.equal(renew.isHostMuted, true);
  assert.equal((await verifier.verify(renew.livekitToken)).video?.canPublish, false);
  assert.equal((await verifier.verify(renew.livekitToken)).video?.canPublishData, false);
  await rooms.leaveRoom(call.sessionToken, call.roomId);
  const again = await spaces.voice(guest, id, ctx);
  assert.equal(again.isHostMuted, true);
  assert.equal((await verifier.verify(again.livekitToken)).video?.canPublish, false);
  await act('voiceMute', false);
  assert.deepEqual(grants.at(-1), [false, true]);
  await act('block', true);
  assert.equal(removed.at(-1), again.participantId);
  await assert.rejects(rooms.renewSession(again.sessionToken, ctx), { code: 'ROOM_NOT_FOUND' });
  await assert.rejects(spaces.voice(guest, id, ctx), { code: 'PARTICIPANT_KICKED' });
  assert.equal(spaces.details(member, id).members.find(m => m.id === guest.id)?.blocked, true);
  await spaces.changeMember(owner, id, { action: 'admin', userId: member.id, enabled: false });
  assert.ok(!spaces.details(member, id).members.some(m => m.id === guest.id));
});

test('uploads enforce streaming byte limits, re-check membership, and cascade file removal with history', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '文件');
  const channelId = (await spaces.changeChannel(owner, id, { action: 'create', name: '共享' })).channels[1]!.id;
  const { chat } = spaces;
  spaces.join(member, inviteCode);
  const upload = (chunks: Iterable<Buffer> | AsyncIterable<Buffer>) => {
    const req = Readable.from(chunks) as IncomingMessage;
    req.headers = { 'x-file-name': 'photo.bin' };
    return chat.upload(() => member, id, channelId, req);
  };
  const max = Buffer.alloc(10 * 1024 * 1024);
  await assert.rejects(upload([max, Buffer.alloc(1)]), { code: 'INVALID_INPUT' });
  await assert.rejects(upload((async function* () {
    yield Buffer.from('a');
    await spaces.changeMember(owner, id, { action: 'block', userId: member.id, enabled: true });
    yield Buffer.from('b');
  })()), { code: 'PARTICIPANT_KICKED' });
  assert.equal(chat.history(owner, id, channelId, new URLSearchParams()).messages.length, 0);
  await spaces.changeMember(owner, id, { action: 'block', userId: member.id, enabled: false });
  assert.equal((await upload([max])).attachment?.sizeBytes, max.length);
  await spaces.changeChannel(owner, id, { action: 'delete', channelId, confirmHistory: true });
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_files').get()?.n, 0);
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_messages').get()?.n, 0);
});

test('media service outage cannot hide a failed disconnect or roll back a persistent restriction', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces, rooms } = setup(db, {
    async removeParticipant() { throw new Error('offline'); },
    async setParticipantHostMuted() { throw new Error('offline'); },
  });
  const { id, inviteCode } = spaces.create(owner, '临时离线');
  spaces.join(member, inviteCode);
  const first = await spaces.voice(member, id, ctx);
  const restrict = (action: string) => spaces.changeMember(owner, id, { action, userId: member.id, enabled: true });
  await assert.rejects(restrict('voiceMute'), /offline/);
  assert.throws(() => rooms.getRoomState(first.sessionToken, first.roomId), { code: 'ROOM_NOT_FOUND' });
  const muted = await spaces.voice(member, id, ctx);
  assert.equal(muted.isHostMuted, true);
  await assert.rejects(restrict('block'), { code: 'LIVEKIT_UNAVAILABLE' });
  assert.throws(() => rooms.getRoomState(muted.sessionToken, muted.roomId), { code: 'ROOM_NOT_FOUND' });
  assert.throws(() => spaces.details(member, id), { code: 'PARTICIPANT_KICKED' });
  await assert.rejects(spaces.voice(member, id, ctx), { code: 'PARTICIPANT_KICKED' });
});

test('crashed clients release voice and pending moves after renewal grace, healthy calls stay connected', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  let now = 1_800_000_000_000;
  const { spaces, rooms } = setup(db, {}, () => now);
  const { id, inviteCode } = spaces.create(owner, '晚间通话');
  spaces.join(member, inviteCode);
  const channelId = (await spaces.changeChannel(owner, id, { action: 'create', name: '休息区' })).channels[1]!.id;
  const live = await spaces.voice(owner, id, ctx);
  await spaces.voice(member, id, ctx);
  await spaces.changeMember(owner, id, { action: 'move', userId: member.id, channelId });
  now += (config.sessionTtlSeconds + config.sessionRenewGraceSeconds) * 1000;
  const remove = { action: 'delete', channelId };
  await assert.rejects(spaces.changeChannel(owner, id, remove), { code: 'INVALID_INPUT' });
  const renewed = await rooms.renewSession(live.sessionToken, ctx);
  now += 1000;
  const updated = await spaces.changeChannel(owner, id, remove);
  assert.equal(updated.channels[0]?.voiceCount, 1);
  assert.equal(updated.members.find(m => m.id === member.id)?.channelId, undefined);
  assert.equal(rooms.getRoomState(renewed.sessionToken, live.roomId).members.length, 1);
});
