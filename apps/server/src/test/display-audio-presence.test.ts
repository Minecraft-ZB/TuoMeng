import assert from 'node:assert/strict';
import test from 'node:test';
import { setImmediate as turn } from 'node:timers/promises';
import { loadConfig } from '../config.js';
import { displayId, type LiveKitGateway } from '../livekit.js';
import { RoomService, type RoomRecord } from '../room-service.js';

const phone = {
  baseUrl: 'https://voice.example.com', livekitUrl: 'wss://voice.example.com', clientIp: '127.0.0.1',
  screenShare: true, shareVersion: 2, deviceKind: 'mobile',
} as const;
const space = { spaceId: 'group', channelId: 'hall', owner: false, voiceMuted: false, textMuted: false };
const actor = { id: 'u_player', nickname: '小梦' };

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(done => { resolve = done; });
  return { resolve, promise };
}

function fixture(callbacks: Partial<LiveKitGateway> = {}) {
  let now = Date.now();
  const removed: string[] = [];
  const rooms = new RoomService(loadConfig({ TUOMENG_ALLOW_DEV_DEFAULTS: 'true' }), {
    async isReady() { return true; },
    async ensureRoom() {},
    async deleteRoom() {},
    async setParticipantHostMuted() {},
    async issueParticipantToken() { return 'media'; },
    async removeParticipant(_, id) { removed.push(id); },
    async sharingScreen() { return true; },
    ...callbacks,
  }, { nowProvider: () => now });
  return {
    rooms, removed,
    join: (id = actor.id) => rooms.enterSpaceVoice(space, '大厅', { ...actor, id }, phone),
    tick: async (ms = 10_000) => { now += ms; await rooms.checkPresence(); },
  };
}

test('only issued playback is checked, unknown or one negative never ends audio', async t => {
  const probes: string[] = [];
  let picture: boolean | undefined = true;
  const { rooms, removed, join, tick } = fixture({
    async sharingScreen(_, id) {
      probes.push(id);
      if (picture === undefined) throw new Error('temporary media timeout');
      return picture;
    },
  });
  t.after(() => rooms.close());
  const seat = await join();
  await join('u_other');
  await tick();
  assert.deepEqual(probes, []);
  await rooms.issueDisplayAudio(seat.sessionToken);
  assert.equal(rooms.getMetricsSnapshot().concurrentOnlineMembers, 2);
  for (picture of [false, undefined, false, true, false]) await tick();
  await tick(0);
  assert.deepEqual(removed, []);
  assert.equal(probes.length, 6);
  await tick();
  assert.deepEqual(removed, [displayId(seat.participantId)]);
  assert.ok(probes.every(id => id === seat.participantId));
  assert.equal(rooms.getMetricsSnapshot().concurrentOnlineMembers, 2);
  assert.equal(rooms.spaceVoices(space.spaceId).get(actor.id)?.participantId, seat.participantId);
});

test('leave retires a late audio handshake after the main room has gone and stops polling', async t => {
  const { rooms, removed, join, tick } = fixture();
  t.after(() => rooms.close());
  const seat = await join();
  const audio = displayId(seat.participantId);
  await rooms.issueDisplayAudio(seat.sessionToken);
  await rooms.leaveRoom(seat.sessionToken, seat.roomId);
  assert.deepEqual(removed.sort(), [seat.participantId, audio]);
  assert.equal(rooms.getMetricsSnapshot().concurrentOnlineMembers, 0);
  removed.length = 0;
  await tick();
  assert.deepEqual(removed, [audio]);
  await tick(40_000);
  assert.deepEqual(removed, [audio, audio]);
  await tick(80_000);
  assert.deepEqual(removed, [audio, audio]);
});

test('an old missing-screen reply cannot stop a newer display on the same seat', async t => {
  const gate = deferred<boolean>();
  let check = 0;
  const { rooms, removed, join, tick } = fixture({
    async sharingScreen() {
      check++;
      if (check === 2) return false;
      if (check === 3) return gate.promise;
      return true;
    },
  });
  t.after(() => rooms.close());
  const seat = await join();
  await rooms.issueDisplayAudio(seat.sessionToken);
  await tick();
  const stale = tick();
  await turn();
  assert.equal(check, 3);
  await rooms.issueDisplayAudio(seat.sessionToken);
  gate.resolve(false);
  await stale;
  await tick();
  assert.deepEqual(removed, []);
});

test('host mute stops playback immediately and new grants wait for in-flight cleanup', async t => {
  const removal = deferred<void>();
  const started = deferred<void>();
  const policy = deferred<void>();
  const calls: string[] = [];
  const { rooms, join, tick } = fixture({
    async setParticipantHostMuted(_, __, muted) { if (muted) await policy.promise; },
    async removeParticipant(_, id) {
      calls.push(id);
      if (calls.length === 2) { started.resolve(); await removal.promise; }
    },
  });
  t.after(() => rooms.close());
  const seat = await join();
  const audio = displayId(seat.participantId);
  await rooms.issueDisplayAudio(seat.sessionToken);
  const mute = rooms.updateSpaceMute(space.spaceId, actor.id, true, false);
  await turn();
  assert.deepEqual(calls, [audio]);
  await assert.rejects(rooms.issueDisplayAudio(seat.sessionToken));
  policy.resolve();
  await mute;
  await rooms.updateSpaceMute(space.spaceId, actor.id, false, false);
  const cleanup = tick();
  await started.promise;
  let issued = false;
  const grant = rooms.issueDisplayAudio(seat.sessionToken).then(() => { issued = true; });
  await turn();
  assert.equal(issued, false);
  removal.resolve();
  await Promise.all([cleanup, grant]);
  assert.equal(issued, true);
  await tick(60_000);
  assert.deepEqual(calls, [audio, audio]);
});

test('restored seats check playback once before watching, never adding an app seat', async t => {
  const checked: string[] = [];
  let missingScreens = 0;
  const { rooms, join } = fixture();
  let saved: RoomRecord[] = [];
  rooms.onVoiceChange = values => { saved = [...values]; };
  const seat = await join();
  await rooms.issueDisplayAudio(seat.sessionToken);
  const noAudio = await join('u_other');
  rooms.close();
  const next = fixture({
    async participantConnected(_, id) {
      if (id.endsWith('.display-audio')) checked.push(id);
      return id !== displayId(noAudio.participantId);
    },
    async sharingScreen() { missingScreens++; return false; },
  });
  t.after(() => next.rooms.close());
  next.rooms.resumeSpaces(saved);
  await next.tick();
  await next.tick();
  assert.equal(missingScreens, 2);
  assert.deepEqual(next.removed, [displayId(seat.participantId)]);
  assert.equal(next.rooms.getMetricsSnapshot().concurrentOnlineMembers, 2);
  await next.tick(40_000);
  await next.tick();
  assert.equal(checked.filter(id => id === displayId(noAudio.participantId)).length, 2);
  assert.equal(missingScreens, 2);
  next.rooms.close();
  await next.tick();
  assert.equal(next.removed.length, 2);
});

test('failed audio cleanup after a voluntary disconnect retries without touching the replacement seat', async t => {
  const attempts: string[] = [];
  const { rooms, join, tick } = fixture({
    async removeParticipant(_, id) {
      if (id.endsWith('.display-audio')) {
        attempts.push(id);
        if (attempts.length === 1) throw new Error('temporary timeout');
      }
    },
  });
  t.after(() => rooms.close());
  const first = await join();
  await rooms.issueDisplayAudio(first.sessionToken);
  await rooms.leaveRoom(first.sessionToken, first.roomId);
  const replacement = await join();
  await rooms.issueDisplayAudio(replacement.sessionToken);
  await tick();
  await tick(50_000);
  assert.deepEqual(attempts, Array(3).fill(displayId(first.participantId)));
  assert.equal(rooms.spaceVoices(space.spaceId).get(actor.id)?.participantId, replacement.participantId);
});

test('stopping the service cancels both pending checks and scheduled late cleanup', async () => {
  const probe = deferred<boolean>();
  let checks = 0;
  const { rooms, join, tick, removed } = fixture({
    async sharingScreen() {
      checks++;
      if (checks === 1) return true;
      if (checks === 2) return false;
      return probe.promise;
    },
  });
  const active = await join();
  await rooms.issueDisplayAudio(active.sessionToken);
  await tick();
  const pending = tick();
  await turn();
  rooms.close();
  probe.resolve(false);
  await pending;
  await tick(60_000);
  assert.equal(checks, 3);
  assert.deepEqual(removed, []);
});

test('playback checks share the four bounded presence workers', async t => {
  let tracking = false, running = 0, peak = 0, checks = 0;
  const { rooms, join, tick } = fixture({
    async sharingScreen() {
      if (tracking) {
        checks++;
        peak = Math.max(peak, ++running);
        await turn();
        running--;
      }
      return true;
    },
  });
  t.after(() => rooms.close());
  for (let i = 0; i < 7; i++) {
    const seat = await join('u_listener' + i);
    await rooms.issueDisplayAudio(seat.sessionToken);
  }
  tracking = true;
  await Promise.all([tick(), tick(0)]);
  assert.equal(checks, 7);
  assert.equal(peak, 4);
});
