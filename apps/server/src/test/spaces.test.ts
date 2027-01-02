import { AttachmentStorage, checksum } from '../attachment-storage.js';
import { rmSync, writeFileSync } from 'node:fs';
import { bindVoicePersistence } from '../voice-persistence.js';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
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
import { RoomService, voiceContext } from '../room-service.js';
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

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>(done => { resolve = done; });
  return { resolve, promise };
}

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

test('live policy changes revoke voice, queued moves, reads and writes across renewals', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const removed: string[] = [];
  const permissions: [boolean, boolean | undefined][] = [];
  const { spaces, rooms } = setup(db, {
    async removeParticipant(_, id) { removed.push(id); },
    async setParticipantHostMuted(_, __, audio, text) { permissions.push([audio, text]); },
  });
  const { id, inviteCode } = spaces.create(owner, '设置');
  spaces.join(member, inviteCode);
  spaces.join(guest, inviteCode);
  const policy = (body: Record<string, unknown>) => spaces.changeChannel(owner, id, {
    action: 'settings', channelId: 'default', ...body,
  });
  const host = await spaces.voice(owner, id, ctx);
  const call = await spaces.voice(member, id, ctx);
  await policy({ writeAccess: 'admin' });
  assert.deepEqual(permissions, [[true, true]]);
  assert.equal((await rooms.renewSession(call.sessionToken, ctx)).isHostMuted, true);
  assert.throws(() => spaces.chat.history(member, id, 'default', new URLSearchParams()), { code: 'INVALID_INPUT' });
  assert.throws(() => spaces.chat.post(member, id, 'default', '禁止'), { code: 'INVALID_INPUT' });
  await spaces.changeMember(owner, id, { action: 'voiceMute', userId: member.id, enabled: false });
  assert.equal((await rooms.renewSession(call.sessionToken, ctx)).isHostMuted, true);
  await spaces.changeMember(owner, id, { action: 'admin', userId: member.id, enabled: true });
  assert.equal((await rooms.renewSession(call.sessionToken, ctx)).isHostMuted, false);
  await policy({ access: 'admin' });
  await assert.rejects(spaces.voice(guest, id, ctx), { code: 'FORBIDDEN_HOST_ONLY' });
  const second = (await spaces.changeChannel(owner, id, { action: 'create', name: '其他' })).channels[1]!.id;
  const elsewhere = await spaces.voice(guest, id, ctx, second);
  await assert.rejects(spaces.changeMember(owner, id,
    { action: 'move', userId: guest.id, channelId: 'default' }), { code: 'FORBIDDEN_HOST_ONLY' });
  await policy({ access: 'member' });
  await spaces.changeMember(owner, id, { action: 'move', userId: guest.id, channelId: 'default' });
  assert.equal(rooms.spaceVoices(id).get(guest.id)?.pendingChannelId, 'default');
  await policy({ access: 'owner' });
  assert.equal(rooms.spaceVoices(id).get(guest.id)?.pendingChannelId, undefined);
  assert.equal(rooms.spaceVoices(id).get(guest.id)?.participantId, elsewhere.participantId);
  assert.deepEqual(removed, [call.participantId]);
  await assert.rejects(rooms.renewSession(call.sessionToken, ctx), { code: 'UNAUTHORIZED' });
  assert.equal(rooms.getRoomState(host.sessionToken, host.roomId).members.length, 1);
  assert.throws(() => spaces.chat.history(member, id, 'default', new URLSearchParams()), { code: 'FORBIDDEN_HOST_ONLY' });
  await assert.rejects(spaces.changeChannel(member, id, {
    action: 'settings', channelId: 'default', access: 'member',
  }), { code: 'FORBIDDEN_HOST_ONLY' });
  await assert.rejects(spaces.changeMember(member, id, {
    action: 'roles', userId: guest.id, roles: [],
  }), { code: 'FORBIDDEN_HOST_ONLY' });
  await policy({ access: 'member', writeAccess: 'member' });
  const old = await spaces.voice(member, id, ctx);
  await policy({ password: randomUUID() });
  assert.ok(removed.includes(old.participantId));
  await assert.rejects(rooms.renewSession(old.sessionToken, ctx), { code: 'UNAUTHORIZED' });
  await assert.rejects(spaces.voice(member, id, ctx), { code: 'ROOM_LOCKED' });
  assert.equal(rooms.getRoomState(host.sessionToken, host.roomId).members.length, 1);
});

test('a late renewal cannot restore access after changing the allowed identity in a live call', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  let delay = false;
  const paused = deferred();
  const resume = deferred();
  const { spaces, rooms } = setup(db, {
    async issueParticipantToken() {
      if (delay) {
        paused.resolve();
        await resume.promise;
      }
      return 'mock';
    },
  });
  const { id, inviteCode } = spaces.create(owner, '身份');
  spaces.join(member, inviteCode);
  await spaces.settings(owner, id, { roles: ['战队', '练习'] });
  const assign = (roles: string[]) => spaces.changeMember(owner, id, { action: 'roles', userId: member.id, roles });
  await assign(['战队', '练习']);
  await spaces.changeChannel(owner, id, { action: 'settings', channelId: 'default',
    access: 'roles', roles: ['练习'], writeAccess: 'roles', writeRoles: ['战队'] });
  await assert.rejects(spaces.settings(owner, id, { roles: [] }), { code: 'INVALID_INPUT' });
  assert.deepEqual(spaces.details(owner, id).roles, ['战队', '练习']);
  const call = await spaces.voice(member, id, ctx);
  delay = true;
  const renewed = rooms.renewSession(call.sessionToken, ctx);
  await paused.promise;
  await assign(['战队']);
  resume.resolve();
  await assert.rejects(renewed, { code: 'ROOM_NOT_FOUND' });
  await assert.rejects(spaces.voice(member, id, ctx), { code: 'FORBIDDEN_HOST_ONLY' });
  assert.equal(rooms.spaceVoices(id).size, 0);
});

test('unlock is account and channel scoped, expires on password change, block or leave', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  let { spaces } = setup(db);
  const password = randomUUID();
  const replacement = randomUUID();
  const { id, inviteCode } = await spaces.createWithPassword(owner, '保护', undefined, password);
  await spaces.joinWithPassword(member, inviteCode, password);
  await spaces.joinWithPassword(guest, inviteCode, password);
  const protect = (channelId: string, secret: string) =>
    spaces.changeChannel(owner, id, { action: 'settings', channelId, password: secret });
  const detail = await protect('default', password);
  const text = detail.channels.find(c => c.kind === 'text')!.id;
  await protect(text, password);
  const hashes = [db.prepare('SELECT password_digest FROM space_settings').get()?.password_digest,
    ...db.prepare('SELECT password_digest FROM channel_settings').all().map(r => r.password_digest)];
  assert.equal(new Set(hashes).size, 3);
  assert.ok(hashes.every(hash => !!hash && hash !== password));
  const unlock = (secret: string) =>
    spaces.changeChannel(member, id, { action: 'unlock', channelId: text, password: secret });
  await unlock(password);
  const req = Readable.from([Buffer.from('demo')]) as IncomingMessage;
  req.headers = { 'x-file-name': 'test.txt' };
  const file = (await spaces.chat.upload(() => member, id, text, req)).attachment!.id;
  spaces = setup(db).spaces;
  assert.equal(spaces.chat.download(member, id, text, file).name, 'test.txt');
  assert.throws(() => spaces.chat.download(guest, id, text, file), { code: 'ROOM_LOCKED' });
  await assert.rejects(spaces.voice(member, id, ctx), { code: 'ROOM_LOCKED' });
  await protect(text, replacement);
  assert.throws(() => spaces.chat.download(member, id, text, file), { code: 'ROOM_LOCKED' });
  await assert.rejects(unlock(password), { code: 'ROOM_LOCKED' });
  await unlock(replacement);
  const block = (enabled: boolean) => spaces.changeMember(owner, id, { action: 'block', userId: member.id, enabled });
  await block(true);
  await block(false);
  assert.throws(() => spaces.details(member, id), {code:'ROOM_NOT_FOUND'});
  await spaces.joinWithPassword(member,inviteCode,password);
  assert.throws(() => spaces.chat.download(member, id, text, file), { code: 'ROOM_LOCKED' });
  await unlock(replacement);
  spaces.leave(member, id);
  await spaces.joinWithPassword(member, inviteCode, password);
  assert.throws(() => spaces.chat.download(member, id, text, file), { code: 'ROOM_LOCKED' });
  await protect(text, '');
  assert.equal(spaces.chat.download(member, id, text, file).name, 'test.txt');
});

test('visitor history deduplicates accounts and space deletion is isolated and cascades to files', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces, rooms } = setup(db);
  const kept = spaces.create(owner, '同名');
  const keptText = spaces.details(owner, kept.id).channels.find(c => c.kind === 'text')!.id;
  spaces.chat.post(owner, kept.id, keptText, '保留');
  const { id, inviteCode } = spaces.create(owner, '同名');
  spaces.join(member, inviteCode);
  spaces.join(guest, inviteCode);
  await spaces.changeMember(owner, id, { action: 'admin', userId: member.id, enabled: true });
  await spaces.settings(owner, id, { roles: ['访客'] });
  await spaces.changeMember(owner, id, { action: 'roles', userId: guest.id, roles: ['访客'] });
  const req = Readable.from([Buffer.from('test')]) as IncomingMessage;
  req.headers = { 'x-file-name': 'message.txt' };
  await spaces.chat.upload(() => guest, id, spaces.details(guest, id).channels.find(c => c.kind === 'text')!.id, req);
  spaces.leave(guest, id);
  assert.equal(spaces.details(member, id).memberCount, 2);
  assert.equal(spaces.details(member, id).totalMembers, 3);
  assert.deepEqual(spaces.details(member, id).formerMembers, [guest]);
  spaces.join(guest, inviteCode);
  assert.equal(spaces.details(guest, id).totalMembers, 3);
  assert.deepEqual(spaces.details(guest, id).members.find(m => m.id === guest.id)?.roles, []);
  assert.deepEqual(spaces.details(owner, id).formerMembers, []);
  spaces.leave(guest, id);
  await spaces.changeMember(owner, id, { action: 'admin', userId: member.id, enabled: false });
  assert.deepEqual(spaces.details(member, id).formerMembers, []);
  assert.deepEqual(setup(db).spaces.details(owner, id).formerMembers, [guest]);
  const call = await spaces.voice(member, id, ctx);
  await assert.rejects(spaces.deleteSpace(owner, id, '同名'), { code: 'INVALID_INPUT' });
  await rooms.leaveRoom(call.sessionToken, call.roomId);
  await spaces.deleteSpace(owner, id, '同名');
  assert.equal(spaces.list(member).length, 0);
  assert.equal(spaces.chat.history(owner, kept.id, keptText, new URLSearchParams()).messages[0]?.text, '保留');
  assert.equal(db.prepare('SELECT count(*) n FROM space_files').get()?.n, 0);
  assert.deepEqual(db.prepare('PRAGMA foreign_key_check').all(), []);
  for (const table of ['space_settings', 'space_members', 'space_visitors', 'space_permissions', 'space_roles',
    'space_member_roles', 'space_channels', 'channel_settings', 'channel_unlocks', 'space_messages']) {
    assert.equal(db.prepare('SELECT count(*) n FROM ' + table + ' WHERE space_id = ?').get(id)?.n, 0, table);
  }
});

test('a failed device transfer keeps the original voice seat and a suspended renewal never wins it back', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const paused = deferred(), resume = deferred();
  let fail = false, delay = false, failRemoval = false;
  const removed: string[] = [];
  let onRemove: (() => void) | undefined;
  const { spaces, rooms } = setup(db, {
    async issueParticipantToken() {
      if (fail) throw new Error('issue failed');
      if (delay) {
        delay = false;
        paused.resolve();
        await resume.promise;
      }
      return 'mock';
    },
    async removeParticipant(_, participantId) {
      if (failRemoval) throw new Error('unavailable');
      removed.push(participantId);
      onRemove?.();
    },
  });
  const { id, inviteCode } = spaces.create(owner, '多设备');
  spaces.join(member, inviteCode);
  const first = await spaces.voice(member, id, ctx);
  const text = spaces.details(member, id).channels.find(c => c.kind === 'text')!;
  await assert.rejects(spaces.voice(member, id, ctx, text.id), { code: 'INVALID_INPUT' });
  fail = true;
  await assert.rejects(spaces.voice(member, id, ctx), /issue failed/);
  fail = false;
  failRemoval = true;
  await assert.rejects(spaces.voice(member, id, ctx), { code: 'LIVEKIT_UNAVAILABLE' });
  failRemoval = false;
  assert.deepEqual(removed, []);
  assert.equal(rooms.getRoomState(first.sessionToken, first.roomId).members[0]?.participantId, first.participantId);
  delay = true;
  const renewal = rooms.renewSession(first.sessionToken, ctx);
  await paused.promise;
  onRemove = () => {
    assert.equal(rooms.getRoomState(first.sessionToken, first.roomId).members[0]?.participantId, first.participantId);
  };
  const last = await spaces.voice(member, id, ctx);
  resume.resolve();
  await assert.rejects(renewal, { code: 'VOICE_REPLACED' });
  assert.deepEqual(removed, [first.participantId]);
  assert.equal(rooms.spaceVoices(id).get(member.id)?.participantId, last.participantId);
  assert.equal(rooms.getRoomState(last.sessionToken, last.roomId).members.length, 1);
});

test('device hints follow one current call, including re-entry without leave and replacement by older clients', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces, rooms } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '语音重进');
  spaces.join(member, inviteCode);
  const host = await spaces.voice(owner, id, voiceContext(ctx, 'desktop'));
  const phones = () => rooms.getRoomState(host.sessionToken, host.roomId).members.map(m => m.deviceKind);
  for (const kind of ['mobile', 'desktop', undefined, 'unknown', 'mobile']) {
    const call = await spaces.voice(member, id, voiceContext(ctx, kind));
    const expected = kind === 'mobile' || kind === 'desktop' ? kind : undefined;
    const person = spaces.details(owner, id).members.find(m => m.id === member.id)!;
    assert.equal(person.participantId, call.participantId);
    assert.equal(person.deviceKind, expected);
    assert.deepEqual(phones(), ['desktop', expected]);
  }
  const last = await spaces.voice(member, id, voiceContext(ctx, 'mobile'));
  await rooms.leaveRoom(last.sessionToken, last.roomId);
  assert.deepEqual(phones(), ['desktop']);
  assert.equal(spaces.details(owner, id).members.find(m => m.id === member.id)?.deviceKind, undefined);
});

test('legacy migration preserves a voice channel named 闲聊, old history and proven former members only', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '旧资料');
  const oldTextId = spaces.details(owner, id).channels.find(c => c.kind === 'text')!.id;
  await assert.rejects(spaces.changeChannel(owner,id,{action:'delete',channelId:oldTextId}),/保留/);
  db.prepare('DELETE FROM space_channels WHERE id=?').run(oldTextId); // fixture predates the last-channel rule
  await spaces.changeChannel(owner, id, { action: 'rename', channelId: 'default', name: '闲聊' });
  spaces.join(member, inviteCode);
  spaces.join(guest, inviteCode);
  db.prepare("INSERT INTO space_messages(space_id,channel_id,user_id,nickname,text,created_at) VALUES (?,'default',?,?,?,?)")
    .run(id, member.id, member.nickname, '不能丢', new Date().toISOString());
  spaces.leave(member, id);
  spaces.leave(guest, id);
  // Strip only the new metadata from this synthetic in-memory fixture.
  db.exec('DROP TRIGGER remember_space_visitor; DROP TABLE space_visitors; DROP TABLE space_settings; DROP TABLE channel_settings;');
  const restored = setup(db).spaces;
  const detail = restored.details(owner, id);
  assert.equal(detail.joinId, inviteCode);
  assert.equal(detail.inviteRole, 'owner');
  assert.deepEqual(detail.formerMembers, [member]);
  assert.equal(detail.totalMembers, 2);
  assert.deepEqual(detail.channels.map(c => [c.name, c.kind]), [['闲聊', 'voice'], ['闲聊 2', 'text']]);
  assert.throws(() => restored.chat.history(owner, id, 'default', new URLSearchParams()), { code: 'INVALID_INPUT' });
  assert.equal(db.prepare("SELECT text FROM space_messages WHERE space_id=? AND channel_id='default'").get(id)?.text, '不能丢');
  assert.deepEqual(restored.chat.history(owner, id, detail.channels[1]!.id, new URLSearchParams()).messages, []);
  await assert.rejects(restored.changeChannel(owner, id, { action: 'delete', channelId: detail.channels[1]!.id }),/保留/);
  assert.equal(setup(db).spaces.details(owner, id).channels.length, 2);
});

test('password rotation is atomic with invite settings and preserves existing members', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '仅邀请');
  spaces.join(member, inviteCode);
  await assert.rejects(spaces.settings(member, id, { roles: ['随意'] }), { code: 'FORBIDDEN_HOST_ONLY' });
  await assert.rejects(spaces.settings(owner, id, { roles: ['房主'] }), { code: 'INVALID_INPUT' });
  await assert.rejects(spaces.settings(owner, id, { roles: ['普通'], inviteRole: 'fake' }), { code: 'INVALID_INPUT' });
  assert.deepEqual(spaces.details(owner, id).roles, []);
  const password = randomUUID();
  const restricted = await spaces.settings(owner, id, { password, inviteRole: 'owner' });
  assert.equal(restricted.locked, true);
  assert.notEqual(restricted.joinId, inviteCode);
  assert.equal(spaces.details(member, id).joinId, undefined);
  assert.throws(() => spaces.join(guest, inviteCode), { code: 'INVITE_INVALID_OR_REVOKED' });
  assert.throws(() => spaces.join(guest, restricted.joinId), { code: 'ROOM_LOCKED' });
  assert.equal(spaces.join(member, restricted.joinId).memberCount, 2);
  await spaces.settings(owner, id, { password: randomUUID() });
  await assert.rejects(spaces.joinWithPassword(guest, restricted.joinId, password), { code: 'ROOM_LOCKED' });
  const open = await spaces.settings(owner, id, { password: '' });
  assert.equal(open.locked, false);
  assert.equal(spaces.join(guest, open.joinId).memberCount, 3);
});

test('a delayed leave during admission cannot cancel a new device in a one-person or shared channel', async t => {
  for (const shared of [false, true]) {
    const db = new DatabaseSync(':memory:');
    t.after(() => db.close());
    let next: (() => Promise<void>) | undefined;
    const { spaces, rooms } = setup(db, {
      async ensureRoom() {
        const pending = next;
        next = undefined;
        if (pending) await pending();
      },
    });
    const { id, inviteCode } = spaces.create(owner, '换设备');
    spaces.join(member, inviteCode);
    if (shared) await spaces.voice(owner, id, ctx);
    const first = await spaces.voice(member, id, ctx);
    next = async () => { await rooms.leaveRoom(first.sessionToken, first.roomId); };
    const last = await spaces.voice(member, id, ctx);
    assert.notEqual(first.participantId, last.participantId);
    assert.equal(rooms.spaceVoices(id).get(member.id)?.participantId, last.participantId);
    assert.equal(rooms.getRoomState(last.sessionToken, last.roomId).members.length, shared ? 2 : 1);
    await assert.rejects(rooms.leaveRoom(first.sessionToken, first.roomId));
    assert.equal((await rooms.renewSession(last.sessionToken, ctx)).participantId, last.participantId);
  }
});

test('a late voice probe cannot tell an old device to reclaim a call during or after a transfer', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const probe = deferred(), removing = deferred(), finish = deferred();
  let calls = 0;
  const { spaces, rooms } = setup(db, {
    async participantConnected() {
      calls++;
      await probe.promise;
      return false;
    },
    async removeParticipant() {
      removing.resolve();
      await finish.promise;
    },
  });
  const { id } = spaces.create(owner, '切换设备');
  const first = await spaces.voice(owner, id, ctx);
  const check = () => rooms.getRoomStateWithVoice(first.sessionToken, first.roomId);
  const pending = check();
  const second = spaces.voice(owner, id, ctx);
  await removing.promise;
  probe.resolve();
  assert.equal('voiceConnected' in await pending, false);
  assert.equal('voiceConnected' in await check(), false);
  finish.resolve();
  await second;
  await assert.rejects(check(), { code: 'VOICE_REPLACED' });
  assert.equal(calls, 1);
});

test('a pending transfer waits for real media removal, never hands off a renewal, and rolls back a failure', async t => {
  for (const result of ['success', 'failure', 'failure-after-leave']) {
    const db = new DatabaseSync(':memory:');
    t.after(() => db.close());
    const entered = deferred(), resume = deferred();
    let issued = 0;
    const { spaces, rooms } = setup(db, {
      async issueParticipantToken() { issued++; return 'mock'; },
      async removeParticipant() {
        entered.resolve();
        await resume.promise;
        if (result !== 'success') throw new Error('timed out');
      },
    });
    const { id, inviteCode } = spaces.create(owner, '等待切换');
    spaces.join(member, inviteCode);
    const first = await spaces.voice(member, id, ctx);
    const second = spaces.voice(member, id, ctx);
    await entered.promise;
    // Polling sees the old occupant until removal is confirmed, even if the
    // API call is slow. Renewal waits before asking for a new media ticket.
    assert.equal(rooms.getRoomState(first.sessionToken, first.roomId).members[0]?.participantId, first.participantId);
    const renewal = rooms.renewSession(first.sessionToken, ctx);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(issued, 2);
    if (result !== 'failure') {
      await assert.rejects(rooms.leaveRoom(first.sessionToken, first.roomId), { code: 'VOICE_REPLACED' });
    }
    if (result === 'success') {
      const stale = assert.rejects(renewal, { code: 'VOICE_REPLACED' });
      resume.resolve();
      const latest = await second;
      await stale;
      assert.equal(issued, 2);
      assert.equal(rooms.spaceVoices(id).get(member.id)?.participantId, latest.participantId);
    } else {
      const failed = assert.rejects(second, { code: 'LIVEKIT_UNAVAILABLE' });
      if (result === 'failure-after-leave') {
        const stale = assert.rejects(renewal, { code: 'ROOM_NOT_FOUND' });
        resume.resolve();
        await Promise.all([failed, stale]);
        assert.equal(rooms.spaceVoices(id).size, 0);
      } else {
        resume.resolve();
        await failed;
        assert.equal((await renewal).participantId, first.participantId);
        assert.equal(rooms.spaceVoices(id).get(member.id)?.participantId, first.participantId);
      }
    }
  }
});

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
    assert.deepEqual(joined, { id: original.id, name: '晚间小队', role: 'member', memberCount: 2,
      totalMembers: 2, inviteRole: 'member', locked: false, joinId: original.inviteCode });
    assert.deepEqual(spaces.join(member, original.inviteCode), joined);
    assert.throws(() => spaces.rotate(member, original.id), { code: 'FORBIDDEN_HOST_ONLY' });
    assert.throws(() => spaces.leave(owner, original.id), { code: 'INVALID_INPUT' });
    const rotated = spaces.rotate(owner, original.id);
    assert.notEqual(rotated.inviteCode, original.inviteCode);
    db.close();
    db = new DatabaseSync(file);
    const restarted = setup(db).spaces;
    assert.deepEqual(restarted.list(owner), [rotated]);
    assert.deepEqual(restarted.list(member), [{ ...joined, joinId: rotated.inviteCode }]);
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
  assert.notEqual(first.participantId, reconnect.participantId);
  assert.equal(first.role, 'member');
  assert.equal(second.role, 'host');
  assert.equal(spaces.list(owner)[0]?.role, 'owner');
  for (const call of [first, second, reconnect]) {
    assert.equal('inviteCode' in call, false);
    assert.equal('inviteLink' in call, false);
  }
  assert.throws(() => rooms.getRoomState(first.sessionToken, first.roomId), { code: 'VOICE_REPLACED' });
  const state = rooms.getRoomState(reconnect.sessionToken, reconnect.roomId);
  assert.equal(state.members.length, 2);
  assert.equal(state.inviteActive, false);
  assert.equal(state.inviteCode, null);
  assert.throws(() => rooms.rotateInvite(reconnect.sessionToken, reconnect.roomId, ctx), { code: 'FORBIDDEN_HOST_ONLY' });
  assert.throws(() => rooms.revokeInvite(second.sessionToken, second.roomId), { code: 'INVALID_INPUT' });
  for (const inviteCode of [space.inviteCode, space.id, first.roomId]) {
    await assert.rejects(rooms.joinRoom({ inviteCode, nickname: guest.nickname, clientId: guest.id }, ctx),
      { code: 'INVITE_INVALID_OR_REVOKED' });
  }
  assert.equal((await rooms.renewSession(second.sessionToken, ctx)).role, 'host');
  await rooms.leaveRoom(second.sessionToken, second.roomId);
  await assert.rejects(rooms.renewSession(first.sessionToken, ctx), { code: 'VOICE_REPLACED' });
  await assert.rejects(rooms.leaveRoom(first.sessionToken, first.roomId), { code: 'VOICE_REPLACED' });
  assert.equal((await rooms.renewSession(reconnect.sessionToken, ctx)).role, 'member');
  await rooms.leaveRoom(reconnect.sessionToken, reconnect.roomId);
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
  assert.throws(() => rooms.setRoomLock(host.sessionToken, host.roomId, true), {code:'INVALID_INPUT'});
  await spaces.changeChannel(owner, space.id, {action:'settings',channelId:'default',password:'test1234'});
  await assert.rejects(spaces.voice(member, space.id, ctx), { code: 'ROOM_LOCKED' });
  await spaces.changeChannel(owner, space.id, {action:'settings',channelId:'default',password:''});
  const call = await spaces.voice(member, space.id, ctx);
  await rooms.setParticipantHostMute(host.sessionToken, host.roomId, call.participantId, true);
  const next = await spaces.voice(member, space.id, ctx);
  assert.equal(next.isHostMuted, true);
  spaces.leave(member, space.id);
  assert.deepEqual(removed, [call.participantId, next.participantId]);
  assert.deepEqual(spaces.list(member), []);
  assert.equal(rooms.getRoomState(host.sessionToken, host.roomId).members.length, 1);
  await assert.rejects(rooms.renewSession(call.sessionToken, ctx), { code: 'VOICE_REPLACED' });
  await assert.rejects(rooms.renewSession(next.sessionToken, ctx), { code: 'UNAUTHORIZED' });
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
  assert.deepEqual(restarted.details(member, 'a1').channels.map(c => c.name), ['休息区', '闲聊']);
  assert.deepEqual(restarted.list(member), [{ id: 'a1', name: '老小队', role: 'admin', memberCount: 2,
    totalMembers: 3, inviteRole: 'owner', locked: false }]);
  assert.throws(() => restarted.join(guest, 'TS-AAAA-BBBB'), { code: 'PARTICIPANT_KICKED' });
  await restarted.changeMember(member, 'a1', { action: 'block', userId: guest.id, enabled: false });
  assert.throws(() => restarted.details(guest,'a1'), {code:'ROOM_NOT_FOUND'});
  restarted.join(guest, 'TS-AAAA-BBBB');
  const text = restarted.details(member, 'a1').channels.find(c => c.kind === 'text')!.id;
  assert.throws(() => restarted.chat.post(guest, 'a1', text, '测试'), { code: 'FORBIDDEN_HOST_ONLY' });
  const poll = () => restarted.chat.history(guest, 'a1', text, new URLSearchParams('after=1'));
  assert.equal(poll().textMuted, true);
  assert.equal(restarted.chat.history(member, 'a1', text, new URLSearchParams()).textMuted, false);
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
  assert.throws(() => rooms.setRoomLock(other.sessionToken, other.roomId, true), {code:'INVALID_INPUT'});
  await spaces.changeChannel(owner,id,{action:'settings',channelId,password:'test1234'});
  await assert.rejects(spaces.voice(guest, id, ctx, channelId), { code: 'ROOM_LOCKED' });
  assert.equal(rooms.getRoomState(before.sessionToken, before.roomId).members.length, 1);
  await spaces.changeChannel(owner,id,{action:'settings',channelId,password:''});
  const switched = await spaces.voice(guest, id, ctx, channelId);
  assert.equal(switched.roomId, other.roomId);
  assert.throws(() => rooms.getRoomState(before.sessionToken, before.roomId), { code: 'VOICE_REPLACED' });
  assert.equal(spaces.details(guest, id).members.find(m => m.id === guest.id)?.pendingChannelId, undefined);
  const renamed = await spaces.changeChannel(member, id, { action: 'rename', channelId, name: '改名' });
  assert.deepEqual(renamed.channels.map(c => c.voiceCount), [0, 2, 0]);
  assert.equal(rooms.getRoomState(other.sessionToken, other.roomId).roomName, '改名');
  await assert.rejects(spaces.changeChannel(member, id, remove), invalid);
  await rooms.leaveRoom(other.sessionToken, other.roomId);
  await rooms.leaveRoom(switched.sessionToken, switched.roomId);
  assert.equal((await spaces.changeChannel(member, id, remove)).channels.length, 2);
  await spaces.changeMember(owner, id, { ...promote, enabled: false });
  await assert.rejects(spaces.changeChannel(member, id, create), forbidden);
});

test('screen sharing is negotiated per device and renewal cannot upgrade a voice-only call', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const signer = new LiveKitServiceGateway(ctx.baseUrl, config.livekitApiKey, config.livekitApiSecret);
  const verifier = new TokenVerifier(config.livekitApiKey, config.livekitApiSecret);
  const { rooms, spaces } = setup(db, {
    async issueParticipantToken(params) { return signer.issueParticipantToken(params); },
  });
  const { id, inviteCode } = spaces.create(owner, '一起看');
  spaces.join(member, inviteCode);
  const modern = { ...ctx, screenShare: true };
  const legacy = await spaces.voice(owner, id, ctx);
  const call = await spaces.voice(member, id, modern);
  for (const ticket of [legacy, await rooms.renewSession(legacy.sessionToken, modern)]) {
    const claims = await verifier.verify(ticket.livekitToken);
    assert.equal(JSON.parse(claims.metadata!).screenShare, false);
    assert.deepEqual(claims.video?.canPublishSources, ['microphone']);
  }
  for (const ticket of [call, await rooms.renewSession(call.sessionToken, ctx)]) {
    const claims = await verifier.verify(ticket.livekitToken);
    assert.equal(JSON.parse(claims.metadata!).screenShare, true);
    assert.deepEqual(claims.video?.canPublishSources, ['microphone','screen_share','screen_share_audio']);
  }
  await spaces.changeMember(owner, id, {action:'voiceMute',userId:member.id,enabled:true});
  const muted = await rooms.renewSession(call.sessionToken, modern);
  assert.equal((await verifier.verify(muted.livekitToken)).video?.canPublish, false);
});

test('display playback follows its mobile seat, signed source, mute and leave', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const signer = new LiveKitServiceGateway(ctx.baseUrl, config.livekitApiKey, config.livekitApiSecret);
  const verifier = new TokenVerifier(config.livekitApiKey, config.livekitApiSecret);
  const removed: string[] = [];
  const { rooms, spaces } = setup(db, {
    async issueParticipantToken(params) { return signer.issueParticipantToken(params); },
    async sharingScreen() { return true; },
    async removeParticipant(_, id) { removed.push(id); },
  });
  const { id, inviteCode } = spaces.create(owner, '设备声音');
  spaces.join(member, inviteCode);
  const mobile = { ...ctx, screenShare: true, deviceKind:'mobile', shareVersion:2 } as const;
  const desktop = await spaces.voice(owner, id, {...mobile, deviceKind:'desktop'});
  await assert.rejects(rooms.issueDisplayAudio(desktop.sessionToken));
  const old = await spaces.voice(member, id, {...mobile, shareVersion: undefined});
  await assert.rejects(rooms.issueDisplayAudio(old.sessionToken));
  const call = await spaces.voice(member, id, mobile);
  const signed = await rooms.issueDisplayAudio(call.sessionToken);
  const claims = await verifier.verify(signed.livekitToken);
  assert.equal(claims.sub, call.participantId + '.display-audio');
  assert.equal(JSON.parse(claims.metadata!).displayAudioOf,call.participantId);
  assert.equal(JSON.parse((await verifier.verify(call.livekitToken)).metadata!).shareVersion,2);
  assert.deepEqual(claims.video?.canPublishSources,['screen_share_audio']);
  assert.equal(claims.video?.canSubscribe,false);
  assert.equal(claims.video?.canPublishData,false);
  assert.equal(claims.video?.room,call.roomId);
  await spaces.changeMember(owner,id,{action:'voiceMute',userId:member.id,enabled:true});
  await assert.rejects(rooms.issueDisplayAudio(call.sessionToken));
  assert.ok(removed.includes(call.participantId + '.display-audio'));
  removed.length=0;
  await rooms.leaveRoom(call.sessionToken,call.roomId);
  assert.deepEqual(removed.sort(),[call.participantId, call.participantId + '.display-audio']);
  await assert.rejects(rooms.issueDisplayAudio(call.sessionToken));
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

test('uploads stream beyond former limits, re-check membership, and cascade file removal with history', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const { id, inviteCode } = spaces.create(owner, '文件');
  const channelId = (await spaces.changeChannel(owner, id, { action: 'create', name: '共享', kind: 'text' }))
    .channels.find(c => c.name === '共享')!.id;
  const { chat } = spaces;
  spaces.join(member, inviteCode);
  const upload = (chunks: Iterable<Buffer> | AsyncIterable<Buffer>) => {
    const req = Readable.from(chunks) as IncomingMessage;
    req.headers = { 'x-file-name': 'photo.bin' };
    return chat.upload(() => member, id, channelId, req);
  };
  const max = Buffer.alloc(10 * 1024 * 1024);
  await assert.rejects(upload([]), { code: 'INVALID_INPUT' });
  await assert.rejects(upload((async function* () {
    yield Buffer.from('a');
    await spaces.changeMember(owner, id, { action: 'block', userId: member.id, enabled: true });
    yield Buffer.from('b');
  })()), { code: 'PARTICIPANT_KICKED' });
  assert.equal(chat.history(owner, id, channelId, new URLSearchParams()).messages.length, 0);
  await spaces.changeMember(owner, id, { action: 'block', userId: member.id, enabled: false });
  spaces.join(member,inviteCode);
  assert.equal((await upload([max, max, Buffer.alloc(1)])).attachment?.sizeBytes, max.length * 2 + 1);
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_file_parts').get()?.n, 41);
  await spaces.changeChannel(owner, id, { action: 'delete', channelId, confirmHistory: true });
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_files').get()?.n, 0);
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_file_parts').get()?.n, 0);
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_messages').get()?.n, 0);
});

test('abandoned parts expire without removing saved files or text', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const { id } = spaces.create(owner, '清理');
  const channel = spaces.details(owner, id).channels.find(c => c.kind === 'text')!.id;
  const send = (total: number) => {
    const req = Readable.from([Buffer.alloc(512 * 1024)]) as IncomingMessage;
    req.headers = { 'x-file-name': 'a.bin', 'x-upload-size': String(total), 'x-upload-offset': '0' };
    return spaces.chat.receive(() => owner, id, channel, req);
  };
  await send(512 * 1024);
  await send(512 * 1024 + 1);
  spaces.chat.post(owner, id, channel, '留存');
  db.exec('UPDATE space_transfers SET touched=1 WHERE touched IS NOT NULL');
  const restarted = setup(db).spaces;
  assert.equal(db.prepare('SELECT count(*) AS n FROM space_file_parts').get()?.n, 1);
  assert.equal(restarted.chat.history(owner, id, channel, new URLSearchParams()).messages.length, 2);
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

test('display sound capability is kept across restarts but cannot be added by renewal',async t=>{
  const db=new DatabaseSync(':memory:');
  t.after(()=>db.close());
  const boot=()=>{
    const instance=setup(db,{async sharingScreen(){return true}});
    bindVoicePersistence(db,instance.rooms,instance.spaces);
    return instance;
  };
  const first=boot();
  const {id,inviteCode}=first.spaces.create(owner,'分享');
  first.spaces.join(member,inviteCode);
  const mobile={...ctx,deviceKind:'mobile',screenShare:true,shareVersion:2} as const;
  const original=await first.spaces.voice(owner,id,mobile);
  const legacy=await first.spaces.voice(member,id,ctx);
  const {rooms}=boot();
  await rooms.renewSession(legacy.sessionToken,mobile);
  await assert.rejects(rooms.issueDisplayAudio(legacy.sessionToken));
  assert.equal((await rooms.issueDisplayAudio(original.sessionToken)).livekitToken,'mock-media');
  assert.equal(rooms.getMetricsSnapshot().concurrentOnlineMembers,2);
});

test('restored voice keeps moderation, discards replaced devices, explicit leaves and expired seats',async t=>{
  const db=new DatabaseSync(':memory:');
  t.after(()=>db.close());
  let clock=Date.now();
  function restart(){
    const result=setup(db,{},()=>clock);
    bindVoicePersistence(db,result.rooms,result.spaces);
    return result;
  }
  const {spaces}=restart();
  const {id,inviteCode}=spaces.create(owner,'保留语音');
  spaces.join(member,inviteCode);
  const host=await spaces.voice(owner,id,ctx);
  const first=await spaces.voice(member,id,ctx);
  const next=await spaces.voice(member,id,ctx);
  await spaces.changeMember(owner,id,{action:'voiceMute',userId:member.id,enabled:true});
  assert.ok(!String(db.prepare('SELECT entries FROM current_voice').get()?.entries).includes(next.sessionToken));
  const {rooms}=restart();
  assert.equal(rooms.getMetricsSnapshot().concurrentOnlineMembers,2);
  assert.throws(()=>rooms.getRoomState(first.sessionToken,first.roomId));
  assert.equal((await rooms.renewSession(next.sessionToken,ctx)).isHostMuted,true);
  await rooms.leaveRoom(host.sessionToken,host.roomId);
  assert.equal(restart().rooms.getMetricsSnapshot().concurrentOnlineMembers,1);
  clock+=86400000*30;
  assert.equal(restart().rooms.getMetricsSnapshot().concurrentOnlineMembers,0);
});
test('disk uploads survive bad chunks, lost responses, rollback, and checksum failure',async t=>{
  const dir=mkdtempSync(join(tmpdir(),'tuomeng-blocks-'));
  const db=new DatabaseSync(join(dir,'test.sqlite'));
  t.after(()=>{db.close(); rmSync(dir,{recursive:true,force:true});});
  const {spaces}=setup(db);
  const {id}=spaces.create(owner,'存储');
  const channel=spaces.details(owner,id).channels.find(c=>c.kind==='text')!.id;
  const {chat}=spaces;
  const bytes=Buffer.alloc(512*1024,3);
  const send=(data:Buffer,tid?:string,key='1'.repeat(32))=>{
    const req=Readable.from([data]) as IncomingMessage;
    req.headers={'x-upload-size':String(bytes.length+2),'x-upload-offset':String(tid?bytes.length:0),
      'x-file-name':'test.bin','x-transfer-key':key,...(tid?{'x-upload-id':tid}:{})};
    return chat.receive(()=>owner,id,channel,req);
  };
  const first=await send(bytes);
  assert.ok('uploadId' in first);
  assert.deepEqual(await send(bytes),first);
  await assert.rejects(send(Buffer.from('bad'),first.uploadId));
  const last=await send(Buffer.from('ok'),first.uploadId);
  assert.deepEqual(await send(Buffer.from('ok'),first.uploadId),last);
  assert.equal(chat.history(owner,id,channel,new URLSearchParams()).messages.length,1);
  const aborted=await send(bytes,undefined,'2'.repeat(32));
  assert.ok('uploadId' in aborted);
  chat.cancel(owner,id,channel,aborted.uploadId);
  assert.equal(db.prepare('SELECT count(*) n FROM space_file_parts').get()?.n,0);
  const store=new AttachmentStorage(db);
  const unused = Buffer.from('unreferenced test block');
  const digest = (await store.stage(unused))!;
  const unusedPath = join(store.root!, digest.slice(0, 2), digest);
  const { utimesSync, existsSync } = await import('node:fs');
  utimesSync(unusedPath, 1, 1);
  assert.equal(await store.whileWriting(() => store.collect()), 0);
  assert.equal(existsSync(unusedPath), true);
  await chat.expireUploads();
  assert.equal(existsSync(unusedPath), false);
  assert.equal(await store.convert('verify'),2);
  assert.equal(await store.convert('inline'),2);
  assert.ok(bytes.equals(db.prepare('SELECT content FROM space_file_parts WHERE pos=0').get()?.content as Uint8Array));
  assert.equal(await store.convert('external'),2);
  const hash=checksum(bytes);
  const path=join(store.root!,hash.slice(0,2),hash);
  writeFileSync(path,Buffer.alloc(bytes.length,4));
  await assert.rejects(store.convert('verify'),/校验/);
});
test('cross-space takeover waits for old media and a failed media probe cannot vacate a seat',async t=>{
  const db=new DatabaseSync(':memory:'); t.after(()=>db.close());
  let now=Date.now(),status:boolean|undefined=false;
  const gate=deferred(), started=deferred();
  const {rooms,spaces}=setup(db,{async participantConnected(){return status;},
    async removeParticipant(){started.resolve();await gate.promise;}},()=>now);
  t.after(()=>rooms.close());
  const a=spaces.create(owner,'一队'), b=spaces.create(owner,'二队');
  const first=await spaces.voice(owner,a.id,ctx);
  now+=30000;
  await rooms.checkPresence();
  assert.equal(rooms.spaceVoices(a.id).size,1);
  status=undefined;
  await rooms.checkPresence();
  assert.equal(rooms.spaceVoices(a.id).size,1);
  status=false;
  await rooms.checkPresence();
  assert.equal(rooms.spaceVoices(a.id).size,0);
  assert.ok((await rooms.renewSession(first.sessionToken,ctx)).livekitToken);
  let settled=false;
  const next=spaces.voice(owner,b.id,ctx).then(value=>{settled=true;return value;});
  await started.promise;
  assert.equal(settled,false);
  gate.resolve();
  await next;
  assert.equal(rooms.spaceVoices(a.id).size,0);
  assert.equal(rooms.spaceVoices(b.id).size,1);
  await assert.rejects(rooms.renewSession(first.sessionToken,ctx),{code:'VOICE_REPLACED'});
});
test('moderator actions follow media grants, expiry, kick/rejoin and ownership',async t=>{
  const db=new DatabaseSync(':memory:');t.after(()=>db.close());
  let deaf=false;
  const {spaces,rooms}=setup(db,{async setParticipantHostMuted(_r,_p,_v,_t,d){deaf=!!d;}});
  const {id,inviteCode}=spaces.create(owner,'管理测试');
  spaces.join(member,inviteCode);
  const act=(action:string,extra:Record<string,unknown>={})=>spaces.changeMember(owner,id,{userId:member.id,action,...extra});
  await spaces.voice(member,id,ctx);
  await act('deafen',{enabled:true});
  assert.equal(deaf,true);
  await act('voiceMute',{enabled:true,minutes:10});
  db.exec('UPDATE moderation_limits SET until_ms=1');
  await spaces.expireLimits();
  assert.equal(spaces.details(owner,id).members.find(m=>m.id===member.id)?.voiceMuted,false);
  assert.throws(()=>spaces.audit(member,id));
  assert.ok(spaces.audit(owner,id).events.length>=2);
  await act('disconnect');assert.equal(rooms.spaceVoices(id).size,0);
  await act('kick');assert.throws(()=>spaces.details(member,id));
  spaces.join(member,inviteCode);
  await assert.rejects(act('transferOwner',{confirmName:'x'}));
  await act('transferOwner',{confirmName:'管理测试'});
  assert.equal(spaces.details(member,id).role,'owner');
});
test('mentions target current authorized accounts, disambiguate names and never replay edits', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const { spaces } = setup(db);
  const space = spaces.create(owner, '提及');
  spaces.join(member, space.inviteCode);
  spaces.join(guest, space.inviteCode);
  const ch = spaces.details(owner, space.id).channels.find(c => c.kind === 'text')!.id;
  const state = (who: typeof member) => spaces.details(who, space.id).channels.find(c => c.id === ch)!;
  const post = (text:string) => spaces.chat.post(owner, space.id, ch, text);
  assert.equal(state(member).latestMessageId, 0);
  post('foo@队员 @队员甲 @队长');
  assert.equal(state(member).latestMentionId, 0);
  assert.equal(state(owner).latestMentionId, 0);
  const id = post('请 @队员，过来一下。').id;
  assert.equal(state(member).latestMentionId, id);
  assert.equal(state(member).latestMessageId, id);
  assert.equal(state(guest).latestMentionId, 0);
  spaces.chat.change(owner, space.id, ch, id, {action:'edit',text:'改为 @新朋友'});
  assert.equal(state(member).latestMentionId, 0);
  assert.equal(state(guest).latestMentionId, 0);
  db.prepare('UPDATE identity_users SET nickname=? WHERE id=?').run(member.nickname, guest.id);
  post('@队员');
  assert.equal(state(member).latestMentionId, 0);
  assert.equal(state(guest).latestMentionId, 0);
  const direct=post('@队员#u_member').id;
  assert.equal(state(member).latestMentionId, direct);
  assert.equal(state(guest).latestMentionId, 0);
  spaces.chat.change(owner, space.id, ch, direct, {action:'delete'});
  assert.equal(state(member).latestMentionId, 0);
  await spaces.changeChannel(owner, space.id, {action:'settings',channelId:ch,access:'admin'});
  post('@队员#u_member');
  assert.equal(state(member).latestMentionId, undefined);
  assert.equal(state(member).latestMessageId, undefined);
  await spaces.changeChannel(owner, space.id, {action:'settings',channelId:ch,access:'member'});
  assert.equal(state(member).latestMentionId, 0);
  post('@队员#u_member');
  await spaces.changeMember(owner, space.id, {action:'kick',userId:member.id});
  spaces.join(member, space.inviteCode);
  assert.equal(state(member).latestMentionId, 0);
});
test('chat edits, search, replies and moderator deletion remain channel-scoped',async t=>{
  const db=new DatabaseSync(':memory:'); t.after(()=>db.close());
  const {spaces}=setup(db);
  const space=spaces.create(owner,'消息'); spaces.join(member,space.inviteCode);
  const ch=spaces.details(owner,space.id).channels.find(c=>c.kind==='text')!.id;
  const chat=spaces.chat;
  const first=chat.post(member,space.id,ch,'初始原话');
  const next=chat.post(owner,space.id,ch,'引用',first.id);
  assert.throws(()=>chat.change(member,space.id,ch,next.id,{action:'delete'}));
  chat.change(member,space.id,ch,first.id,{action:'edit',text:'新的原话'});
  assert.equal((await chat.search(()=>member,space.id,ch,'新的')).messages[0]?.id,first.id);
  const delta=chat.history(member,space.id,ch,new URLSearchParams('after='+next.id+'&since=0'));
  assert.equal(delta.changes?.length,2);
  assert.equal(delta.changes?.find(m=>m.id===next.id)?.quote,'新的原话');
  assert.equal(delta.changes?.find(m=>m.id===next.id)?.edited,false);
  const unread=(actor: typeof owner)=>spaces.details(actor,space.id).channels.find(c=>c.id===ch)?.unread;
  assert.equal(unread(owner),1);
  assert.equal(unread(member),1);
  assert.throws(()=>chat.seen(member,space.id,ch,next.id+1));
  chat.seen(member,space.id,ch,next.id);
  chat.seen(member,space.id,ch,first.id);
  assert.equal(unread(member),0);
  assert.equal(unread(owner),1);
  chat.change(owner,space.id,ch,first.id,{action:'delete'});
  assert.equal((await chat.search(()=>owner,space.id,ch,'原话')).messages.length,0);
  assert.equal(unread(owner),0);
  assert.throws(()=>chat.post(member,space.id,ch,'引用撤回的消息',first.id));
});
