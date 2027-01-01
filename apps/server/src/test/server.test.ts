import { DatabaseSync } from 'node:sqlite';
import { MonitorAccess, monitorFile } from '../monitor-access.js';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fsp from 'node:fs/promises';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { AccessToken, TokenVerifier } from 'livekit-server-sdk';
import sharp from 'sharp';
import { createTuoMengApp, type TuoMengApp } from '../app.js';
import {
  ConfigError,
  DEV_LIVEKIT_API_KEY,
  DEV_LIVEKIT_API_SECRET,
  DEV_SESSION_SIGNING_SECRET,
  loadConfig,
  type ServerConfig,
} from '../config.js';
import { Errors } from '../errors.js';
import { LiveKitServiceGateway, type IssueLiveKitTokenParams, type LiveKitGateway } from '../livekit.js';
import { configuredProviders } from '../social-provider.js';

interface LiveKitCallRecord {
  action: 'ensureRoom' | 'deleteRoom' | 'removeParticipant' | 'setParticipantHostMuted';
  roomId: string;
  participantId?: string;
  muted?: boolean;
  maxParticipants?: number;
}

class FakeLiveKitGateway implements LiveKitGateway {
  public ready = true;
  public failEnsureRoom = false;
  public readonly calls: LiveKitCallRecord[] = [];
  private readonly apiKey: string;
  private readonly apiSecret: string;

  constructor(apiKey: string, apiSecret: string) {
    this.apiKey = apiKey;
    this.apiSecret = apiSecret;
  }

  public async isReady(): Promise<boolean> {
    return this.ready;
  }

  public async ensureRoom(roomId: string, maxParticipants: number): Promise<void> {
    this.calls.push({ action: 'ensureRoom', roomId, maxParticipants });
    if (this.failEnsureRoom) {
      throw Errors.livekitUnavailable();
    }
  }

  public async deleteRoom(roomId: string): Promise<void> {
    this.calls.push({ action: 'deleteRoom', roomId });
  }

  public async removeParticipant(roomId: string, participantId: string): Promise<void> {
    this.calls.push({ action: 'removeParticipant', roomId, participantId });
  }

  public async setParticipantHostMuted(
    roomId: string,
    participantId: string,
    muted: boolean,
  ): Promise<void> {
    this.calls.push({ action: 'setParticipantHostMuted', roomId, participantId, muted });
  }

  public async issueParticipantToken(params: IssueLiveKitTokenParams): Promise<string> {
    const token = new AccessToken(this.apiKey, this.apiSecret, {
      identity: params.participantId,
      name: params.nickname,
      metadata: JSON.stringify({
        role: params.role,
        isHostMuted: params.isHostMuted,
      }),
      ttl: params.ttlSeconds,
    });
    token.addGrant({
      roomJoin: true,
      room: params.roomId,
      roomRecord: false,
      canPublish: !params.isHostMuted,
      canSubscribe: true,
      canPublishData: !params.textMuted,
      canUpdateOwnMetadata: false,
    });
    return token.toJwt();
  }
}

interface TestServerHarness {
  app: TuoMengApp;
  baseUrl: string;
  fakeLiveKit: FakeLiveKitGateway;
  setNow(ms: number): void;
  close(): Promise<void>;
}

async function startTestServer(
  overrides: Partial<ServerConfig> = {},
): Promise<TestServerHarness> {
  let currentNow = Date.now();
  const baseConfig = loadConfig({
    TUOMENG_IDENTITY_DB: ':memory:',
    TUOMENG_ALLOW_DEV_DEFAULTS: 'true',
    LOG_REQUESTS: 'false',
  });
  const config: ServerConfig = {
    ...baseConfig,
    host: '127.0.0.1',
    port: 0,
    logRequests: false,
    ...overrides,
  };
  const fakeLiveKit = new FakeLiveKitGateway(config.livekitApiKey, config.livekitApiSecret);
  const app = createTuoMengApp(config, {
    livekit: fakeLiveKit,
    nowProvider: () => currentNow,
  });

  await new Promise<void>((resolve) => {
    app.server.listen(0, '127.0.0.1', () => resolve());
  });
  const addr = app.server.address() as AddressInfo;
  const baseUrl = `http://127.0.0.1:${addr.port}`;

  return {
    app,
    baseUrl,
    fakeLiveKit,
    setNow(ms: number) {
      currentNow = ms;
    },
    async close() {
      await new Promise<void>((resolve, reject) => {
        app.server.close((err) => (err ? reject(err) : resolve()));
      });
    },
  };
}

async function jsonRequest(
  baseUrl: string,
  method: string,
  route: string,
  options: {
    body?: unknown;
    headers?: Record<string, string>;
  } = {},
): Promise<{ status: number; headers: Headers; body: Record<string, any> }> {
  const headers: Record<string, string> = { ...(options.headers ?? {}) };
  let payload: string | undefined;
  if (options.body !== undefined) {
    headers['Content-Type'] = 'application/json';
    payload = JSON.stringify(options.body);
  }
  const response = await fetch(`${baseUrl}${route}`, {
    method,
    headers,
    body: payload,
  });
  const text = await response.text();
  const body = text ? (JSON.parse(text) as Record<string, any>) : {};
  return { status: response.status, headers: response.headers, body };
}

function bearer(token: string): Record<string, string> {
  return { Authorization: 'Bearer ' + token };
}

test('HTTP legacy owner retains their space through renewal and recovery on another device', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, token?: string, body: object = {}) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { body, headers: token ? bearer(token) : {} });
  const list = (token: string) => jsonRequest(server.baseUrl, 'GET', '/api/v1/spaces', { headers: bearer(token) });
  const login = await post('auth/local', undefined, { nickname: '原房主' });
  const owner = login.body.token;
  const created = await post('spaces', owner, { name: '小队' });
  assert.equal(created.status, 201);
  const enrollment = await post('auth/device', owner);
  assert.equal(enrollment.headers.get('cache-control'), 'no-store');
  const device = enrollment.body.deviceKey;
  const { recoveryCode } = (await post('auth/recovery', owner)).body;
  server.setNow(Date.now() + 31 * 86400000);
  assert.equal((await list(owner)).status, 401);
  assert.equal((await list(device)).status, 401);
  const renewed = await post('auth/renew', device);
  assert.equal(renewed.status, 200);
  const other = await post('auth/recover', undefined, { recoveryCode });
  assert.equal(other.status, 200);
  for (const token of [renewed.body.token, other.body.token]) {
    const current = await list(token);
    assert.equal(current.body.spaces[0].role, 'owner');
    assert.equal(current.body.spaces[0].id, created.body.id);
    assert.equal(current.body.user.id, login.body.user.id);
  }
  assert.equal((await post('auth/logout', device)).status, 200);
  assert.equal((await list(renewed.body.token)).status, 401);
  assert.equal((await post('auth/renew', device)).status, 401);
  assert.equal((await list(other.body.token)).status, 200);
});

test('HTTP renames synchronize across devices and live calls without changing space access or chat history', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, token?: string, body: object = {}) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { headers: token ? bearer(token) : {}, body });
  const get = (path: string, token: string) =>
    jsonRequest(server.baseUrl, 'GET', '/api/v1/' + path, { headers: bearer(token) });
  const owner = (await post('auth/local', undefined, { nickname: '原名' })).body;
  const other = (await post('auth/local', undefined, { nickname: '管理员' })).body;
  const { recoveryCode } = (await post('auth/recovery', owner.token)).body;
  const phone = (await post('auth/recover', undefined, { recoveryCode })).body.token;
  const password = crypto.randomUUID();
  const { id, inviteCode } = (await post('spaces', owner.token, { name: '原服', password })).body;
  const space = 'spaces/' + id;
  assert.equal((await post('spaces/join', other.token, { inviteCode, password })).status, 200);
  await post(space + '/members', owner.token, { action: 'admin', enabled: true, userId: other.user.id });
  const settings = (await post(space + '/settings', phone, { inviteRole: 'admin', roles: ['新手'] })).body;
  assert.equal((await post(space + '/settings', other.token, { name: '其他服' })).status, 403);
  assert.equal((await post(space + '/settings', phone, { name: ' ' })).status, 400);
  assert.equal((await post(space + '/settings', phone, { name: '新'.repeat(41) })).status, 400);
  assert.equal((await post(space + '/settings', phone, { name: '回滚', inviteRole: 'invalid' })).status, 400);
  assert.equal((await get(space, owner.token)).body.name, '原服');
  const updated = (await post(space + '/settings', phone, { name: '  🌙新服  ' })).body;
  assert.equal(updated.name, '🌙新服');
  assert.equal(updated.inviteRole, 'admin');
  assert.equal(updated.locked, true);
  assert.equal(updated.joinId, settings.joinId);
  assert.deepEqual(updated.roles, ['新手']);
  assert.equal((await get('spaces', other.token)).body.spaces[0].name, updated.name);
  const messages = space + '/channels/' + updated.channels.find((c: {kind: string}) => c.kind === 'text').id + '/messages';
  await post(messages, owner.token, { text: '原消息' });
  const call = (await post(space + '/voice', owner.token, { deviceKind: 'mobile' })).body;
  const renamed = (await post('auth/profile', phone, { nickname: '  新名字  ' })).body.user;
  assert.equal(renamed.id, owner.user.id);
  assert.equal((await get('spaces', owner.token)).body.user.nickname, '新名字');
  assert.equal((await get(space, other.token)).body.members[0].nickname, '新名字');
  const state = (await get('rooms/' + call.roomId + '/state', call.sessionToken)).body;
  assert.equal(state.members[0].participantId, call.participantId);
  assert.equal(state.members[0].nickname, '新名字');
  assert.equal(state.members[0].deviceKind, 'mobile');
  assert.equal((await get(space, other.token)).body.members[0].deviceKind, 'mobile');
  assert.equal((await post(messages, owner.token, { text: '新消息' })).body.nickname, '新名字');
  const history = (await get(messages, other.token)).body.messages;
  assert.deepEqual(history.map((m: { nickname: string }) => m.nickname), ['新名字', '新名字']);
});

test('HTTP avatars persist, require current membership, reject stale versions and enforce owner-only writes', async t => {
  const directory = await fsp.mkdtemp(path.join(os.tmpdir(), 'tuomeng-avatars-'));
  const identityDb = path.join(directory, 'accounts.sqlite');
  let server = await startTestServer({ identityDb });
  t.after(async () => {
    await server.close();
    await fsp.unlink(identityDb);
    await fsp.rm(identityDb + '.monitor.sqlite', {force:true});
    await fsp.rmdir(directory);
  });
  const post = (path: string, token?: string, body: object = {}) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { headers: token ? bearer(token) : {}, body });
  const get = (path: string, token: string) =>
    jsonRequest(server.baseUrl, 'GET', '/api/v1/' + path, { headers: bearer(token) });
  const picture = await sharp({ create: { width: 512, height: 512, channels: 3, background: 'red' } }).png().toBuffer();
  const upload = (path: string, token: string, data: Uint8Array = picture) =>
    fetch(server.baseUrl + '/api/v1/' + path, { method: 'POST', headers: bearer(token), body: Buffer.from(data) });
  const read = (path: string, token: string) =>
    fetch(server.baseUrl + '/api/v1/' + path, { headers: bearer(token) });
  const login = async (nickname: string) => (await post('auth/local', undefined, { nickname })).body;
  const owner = await login('房主');
  const member = await login('队员');
  const outside = await login('访客');
  const { id, inviteCode } = (await post('spaces', owner.token, { name: '小队' })).body;
  const space = 'spaces/' + id;
  await post('spaces/join', member.token, { inviteCode });
  await post(space + '/members', owner.token, { action: 'admin', enabled: true, userId: member.user.id });
  const icon = space + '/avatar';
  const profile = 'auth/avatar';
  const byId = space + '/members/' + member.user.id + '/avatar';
  assert.equal((await get(profile, member.token)).status, 404);
  assert.equal((await upload(icon, member.token)).status, 403);
  assert.equal((await upload(byId, owner.token)).status, 403);
  assert.equal((await get(icon, outside.token)).status, 404);
  const set = async (path: string, token: string) => {
    const result = await upload(path, token);
    assert.equal(result.status, 200);
    return (await result.json() as { avatarVersion: string }).avatarVersion;
  };
  const iconVersion = await set(icon, owner.token);
  const firstVersion = await set(profile, member.token);
  const version = await set(profile, member.token);
  assert.ok(iconVersion && version && firstVersion && firstVersion !== version);
  assert.equal((await upload(profile, member.token, Buffer.from('bad'))).status, 400);
  assert.equal((await get(byId + '?v=' + firstVersion, owner.token)).status, 404);
  assert.equal((await get(byId, outside.token)).status, 404);
  await server.close();
  server = await startTestServer({ identityDb });
  const lobby = (await get('spaces', member.token)).body;
  assert.equal(lobby.user.avatarVersion, version);
  assert.equal(lobby.spaces[0].avatarVersion, iconVersion);
  const detail = (await get(space, owner.token)).body;
  assert.equal(detail.avatarVersion, iconVersion);
  assert.equal(detail.members[1].avatarVersion, version);
  const { recoveryCode } = (await post('auth/recovery', member.token)).body;
  assert.equal((await post('auth/recover', undefined, { recoveryCode })).body.user.avatarVersion, version);
  for (const response of [await read(profile, member.token), await read(icon, member.token),
    await read(byId + '?v=' + version, owner.token)]) {
    assert.equal(response.headers.get('content-type'), 'image/webp');
    assert.equal(response.headers.get('cache-control'), 'private, no-store');
    assert.equal((await sharp(Buffer.from(await response.arrayBuffer())).metadata()).width, 256);
  }
  assert.equal((await post(icon + '/clear', member.token)).status, 403);
  await post(space + '/members', owner.token, { action: 'block', enabled: true, userId: member.user.id });
  assert.equal((await get(icon, member.token)).status, 403);
  assert.equal((await read(byId, owner.token)).status, 200);
  assert.equal((await get(space, owner.token)).body.members[1].avatarVersion, version);
  assert.deepEqual((await post(profile + '/clear', member.token)).body, { avatarVersion: null });
  assert.equal((await get(profile, member.token)).status, 404);
  assert.equal((await get('spaces', member.token)).body.user.avatarVersion, undefined);
  assert.deepEqual((await post(icon + '/clear', owner.token)).body, { avatarVersion: null });
  assert.equal((await get(icon, owner.token)).status, 404);
});

test('LiveKit voice checks distinguish an absent caller from uncertain transport and joining states', async t => {
  const gateway = (timeout?: number) =>
    new LiveKitServiceGateway('http://127.0.0.1', DEV_LIVEKIT_API_KEY, DEV_LIVEKIT_API_SECRET, timeout);
  let response: () => Promise<Response>;
  const fetch = t.mock.method(globalThis, 'fetch', () => response());
  const check = () => gateway().participantConnected('room', 'self');
  for (const [state, expected] of [
    ['ACTIVE', true], ['DISCONNECTED', false], ['JOINING', undefined], ['JOINED', undefined],
  ] as const) {
    response = async () => Response.json({ identity: 'self', state, tracks: [] });
    assert.equal(await check(), expected, state);
  }
  const [url, request] = fetch.mock.calls[0]!.arguments;
  assert.equal(new URL(String(url)).pathname, '/twirp/livekit.RoomService/GetParticipant');
  assert.deepEqual(JSON.parse(String(request?.body)), { room: 'room', identity: 'self' });
  response = async () => Response.json({ identity: 'someone-else', state: 'DISCONNECTED' });
  assert.equal(await check(), undefined);
  response = async () => Response.json({ code: 'not_found', msg: 'participant not found' }, { status: 404 });
  assert.equal(await check(), false);
  response = async () => new Response('page not found', { status: 404 });
  assert.equal(await check(), undefined);
  response = async () => Response.json({ code: 'internal', msg: 'upstream not found' }, { status: 500 });
  assert.equal(await check(), undefined);
  response = async () => {
    await new Promise(resolve => setTimeout(resolve, 50));
    return Response.json({ identity: 'self', state: 'DISCONNECTED' });
  };
  assert.equal(await gateway(5).participantConnected('room', 'self'), undefined);
});

test('HTTP voice status is opt-in, scoped to the authenticated caller, and rechecks membership', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, body: object) => jsonRequest(server.baseUrl, 'POST', '/api/v1/rooms' + path, { body });
  const host = (await post('', { nickname: '队长', clientId: 'owner' })).body;
  const member = (await post('/join', { nickname: '队员', clientId: 'phone', inviteCode: host.inviteCode })).body;
  const get = (query: string, token = member.sessionToken) => jsonRequest(
    server.baseUrl, 'GET', '/api/v1/rooms/' + host.roomId + '/state' + query, { headers: bearer(token) },
  );
  const checks: string[][] = [];
  let result: boolean | undefined;
  server.app.livekit.participantConnected = async (room, participant) => {
    checks.push([room, participant]);
    return result;
  };
  const plain = await get('');
  assert.equal(plain.status, 200);
  assert.equal('voiceConnected' in plain.body, false);
  assert.deepEqual((await get('?checkVoice=0')).body, plain.body);
  assert.equal((await get('?checkVoice=1', 'invalid')).status, 401);
  assert.deepEqual(checks, []);
  for (result of [true, false, undefined]) {
    const checked = await get('?checkVoice=1&participantId=' + host.participantId);
    assert.equal(checked.status, 200);
    assert.equal(checked.headers.get('cache-control'), 'no-store');
    assert.deepEqual(checked.body, result === undefined ? plain.body : { ...plain.body, voiceConnected: result });
  }
  assert.deepEqual(checks, Array(3).fill([host.roomId, member.participantId]));
  server.app.livekit.participantConnected = async () => {
    await server.app.roomService.kickParticipant(host.sessionToken, host.roomId, member.participantId);
    throw new Error('probe interrupted');
  };
  const removed = await get('?checkVoice=1');
  assert.equal(removed.status, 403);
  assert.equal(removed.body.error.code, 'PARTICIPANT_KICKED');
  assert.equal('members' in removed.body || 'voiceConnected' in removed.body, false);
});

test('two logged-in devices transfer a single voice presence without revoking either account', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, token?: string, body: object = {}) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { body, headers: token ? bearer(token) : {} });
  const get = (path: string, token: string) =>
    jsonRequest(server.baseUrl, 'GET', '/api/v1/' + path, { headers: bearer(token) });
  const desktop = (await post('auth/local', undefined, { nickname: '切换设备' })).body.token;
  const { id } = (await post('spaces', desktop, { name: '小队' })).body;
  const { recoveryCode } = (await post('auth/recovery', desktop)).body;
  const phone = (await post('auth/recover', undefined, { recoveryCode })).body.token;
  assert.notEqual(desktop, phone);
  const base = 'spaces/' + id;
  const old = (await post(base + '/voice', desktop)).body;
  const room = 'rooms/' + old.roomId;
  const next = (await post(base + '/voice', phone)).body;
  assert.equal(old.roomId, next.roomId);
  assert.notEqual(old.participantId, next.participantId);
  assert.equal(server.fakeLiveKit.calls.filter(c =>
    c.action === 'removeParticipant' && c.participantId === old.participantId).length, 1);
  for (const result of [
    await post('sessions/renew', old.sessionToken),
    await post(room + '/leave', old.sessionToken),
    await get(room + '/state', old.sessionToken),
  ]) {
    assert.equal(result.status, 409);
    assert.equal(result.body.error.code, 'VOICE_REPLACED');
    assert.equal(result.body.error.retryable, false);
  }
  const refreshed = await post('sessions/renew', next.sessionToken);
  assert.equal(refreshed.status, 200);
  const state = (await get(room + '/state', refreshed.body.sessionToken)).body;
  assert.deepEqual(state.members.map((m: {participantId: string}) => m.participantId), [next.participantId]);
  for (const token of [desktop, phone]) {
    const view = await get(base, token);
    assert.equal(view.body.channels[0].voiceCount, 1);
    assert.equal(view.body.members[0].participantId, next.participantId);
  }
  const last = await post(base + '/voice', desktop);
  assert.equal(last.status, 200);
  assert.equal((await post(room + '/leave', next.sessionToken)).body.error.code, 'VOICE_REPLACED');
  assert.equal((await get(room + '/state', last.body.sessionToken)).body.members.length, 1);
});

test('HTTP protected space, unlock, roles, members, channel and owner-confirmed removal', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, body: object, token?: string) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { body, headers: token ? bearer(token) : {} });
  const get = (path: string, token: string) =>
    jsonRequest(server.baseUrl, 'GET', '/api/v1/' + path, { headers: bearer(token) });
  const host = (await post('auth/local', { nickname: '房主' })).body.token;
  const other = (await post('auth/local', { nickname: '新成员' })).body;
  const pass = crypto.randomUUID();
  const { id, inviteCode, locked } = (await post('spaces', { name: '队伍', password: pass }, host)).body;
  assert.equal(locked, true);
  const base = 'spaces/' + id;
  assert.equal((await post('spaces/join', { inviteCode }, other.token)).body.error.code, 'ROOM_LOCKED');
  assert.equal((await post('spaces/join', { inviteCode, password: '错误' }, other.token)).status, 403);
  assert.equal((await get(base, other.token)).status, 404);
  assert.equal((await post('spaces/join', { inviteCode, password: pass }, other.token)).status, 200);
  const settings = await post(base + '/settings', { inviteRole: 'admin', roles: ['指挥'] }, host);
  assert.notEqual(settings.body.joinId, inviteCode);
  assert.equal((await get(base, other.token)).body.joinId, undefined);
  const result = await post(base + '/channels', {
    name: '战术', action: 'create', kind: 'text', password: pass, access: 'roles', roles: ['指挥'],
  }, host);
  assert.equal(result.status, 200);
  const channelId = result.body.channels.find((channel: { name: string }) => channel.name === '战术').id;
  assert.equal(JSON.stringify(result.body).includes(pass), false);
  assert.equal(JSON.stringify(result.body).includes('scrypt'), false);
  const unlock = () => post(base + '/channels', { channelId, action: 'unlock', password: pass }, other.token);
  assert.equal((await unlock()).status, 403);
  const member = await post(base + '/members', { action: 'roles', userId: other.user.id, roles: ['指挥'] }, host);
  assert.equal(member.status, 200);
  const messages = base + '/channels/' + channelId + '/messages';
  assert.equal((await get(messages, other.token)).status, 403);
  assert.equal((await unlock()).status, 200);
  assert.equal((await post(messages, { text: '内容' }, other.token)).status, 201);
  assert.equal((await post(base + '/voice', { channelId }, other.token)).status, 400);
  assert.equal((await post(base + '/delete', { confirmName: '队伍' }, other.token)).status, 403);
  assert.equal((await post(base + '/delete', { confirmName: '错字' }, host)).status, 400);
  assert.equal((await get(messages, host)).body.messages.length, 1);
  assert.deepEqual((await post(base + '/delete', { confirmName: '队伍' }, host)).body, { ok: true });
  assert.equal((await get(base, host)).status, 404);
  assert.equal((await get(messages, other.token)).status, 404);
});

test('HTTP automatic moves are conditional on the original active voice seat and exact pending destination', async t => {
  const server = await startTestServer();
  t.after(() => server.close());
  const post = (path: string, body: object, token?: string) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + path, { body, headers: token ? bearer(token) : {} });
  const owner = (await post('auth/local', { nickname: '调动' })).body.token;
  const desktop = (await post('auth/local', { nickname: '两端' })).body;
  const { recoveryCode } = (await post('auth/recovery', {}, desktop.token)).body;
  const phone = (await post('auth/recover', { recoveryCode })).body.token;
  const { id, inviteCode } = (await post('spaces', { name: '换频道' }, owner)).body;
  const base = 'spaces/' + id;
  await post('spaces/join', { inviteCode }, desktop.token);
  const detail = await post(base + '/channels', { action: 'create', name: '目标' }, owner);
  const channelId = detail.body.channels[1].id;
  const move = () => post(base + '/members', { userId: desktop.user.id, action: 'move', channelId }, owner);
  const voice = (token: string, payload: object = {}) => post(base + '/voice', payload, token);
  const first = (await voice(desktop.token)).body;
  const request = { channelId, moved: true, expectedParticipantId: first.participantId };
  assert.equal((await voice(desktop.token, request)).status, 400);
  assert.equal((await move()).status, 200);
  for (const invalid of [
    { channelId, moved: true }, { channelId, expectedParticipantId: first.participantId },
    { ...request, moved: false }, { ...request, channelId: 'default' },
  ]) {
    assert.equal((await voice(desktop.token, invalid)).status, 400);
  }
  const second = (await voice(phone)).body;
  assert.equal((await move()).status, 200);
  const late = await voice(desktop.token, request);
  assert.equal(late.status, 409);
  assert.equal(late.body.error.code, 'VOICE_REPLACED');
  assert.equal((await post('sessions/renew', {}, second.sessionToken)).status, 200);
  const valid = { ...request, expectedParticipantId: second.participantId };
  const moved = await voice(phone, valid);
  assert.equal(moved.status, 200);
  assert.equal(moved.body.channelId, channelId);
  assert.equal((await voice(phone, valid)).body.error.code, 'VOICE_REPLACED');
  assert.equal((await post('sessions/renew', {}, moved.body.sessionToken)).status, 200);
});

test('only a route probe receives the configured service address, never a forwarded host', async t => {
  const server = await startTestServer({ publicBaseUrl: 'https://203.0.113.41/team' });
  t.after(() => server.close());
  const normal = await jsonRequest(server.baseUrl, 'GET', '/api/v1/auth/options');
  assert.equal(normal.headers.get('X-TuoMeng-Gateway'), null);
  const probe = await jsonRequest(server.baseUrl, 'GET', '/api/v1/auth/options', {
    headers: { 'X-TuoMeng-Route': '1', 'X-Forwarded-Host': 'other.example' },
  });
  assert.equal(probe.headers.get('X-TuoMeng-Gateway'), '203.0.113.41');
  assert.deepEqual(probe.body, normal.body);
});

test('HTTP local lobby: nickname, private spaces, shared voice call, leave and sign out', async t => {
  const createSecret = crypto.randomUUID();
  const server = await startTestServer({ roomCreateSecret: createSecret, publicBaseUrl: 'https://voice.example.org' });
  t.after(() => server.close());
  const { baseUrl } = server;
  const options = await jsonRequest(baseUrl, 'GET', '/api/v1/auth/options');
  assert.equal(options.status, 200);
  assert.deepEqual(options.body, {
    service: 'tuomeng-server', providers: [], local: true, deviceLogin: true, createSecretRequired: true,
    inviteBaseUrl: 'https://voice.example.org',
  });
  const local = async (nickname: string) => {
    const login = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/local', { body: { nickname } });
    assert.equal(login.status, 201);
    assert.equal(login.body.user.nickname, nickname);
    return bearer(login.body.token);
  };
  const owner = await local('房主');
  const member = await local('朋友');
  const rename = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/profile', {
    headers: member, body: { nickname: '改名后' },
  });
  assert.equal(rename.status, 200);
  assert.equal(rename.body.user.nickname, '改名后');
  const name = '周末小队';
  const denied = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces', { headers: owner, body: { name } });
  assert.equal(denied.status, 403);
  assert.equal(denied.body.error.code, 'CREATE_SECRET_REQUIRED');
  const created = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces', {
    headers: { ...owner, 'X-Create-Secret': createSecret }, body: { name },
  });
  assert.equal(created.status, 201);
  assert.equal(created.body.role, 'owner');
  const { id, inviteCode } = created.body;
  const path = '/api/v1/spaces/' + id;
  assert.deepEqual((await jsonRequest(baseUrl, 'GET', '/api/v1/spaces', { headers: member })).body.spaces, []);
  const joined = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces/join', {
    headers: member, body: { inviteCode },
  });
  assert.equal(joined.status, 200);
  assert.deepEqual(joined.body, { id, name, role: 'member', memberCount: 2, totalMembers: 2,
    inviteRole: 'member', locked: false, joinId: inviteCode });
  const host = await jsonRequest(baseUrl, 'POST', path + '/voice', { headers: owner });
  const call = await jsonRequest(baseUrl, 'POST', path + '/voice', { headers: member });
  assert.equal(host.status, 200);
  assert.equal(call.status, 200);
  assert.equal(host.body.roomId, call.body.roomId);
  assert.equal(call.body.nickname, '改名后');
  assert.equal(call.body.role, 'member');
  assert.equal(host.body.inviteLink, undefined);
  assert.ok(call.body.livekitToken);
  const state = await jsonRequest(baseUrl, 'GET', '/api/v1/rooms/' + host.body.roomId + '/state', {
    headers: bearer(host.body.sessionToken),
  });
  assert.equal(state.status, 200);
  assert.deepEqual(state.body.members.map((m: { nickname: string }) => m.nickname), ['房主', '改名后']);
  const rotated = await jsonRequest(baseUrl, 'POST', path + '/rotate', { headers: owner });
  assert.equal(rotated.status, 200);
  assert.notEqual(rotated.body.inviteCode, inviteCode);
  assert.equal((await jsonRequest(baseUrl, 'POST', path + '/leave', { headers: member })).status, 200);
  const afterLeave = await jsonRequest(baseUrl, 'GET', '/api/v1/spaces', { headers: member });
  assert.deepEqual(afterLeave.body, { user: rename.body.user, spaces: [] });
  assert.equal((await jsonRequest(baseUrl, 'POST', '/api/v1/auth/logout', { headers: member })).status, 200);
  assert.equal((await jsonRequest(baseUrl, 'GET', '/api/v1/spaces', { headers: member })).status, 401);
});

test('HTTP persistent chat: isolated history, download, channel deletion and blocked accounts', async t => {
  const directory = await fsp.mkdtemp(path.join(os.tmpdir(), 'tuomeng-history-'));
  const identityDb = path.join(directory, 'identity.sqlite');
  let server = await startTestServer({ identityDb });
  t.after(async () => {
    await server.close();
    await fsp.unlink(identityDb);
    await fsp.rm(identityDb + '.monitor.sqlite', {force:true});
    await fsp.rm(identityDb + '.blocks', {recursive:true,force:true});
    await fsp.rmdir(directory);
  });
  const post = (route: string, body: unknown, headers: Record<string, string> = {}) =>
    jsonRequest(server.baseUrl, 'POST', '/api/v1/' + route, { headers, body });
  const get = (route: string, headers: Record<string, string>) =>
    jsonRequest(server.baseUrl, 'GET', '/api/v1/' + route, { headers });
  const login = async (nickname: string) => {
    const result = await post('auth/local', { nickname });
    return { headers: bearer(result.body.token), id: result.body.user.id };
  };
  const owner = await login('创建者');
  const mod = await login('管理员');
  const member = await login('小伙伴');
  const outside = await login('访客');
  const { id, inviteCode } = (await post('spaces', { name: '小队' }, owner.headers)).body;
  const base = 'spaces/' + id;
  for (const person of [mod, member]) {
    assert.equal((await post('spaces/join', { inviteCode }, person.headers)).status, 200);
  }
  const initial = await get(base, member.headers);
  assert.equal(initial.body.selfId, member.id);
  assert.equal(initial.body.inviteCode, undefined);
  assert.equal(initial.body.joinId, inviteCode);
  assert.deepEqual(initial.body.channels.map((c: { kind: string }) => c.kind), ['voice', 'text']);
  assert.deepEqual(initial.body.channels[0], { id: 'default', name: '大厅', isDefault: true, voiceCount: 0,
    kind: 'voice', access: 'member', roles: [], writeAccess: 'member', writeRoles: [],
    allowed: true, canWrite: true, locked: false, unlocked: true });
  assert.equal((await get(base, outside.headers)).status, 404);
  const promote = await post(base + '/members', { action: 'admin', userId: mod.id, enabled: true }, owner.headers);
  assert.equal(promote.status, 200);
  const creation = await post(base + '/channels', { action: 'create', name: '夜读', kind: 'text' }, mod.headers);
  assert.equal(creation.body.role, 'admin');
  const channelId = creation.body.channels.find((c: {name: string}) => c.name === '夜读').id;
  const scope = base + '/channels/' + channelId;
  const history = scope + '/messages';
  const lobby = base + '/channels/default/messages';
  for (let i = 1; i <= 5; i++) {
    const result = await post(history, { text: '消息 ' + i }, member.headers);
    assert.equal(result.status, 201);
    assert.equal(result.body.userId, member.id);
    assert.equal(result.body.nickname, '小伙伴');
    assert.equal(result.body.id, i);
  }
  assert.equal((await post(history, { text: '含控制符\x00' }, member.headers)).status, 400);
  assert.equal((await post(history, { text: '  ' }, member.headers)).status, 400);
  assert.equal((await get(lobby, member.headers)).status, 404);
  assert.equal((await post(lobby, { text: '误发' }, owner.headers)).status, 400);
  const voice = await post(base + '/channels', { action: 'create', name: '语音 2', kind: 'voice' }, mod.headers);
  const voiceId = voice.body.channels.find((c: {name: string}) => c.name === '语音 2').id;
  assert.equal((await get(base + '/channels/' + voiceId + '/messages', owner.headers)).status, 404);
  const wrong = await fetch(server.baseUrl + '/api/v1/' + base + '/channels/' + voiceId + '/files', {
    method: 'POST', headers: { ...owner.headers, 'X-File-Name': 'forbidden.txt' }, body: 'old client',
  });
  assert.equal(wrong.status, 400);
  assert.equal((await get(history, outside.headers)).status, 404);
  const page = async (params: string) => {
    const { body } = await get(history + '?' + params, owner.headers);
    return [body.messages.map((m: { id: number }) => m.id), body.hasMore];
  };
  assert.deepEqual(await page('limit=2'), [[4, 5], true]);
  assert.deepEqual(await page('before=4&limit=2'), [[2, 3], true]);
  assert.deepEqual(await page('before=2&limit=2'), [[1], false]);
  assert.deepEqual(await page('after=1&limit=2'), [[2, 3], true]);
  assert.deepEqual(await page('after=3&limit=2'), [[4, 5], false]);
  for (const params of ['before=3&after=1', 'before=-1', 'limit=101', 'limit=0', 'after=1&after=2']) {
    assert.equal((await get(history + '?' + params, owner.headers)).status, 400);
  }

  const longText = '  开头\n' + '多行😀\t'.repeat(5000) + '尾部  \n';
  const long = await post(history, { text: longText }, member.headers);
  assert.equal(long.status, 201);
  assert.equal((await get(history + '?after=5', owner.headers)).body.messages[0].text, longText);
  const png = await sharp({create:{width:1,height:1,channels:4,background:'red'}}).png().toBuffer();
  const upload = (name: string, data: Buffer, headers = member.headers) =>
    fetch(server.baseUrl + '/api/v1/' + scope + '/files', {
      method: 'POST', headers: { ...headers, 'X-File-Name': encodeURIComponent(name), 'Content-Type': 'image/png' },
      body: new Uint8Array(data),
    });
  for (const rejected of ['../abc', '..\\file.txt', 'C:folder.zip', 'nul.txt', 'a\r\nxyz', '..']) {
    assert.equal((await upload(rejected, png)).status, 400);
  }
  assert.equal((await upload('空.txt', Buffer.alloc(0))).status, 400);
  assert.equal((await upload('图.png', png, outside.headers)).status, 404);
  const opaque = await upload('图.png', Buffer.from('<html>test</html>'));
  assert.equal((await opaque.json() as any).attachment.mimeType, 'application/octet-stream');
  const uploaded = await upload('夏夜 (1).png', png);
  assert.equal(uploaded.status, 201);
  const image = await uploaded.json() as any;
  assert.equal(image.attachment.mimeType, 'image/png');
  assert.equal(image.attachment.name, '夏夜 (1).png');
  assert.equal(image.attachment.sizeBytes, png.length);
  const file = scope + '/files/' + image.attachment.id;
  const preview=await fetch(server.baseUrl+'/api/v1/'+file+'?preview=1',{headers:owner.headers});
  assert.equal(preview.headers.get('content-type'),'image/webp');
  assert.equal((await sharp(Buffer.from(await preview.arrayBuffer())).metadata()).width,1);
  assert.equal((await get(file, {})).status, 401);
  assert.equal((await get(file, outside.headers)).status, 404);
  assert.equal((await get(base + '/channels/default/files/' + image.attachment.id, owner.headers)).status, 400);
  const otherText = initial.body.channels[1].id;
  assert.equal((await get(base + '/channels/' + otherText + '/files/' + image.attachment.id, owner.headers)).status, 404);

  await server.close();
  server = await startTestServer({ identityDb });
  assert.deepEqual((await get(history + '?limit=1', member.headers)).body.messages, [image]);
  const response = await fetch(server.baseUrl + '/api/v1/' + file, { headers: owner.headers });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-type'), 'image/png');
  assert.equal(response.headers.get('x-content-type-options'), 'nosniff');
  assert.match(response.headers.get('content-disposition')!, /^attachment;/);
  assert.deepEqual(Buffer.from(await response.arrayBuffer()), png);

  // Each chunk is authenticated independently. No partial messages, mixed
  // senders, stale offsets or corrupted multi-byte characters after restart.
  const part = 512 * 1024;
  const first = Buffer.from('头'.repeat(Math.floor(part / 3)));
  const last = Buffer.from('🌕 末尾\n');
  const transfer = (data: Buffer, uploadId?: string, headers = member.headers, pos = first.length, text = true) =>
    fetch(server.baseUrl + '/api/v1/' + scope + '/transfers', {
      method: 'POST', headers: {
        ...headers, 'X-Upload-Size': String(first.length + last.length),
        'X-Upload-Offset': String(uploadId ? pos : 0),
        ...(text ? { 'X-Chat-Text': '1' } : { 'X-File-Name': 'file.bin' }),
        ...(uploadId ? { 'X-Upload-Id': uploadId } : {}),
      },
      body: new Uint8Array(data),
    });
  assert.equal((await transfer(Buffer.from('too short'))).status, 400);
  assert.equal((await transfer(Buffer.alloc(part + 1), undefined, member.headers, 0, false)).status, 400);
  const started = await transfer(first);
  assert.equal(started.status, 202);
  const start = await started.json() as any;
  assert.equal(start.received, first.length);
  assert.equal((await get(history + '?after=' + image.id, owner.headers)).body.messages.length, 0);
  assert.equal((await transfer(last, start.uploadId, owner.headers)).status, 400);
  assert.equal((await transfer(last, start.uploadId, member.headers, part)).status, 400);
  const done = await transfer(last, start.uploadId);
  assert.equal(done.status, 201);
  const big = await done.json() as any;
  assert.equal(big.attachment.mimeType, 'text/plain; charset=utf-8');
  const matching=await post(history,{search:'头🌕 末尾'},owner.headers);
  assert.equal(matching.body.messages[0].id,big.id);
  assert.match(matching.body.messages[0].text,/头🌕 末尾/);
  assert.equal((await transfer(last, start.uploadId)).status, 400);
  const extra = await get(history + '?after=' + image.id, owner.headers);
  assert.deepEqual(extra.body.messages, [big]);
  const original = await fetch(server.baseUrl + '/api/v1/' + scope + '/files/' + big.attachment.id,
    { headers: owner.headers });
  assert.deepEqual(Buffer.from(await original.arrayBuffer()), Buffer.concat([first, last]));
  const next = await transfer(first, undefined, member.headers, 0, false);
  assert.equal(next.status, 202);
  const unfinished = (await next.json() as any).uploadId;
  const toggle = (action: string, enabled: boolean) =>
    post(base + '/members', { action, userId: member.id, enabled }, mod.headers);
  assert.equal((await toggle('textMute', true)).status, 200);
  assert.equal((await transfer(last, unfinished)).status, 403);
  assert.equal((await get(history + '?after=' + big.id, owner.headers)).body.messages.length, 0);
  assert.equal((await post(history, { text: '无法发送' }, member.headers)).status, 403);
  assert.equal((await upload('图.png', png)).status, 403);
  assert.equal((await get(history, member.headers)).status, 200);
  assert.equal((await toggle('block', true)).status, 200);
  assert.deepEqual((await get('spaces', member.headers)).body.spaces, []);
  for (const route of [base, file, history, lobby]) {
    const result = await get(route, member.headers);
    assert.equal(result.status, 403);
    assert.equal(result.body.error.code, 'PARTICIPANT_KICKED');
  }
  assert.equal((await post('spaces/join', { inviteCode }, member.headers)).status, 403);
  assert.equal((await post(base + '/voice', {}, member.headers)).status, 403);
  assert.equal((await toggle('block', false)).status, 200);
  assert.equal((await get(history, member.headers)).status, 404);
  assert.equal((await post('spaces/join', { inviteCode }, member.headers)).status, 200);
  assert.equal((await get(history, member.headers)).status, 200);
  const remove = { action: 'delete', channelId, confirmHistory: true };
  assert.equal((await post(base + '/channels', remove, mod.headers)).status, 403);
  assert.equal((await post(base + '/channels', { ...remove, confirmHistory: false }, owner.headers)).status, 400);
  assert.equal((await post(base + '/channels', remove, owner.headers)).status, 200);
  assert.equal((await get(file, member.headers)).status, 404);
  assert.equal((await get(history, member.headers)).status, 404);
});

test('HTTP production lobby with no configured provider does not enable local sign-in', async t => {
  const server = await startTestServer({ allowDevDefaults: false, devMode: false });
  t.after(() => server.close());
  const options = await jsonRequest(server.baseUrl, 'GET', '/api/v1/auth/options');
  assert.equal(options.status, 200);
  assert.equal(options.body.local, false);
  assert.deepEqual(options.body.providers, []);
  const local = await jsonRequest(server.baseUrl, 'POST', '/api/v1/auth/local', {
    body: { nickname: '朋友' },
  });
  assert.equal(local.status, 401);
  assert.equal(local.body.error.code, 'UNAUTHORIZED');
});

function productionSettings(): NodeJS.ProcessEnv {
  const media = crypto.randomUUID();
  const session = crypto.randomUUID();
  return {
    TUOMENG_ALLOW_DEV_DEFAULTS: 'false',
    TUOMENG_IDENTITY_DB: ':memory:',
    LOG_REQUESTS: 'false',
    LIVEKIT_API_KEY: crypto.randomUUID(),
    LIVEKIT_API_SECRET: media,
    SESSION_SIGNING_SECRET: session,
  };
}

test('beta is opt-in; empty, truncated and placeholder codes fail configuration', () => {
  const env = productionSettings();
  assert.equal(loadConfig(env).betaPasscode, undefined);
  for (const code of ['', '   ', crypto.randomUUID().slice(0, 11), 'replace-with-example']) {
    assert.throws(() => loadConfig({ ...env, TUOMENG_BETA_PASSCODE: code }), ConfigError);
  }
  const min = crypto.randomUUID().slice(0, 12);
  assert.ok(loadConfig({ ...env, TUOMENG_BETA_PASSCODE: min }).betaPasscode);
});

test('HTTP beta admits invited users without enabling development or legacy anonymous rooms', async t => {
  const betaCode = crypto.randomUUID();
  const server = await startTestServer(loadConfig({
    ...productionSettings(),
    TUOMENG_BETA_PASSCODE: betaCode,
    UPDATES_DIR: path.join(os.tmpdir(), crypto.randomUUID()),
  }));
  t.after(() => server.close());
  const { baseUrl } = server;
  const health = await jsonRequest(baseUrl, 'GET', '/healthz');
  assert.equal(health.status, 200);
  assert.equal(health.body.devMode, false);
  const updates = await jsonRequest(baseUrl, 'GET', '/api/v1/updates/manifest?channel=test');
  assert.equal(updates.body.error.code, 'UPDATE_NOT_FOUND');
  const options = await jsonRequest(baseUrl, 'GET', '/api/v1/auth/options');
  assert.equal(options.status, 200);
  assert.equal(options.body.beta, true);
  assert.equal(options.body.local, true);
  assert.equal(JSON.stringify(options.body).includes(betaCode), false);
  for (const body of [{ nickname: '来客' }, { nickname: '来客', betaCode: crypto.randomUUID() }]) {
    const denied = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/local', { body });
    assert.equal(denied.status, 401);
    assert.equal(denied.body.error.code, 'UNAUTHORIZED');
  }
  for (const path of ['/api/v1/rooms', '/api/v1/rooms/join', '/api/v1/spaces', '/api/v1/spaces/join']) {
    const anonymous = await jsonRequest(baseUrl, 'POST', path, {
      body: { nickname: '来客', clientId: 'mock-user', name: '开黑', inviteCode: 'test' },
    });
    assert.equal(anonymous.status, 401);
  }
  assert.equal(server.fakeLiveKit.calls.length, 0);
  const signIn = async (nickname: string) => {
    const login = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/local', { body: { nickname, betaCode } });
    assert.equal(login.status, 201);
    return bearer(login.body.token);
  };
  const owner = await signIn('一号');
  const member = await signIn('二号');
  const created = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces', {
    headers: owner, body: { name: '一起开黑' },
  });
  assert.equal(created.status, 201);
  const joined = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces/join', {
    headers: member, body: { inviteCode: created.body.inviteCode },
  });
  assert.equal(joined.status, 200);
  const route = '/api/v1/spaces/' + created.body.id + '/voice';
  const host = await jsonRequest(baseUrl, 'POST', route, { headers: owner });
  const voice = await jsonRequest(baseUrl, 'POST', route, { headers: member });
  assert.equal(host.status, 200);
  assert.equal(voice.status, 200);
  assert.equal(host.body.roomId, voice.body.roomId);
  const headers = bearer(voice.body.sessionToken);
  const state = await jsonRequest(baseUrl, 'GET', '/api/v1/rooms/' + voice.body.roomId + '/state', { headers });
  assert.equal(state.status, 200);
  assert.equal(state.body.members.length, 2);
  const renewed = await jsonRequest(baseUrl, 'POST', '/api/v1/sessions/renew', { headers });
  assert.equal(renewed.status, 200);
  assert.ok(renewed.body.livekitToken);
  const left = await jsonRequest(baseUrl, 'POST', '/api/v1/rooms/' + voice.body.roomId + '/leave', { headers });
  assert.equal(left.status, 200);
});

test('a queued channel broadcast yields and rechecks permission for every remaining receiver', async t => {
  const { SpaceEvents } = await import('../space-events.js');
  const { EventEmitter } = await import('node:events');
  const events = new SpaceEvents();
  t.after(() => events.close());
  const done = new EventEmitter();
  const received: number[] = [];
  let allowed = true;
  for (let i=0; i<16; i++) {
    const res = Object.assign(new EventEmitter(), {
      writeHead() {}, end() {}, writableLength:0,
      write(data:string) {
        if (data !== 'data: chat/public\n\n') return;
        received.push(i);
        if (i===0) setImmediate(() => { allowed=false; });
        if (i===15) done.emit('last');
      },
    });
    events.open({res:res as unknown as import('node:http').ServerResponse,
      account:String(i), space:'group', check:channel => !channel || allowed || i===15});
  }
  events.notify('group','public');
  const timeout = setTimeout(() => done.emit('error', new Error('notification timeout')), 2000);
  try { await EventEmitter.once(done,'last'); }
  finally { clearTimeout(timeout); }
  assert.equal(received[0],0);
  assert.equal(received.at(-1),15);
  assert.ok(received.length<=9);
});

test('successful friends on one network have independent join and sign-in attempts', async t => {
  const betaCode = crypto.randomUUID();
  const server = await startTestServer({betaPasscode: betaCode, joinRateLimitMaxAttempts: 1});
  t.after(() => server.close());
  const post = (path:string, body:object, token?:string) => jsonRequest(
    server.baseUrl,'POST','/api/v1/'+path,{body, headers:token ? bearer(token) : {}});
  const login = async (nickname:string) => {
    const result = await post('auth/local',{nickname,betaCode});
    assert.equal(result.status,201);
    return result.body.token;
  };
  const [owner,a,b] = await Promise.all(['房主','甲','乙'].map(login));
  const {inviteCode} = (await post('spaces',{name:'同网'},owner)).body;
  for(const user of [a,b]){
    assert.equal((await post('spaces/join',{inviteCode},user)).status,200);
    assert.equal((await post('spaces/join',{inviteCode},user)).status,429);
  }
});

test('HTTP beta local sign-in shares the configured attempt limit', async t => {
  const server = await startTestServer(loadConfig({
    ...productionSettings(), TUOMENG_BETA_PASSCODE: crypto.randomUUID(), JOIN_RATE_LIMIT_MAX_ATTEMPTS: '1',
  }));
  t.after(() => server.close());
  const tryLogin = () => jsonRequest(server.baseUrl, 'POST', '/api/v1/auth/local', {
    body: { nickname: '小队员' },
  });
  assert.equal((await tryLogin()).status, 401);
  const limited = await tryLogin();
  assert.equal(limited.status, 429);
  assert.ok(limited.headers.get('Retry-After'));
});

test('HTTP configured social sign-in supersedes beta admission', async t => {
  const betaCode = crypto.randomUUID();
  const server = await startTestServer(loadConfig({
    ...productionSettings(), TUOMENG_BETA_PASSCODE: betaCode,
    PUBLIC_BASE_URL: 'https://voice.example.com',
    QQ_APP_ID: 'mock-app', QQ_APP_SECRET: crypto.randomUUID(),
  }));
  t.after(() => server.close());
  const options = await jsonRequest(server.baseUrl, 'GET', '/api/v1/auth/options');
  assert.deepEqual(options.body.providers, ['qq']);
  assert.equal(options.body.local, false);
  assert.equal(options.body.beta, undefined);
  const login = await jsonRequest(server.baseUrl, 'POST', '/api/v1/auth/local', {
    body: { nickname: '来客', betaCode },
  });
  assert.equal(login.status, 401);
});

for (const provider of ['qq', 'wechat'] as const) {
  test('HTTP ' + provider + ' mock: sign in, rename, create space and recover it after re-login', async t => {
    // Exercise the actual provider adapter but replace its network transport.
    // The only live HTTP requests in this test target the local harness.
    const prefix = provider.toUpperCase();
    const publicBaseUrl = 'https://voice.example.com';
    let exchanges = 0;
    const providers = configuredProviders({
      [prefix + '_APP_ID']: 'mock-app',
      [prefix + '_APP_SECRET']: crypto.randomUUID(),
    }, publicBaseUrl, async () => {
      exchanges++;
      return Response.json({ openid: 'mock-account', access_token: 'mock-reply' });
    });
    const server = await startTestServer({ providers, publicBaseUrl });
    t.after(() => server.close());
    const { baseUrl } = server;
    const options = await jsonRequest(baseUrl, 'GET', '/api/v1/auth/options');
    assert.equal(options.status, 200);
    assert.deepEqual(options.body.providers, [provider]);
    assert.equal(options.body.local, false);
    const login = async () => {
      const start = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/start', { body: { provider } });
      assert.equal(start.status, 200);
      const link = new URL(start.body.authorizationUrl);
      const state = link.searchParams.get('state');
      const route = '/api/v1/auth/callback/' + provider;
      assert.ok(state);
      assert.equal(link.searchParams.get('redirect_uri'), publicBaseUrl + route);
      const poll = () => jsonRequest(baseUrl, 'POST', '/api/v1/auth/poll', {
        body: { pollToken: start.body.pollToken },
      });
      const waiting = await poll();
      assert.equal(waiting.status, 202);
      assert.deepEqual(waiting.body, { pending: true });
      const params = new URLSearchParams({ state, code: crypto.randomUUID() });
      const callback = await fetch(baseUrl + route + '?' + params, { redirect: 'error' });
      assert.equal(callback.status, 200);
      assert.match(await callback.text(), /授权成功/);
      const ready = await poll();
      assert.equal(ready.status, 200);
      assert.ok(ready.body.user.id);
      assert.ok(ready.body.token);
      return { id: ready.body.user.id, headers: bearer(ready.body.token) };
    };
    const first = await login();
    const nickname = '周末见';
    const rename = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/profile', {
      headers: first.headers, body: { nickname },
    });
    assert.equal(rename.status, 200);
    const space = await jsonRequest(baseUrl, 'POST', '/api/v1/spaces', {
      headers: first.headers, body: { name: '下班开黑' },
    });
    assert.equal(space.status, 201);
    const logout = await jsonRequest(baseUrl, 'POST', '/api/v1/auth/logout', { headers: first.headers });
    assert.equal(logout.status, 200);
    const second = await login();
    assert.equal(exchanges, 2);
    assert.equal(second.id, first.id);
    const restored = await jsonRequest(baseUrl, 'GET', '/api/v1/spaces', { headers: second.headers });
    assert.equal(restored.status, 200);
    assert.deepEqual(restored.body, { user: { id: first.id, nickname }, spaces: [space.body] });
  });
}

test('production mode refuses empty, short, or dev-default secrets', () => {
  const devOnlyKey = DEV_LIVEKIT_API_KEY;
  const devOnlyLivekitSecret = DEV_LIVEKIT_API_SECRET;
  const devOnlySessionSecret = DEV_SESSION_SIGNING_SECRET;

  assert.throws(() => loadConfig({}), ConfigError);
  assert.throws(
    () =>
      loadConfig({
        TUOMENG_ALLOW_DEV_DEFAULTS: 'false',
        LIVEKIT_API_KEY: devOnlyKey,
        LIVEKIT_API_SECRET: devOnlyLivekitSecret,
        SESSION_SIGNING_SECRET: devOnlySessionSecret,
      }),
    ConfigError,
  );
  assert.throws(
    () =>
      loadConfig({
        LIVEKIT_API_KEY: 'prod-key-id',
        LIVEKIT_API_SECRET: 'too-short',
        SESSION_SIGNING_SECRET: 'a'.repeat(40),
      }),
    ConfigError,
  );

  const prodConfig = loadConfig({
    LIVEKIT_API_KEY: 'prod_livekit_key_01',
    LIVEKIT_API_SECRET: 'k'.repeat(40),
    SESSION_SIGNING_SECRET: 's'.repeat(40),
  });
  assert.equal(prodConfig.devMode, false);
  assert.equal(prodConfig.maxMembersPerRoom, 20);
  assert.equal(prodConfig.livekitPublicUrl, 'auto');
});

test('healthz, private room-list denial, create secret, and auto livekitUrl resolution', async () => {
  const harness = await startTestServer({
    roomCreateSecret: 'squad-secret-42',
    trustProxy: true,
    publicBaseUrl: 'https://voice.example.com',
    livekitPublicUrl: 'auto',
    livekitPublicPort: 7880,
  });
  try {
    const health = await jsonRequest(harness.baseUrl, 'GET', '/healthz');
    assert.equal(health.status, 200);
    assert.equal(health.body.ok, true);
    assert.equal(health.body.service, 'tuomeng-server');
    assert.equal(health.body.livekitReady, true);
    assert.equal(health.body.devMode, true);
    assert.equal(health.body.metrics.maxMembersPerRoomLimit, 20);

    // Public room list MUST NOT exist
    const listRooms = await jsonRequest(harness.baseUrl, 'GET', '/api/v1/rooms');
    assert.equal(listRooms.status, 404);

    // Missing create secret -> 403 CREATE_SECRET_REQUIRED
    const missingSecret = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '房主甲', clientId: 'client-host-1' },
    });
    assert.equal(missingSecret.status, 403);
    assert.equal(missingSecret.body.error.code, 'CREATE_SECRET_REQUIRED');

    // Valid secret + forwarded HTTPS -> wss:// auto URL
    const created = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      headers: {
        'X-Create-Secret': 'squad-secret-42',
        'X-Forwarded-Proto': 'https',
        'X-Forwarded-Host': 'different.example.com',
      },
      body: { nickname: '房主甲', clientId: 'client-host-1', roomName: '周五开黑' },
    });
    assert.equal(created.status, 201);
    assert.match(created.body.roomId, /^rm_[a-f0-9]{16}$/);
    assert.match(created.body.inviteCode, /^TM-[A-Z2-9]{4}-[A-Z2-9]{4}$/);
    assert.equal(created.body.role, 'host');
    assert.equal(created.body.livekitUrl, 'wss://voice.example.com:7880');
    assert.equal(
      created.body.inviteLink,
      `tuomeng://join?server=${encodeURIComponent('https://voice.example.com')}&code=${encodeURIComponent(created.body.inviteCode)}`,
    );

    // Configured public address stays canonical without forwarded headers.
    const createdLocal = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      headers: { 'X-Create-Secret': 'squad-secret-42' },
      body: { nickname: '房主乙', clientId: 'client-host-2' },
    });
    assert.equal(createdLocal.status, 201);
    assert.equal(createdLocal.body.roomName, '托梦小队');
    assert.equal(createdLocal.body.livekitUrl, 'wss://voice.example.com:7880');
  } finally {
    await harness.close();
  }
});

test('full room lifecycle: join, lock, rotate, revoke, host mute, renew, kick, handover, cleanup & metrics', async () => {
  const harness = await startTestServer({ maxMembersPerRoom: 3 });
  const verifier = new TokenVerifier(
    harness.app.config.livekitApiKey,
    harness.app.config.livekitApiSecret,
  );

  try {
    // 1. Host creates room
    const hostCreate = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '张三', clientId: 'cid-host', roomName: '开黑一队' },
    });
    assert.equal(hostCreate.status, 201);
    const roomId = hostCreate.body.roomId as string;
    const initialCode = hostCreate.body.inviteCode as string;
    const hostToken = hostCreate.body.sessionToken as string;
    const hostParticipantId = hostCreate.body.participantId as string;

    // 2. Member A joins (non-host must not receive inviteCode/inviteLink)
    const memberA = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: initialCode.toLowerCase(), nickname: '李四', clientId: 'cid-a' },
    });
    assert.equal(memberA.status, 200);
    assert.equal(memberA.body.role, 'member');
    assert.equal(memberA.body.inviteCode, undefined);
    assert.equal(memberA.body.inviteLink, undefined);
    const memberAToken = memberA.body.sessionToken as string;
    const memberAId = memberA.body.participantId as string;

    // 3. Non-host cannot execute host controls
    const nonHostLock = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/lock`, {
      headers: { Authorization: `Bearer ${memberAToken}` },
      body: { locked: true },
    });
    assert.equal(nonHostLock.status, 403);
    assert.equal(nonHostLock.body.error.code, 'FORBIDDEN_HOST_ONLY');

    // 4. Host locks room -> new member blocked, existing host & member reconnect allowed
    const locked = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/lock`, {
      headers: { Authorization: `Bearer ${hostToken}` },
      body: { locked: true },
    });
    assert.equal(locked.status, 200);
    assert.equal(locked.body.isLocked, true);

    const blockedJoin = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: initialCode, nickname: '王五', clientId: 'cid-b' },
    });
    assert.equal(blockedJoin.status, 403);
    assert.equal(blockedJoin.body.error.code, 'ROOM_LOCKED');

    const hostReconnect = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: initialCode, nickname: '张三重连', clientId: 'cid-host' },
    });
    assert.equal(hostReconnect.status, 200);
    assert.equal(hostReconnect.body.role, 'host');
    assert.equal(hostReconnect.body.participantId, hostParticipantId);
    assert.equal(hostReconnect.body.inviteCode, initialCode);

    // Unlock room so member B & C can test rotate/revoke/capacity
    await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/lock`, {
      headers: { Authorization: `Bearer ${hostToken}` },
      body: { locked: false },
    });

    // 5. Invite rotate invalidates old code immediately
    const rotated = await jsonRequest(
      harness.baseUrl,
      'POST',
      `/api/v1/rooms/${roomId}/invite/rotate`,
      { headers: { Authorization: `Bearer ${hostToken}` } },
    );
    assert.equal(rotated.status, 200);
    const rotatedCode = rotated.body.inviteCode as string;
    assert.notEqual(rotatedCode, initialCode);

    const oldCodeJoin = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: initialCode, nickname: '王五', clientId: 'cid-b' },
    });
    assert.equal(oldCodeJoin.status, 404);
    assert.equal(oldCodeJoin.body.error.code, 'INVITE_INVALID_OR_REVOKED');

    // Member B joins with new code (room now has 3/3 members)
    const memberB = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: rotatedCode, nickname: '王五', clientId: 'cid-b' },
    });
    assert.equal(memberB.status, 200);
    const memberBToken = memberB.body.sessionToken as string;
    const memberBId = memberB.body.participantId as string;

    // 4th member rejected with ROOM_FULL
    const fullJoin = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: rotatedCode, nickname: '赵六', clientId: 'cid-c' },
    });
    assert.equal(fullJoin.status, 409);
    assert.equal(fullJoin.body.error.code, 'ROOM_FULL');

    // 6. Invite revoke blocks new joins, does NOT affect existing members
    const revoked = await jsonRequest(
      harness.baseUrl,
      'POST',
      `/api/v1/rooms/${roomId}/invite/revoke`,
      { headers: { Authorization: `Bearer ${hostToken}` } },
    );
    assert.equal(revoked.status, 200);
    assert.equal(revoked.body.inviteActive, false);

    const joinAfterRevoke = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: rotatedCode, nickname: '赵六', clientId: 'cid-c' },
    });
    assert.equal(joinAfterRevoke.status, 404);
    assert.equal(joinAfterRevoke.body.error.code, 'INVITE_INVALID_OR_REVOKED');

    const stateAfterRevoke = await jsonRequest(
      harness.baseUrl,
      'GET',
      `/api/v1/rooms/${roomId}/state`,
      { headers: { Authorization: `Bearer ${memberAToken}` } },
    );
    assert.equal(stateAfterRevoke.status, 200);
    assert.equal(stateAfterRevoke.body.inviteActive, false);
    assert.equal(stateAfterRevoke.body.inviteCode, null);
    assert.equal(stateAfterRevoke.body.members.length, 3);

    // 7. Host hard-mutes member A -> LiveKit called & renewed livekitToken enforces canPublish=false
    const mutedRes = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/mute`, {
      headers: { Authorization: `Bearer ${hostToken}` },
      body: { targetParticipantId: memberAId, muted: true },
    });
    assert.equal(mutedRes.status, 200);
    assert.equal(mutedRes.body.isHostMuted, true);
    assert.ok(
      harness.fakeLiveKit.calls.some(
        (c) =>
          c.action === 'setParticipantHostMuted' &&
          c.roomId === roomId &&
          c.participantId === memberAId &&
          c.muted === true,
      ),
    );

    const renewedMuted = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/sessions/renew', {
      headers: { Authorization: `Bearer ${memberAToken}` },
    });
    assert.equal(renewedMuted.status, 200);
    assert.equal(renewedMuted.body.isHostMuted, true);
    const mutedClaims = await verifier.verify(renewedMuted.body.livekitToken as string);
    assert.equal(mutedClaims.video?.canPublish, false);
    assert.equal(mutedClaims.video?.canSubscribe, true);
    assert.equal(mutedClaims.video?.roomRecord, false);

    // Unmute member A -> renewed livekitToken restores canPublish=true
    const unmutedRes = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/mute`, {
      headers: { Authorization: `Bearer ${hostToken}` },
      body: { targetParticipantId: memberAId, muted: false },
    });
    assert.equal(unmutedRes.status, 200);
    assert.equal(unmutedRes.body.isHostMuted, false);
    const renewedUnmuted = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/sessions/renew', {
      headers: { Authorization: `Bearer ${memberAToken}` },
    });
    const unmutedClaims = await verifier.verify(renewedUnmuted.body.livekitToken as string);
    assert.equal(unmutedClaims.video?.canPublish, true);

    // 8. Re-issue invite so we can verify kicked member cannot rejoin
    const reRotated = await jsonRequest(
      harness.baseUrl,
      'POST',
      `/api/v1/rooms/${roomId}/invite/rotate`,
      { headers: { Authorization: `Bearer ${hostToken}` } },
    );
    const activeCode = reRotated.body.inviteCode as string;

    // Host kicks member B
    const kicked = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/kick`, {
      headers: { Authorization: `Bearer ${hostToken}` },
      body: { targetParticipantId: memberBId },
    });
    assert.equal(kicked.status, 200);
    assert.ok(
      harness.fakeLiveKit.calls.some(
        (c) => c.action === 'removeParticipant' && c.roomId === roomId && c.participantId === memberBId,
      ),
    );

    const kickedRenew = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/sessions/renew', {
      headers: { Authorization: `Bearer ${memberBToken}` },
    });
    assert.equal(kickedRenew.status, 403);
    assert.equal(kickedRenew.body.error.code, 'PARTICIPANT_KICKED');

    const kickedRejoin = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: activeCode, nickname: '王五想回房', clientId: 'cid-b' },
    });
    assert.equal(kickedRejoin.status, 403);
    assert.equal(kickedRejoin.body.error.code, 'PARTICIPANT_KICKED');

    // 9. Host leaves -> earliest remaining member (member A) becomes host automatically
    const hostLeave = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/leave`, {
      headers: { Authorization: `Bearer ${hostToken}` },
    });
    assert.equal(hostLeave.status, 200);

    const memberAState = await jsonRequest(
      harness.baseUrl,
      'GET',
      `/api/v1/rooms/${roomId}/state`,
      { headers: { Authorization: `Bearer ${memberAToken}` } },
    );
    assert.equal(memberAState.status, 200);
    assert.equal(memberAState.body.members.length, 1);
    assert.equal(memberAState.body.members[0].role, 'host');
    assert.equal(memberAState.body.inviteCode, activeCode);

    // Promoted member A can now lock the room
    const promotedLock = await jsonRequest(
      harness.baseUrl,
      'POST',
      `/api/v1/rooms/${roomId}/lock`,
      {
        headers: { Authorization: `Bearer ${memberAToken}` },
        body: { locked: true },
      },
    );
    assert.equal(promotedLock.status, 200);
    assert.equal(promotedLock.body.isLocked, true);

    // 10. Verify anonymous metrics distinguish totalKnownUsers (3) vs concurrentOnline (1) vs peak (3)
    const metricsBeforeEmpty = harness.app.roomService.getMetricsSnapshot();
    assert.equal(metricsBeforeEmpty.totalKnownUsers, 3);
    assert.equal(metricsBeforeEmpty.concurrentOnlineMembers, 1);
    assert.equal(metricsBeforeEmpty.activeRooms, 1);
    assert.equal(metricsBeforeEmpty.peakMembersInRoom, 3);
    assert.equal(metricsBeforeEmpty.maxMembersPerRoomLimit, 3);

    // 11. Last member leaves -> room auto-cleaned up and LiveKit deleteRoom called
    const lastLeave = await jsonRequest(harness.baseUrl, 'POST', `/api/v1/rooms/${roomId}/leave`, {
      headers: { Authorization: `Bearer ${memberAToken}` },
    });
    assert.equal(lastLeave.status, 200);
    assert.ok(harness.fakeLiveKit.calls.some((c) => c.action === 'deleteRoom' && c.roomId === roomId));

    const goneState = await jsonRequest(
      harness.baseUrl,
      'GET',
      `/api/v1/rooms/${roomId}/state`,
      { headers: { Authorization: `Bearer ${memberAToken}` } },
    );
    assert.equal(goneState.status, 404);
    assert.equal(goneState.body.error.code, 'ROOM_NOT_FOUND');

    const metricsAfterEmpty = harness.app.roomService.getMetricsSnapshot();
    assert.equal(metricsAfterEmpty.activeRooms, 0);
    assert.equal(metricsAfterEmpty.concurrentOnlineMembers, 0);
    assert.equal(metricsAfterEmpty.totalKnownUsers, 3);
  } finally {
    await harness.close();
  }
});

test('session token expiry, reconnect grace window, join rate limiting, and LiveKit outage handling', async () => {
  const harness = await startTestServer({
    sessionTtlSeconds: 60,
    sessionRenewGraceSeconds: 30,
    joinRateLimitWindowMs: 10_000,
    joinRateLimitMaxAttempts: 3,
  });

  try {
    const startMs = 1_750_000_000_000;
    harness.setNow(startMs);

    // LiveKit outage returns 503 LIVEKIT_UNAVAILABLE and leaves no leaked room
    harness.fakeLiveKit.failEnsureRoom = true;
    const failedCreate = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '测试', clientId: 'cid-outage' },
    });
    assert.equal(failedCreate.status, 503);
    assert.equal(failedCreate.body.error.code, 'LIVEKIT_UNAVAILABLE');
    assert.equal(failedCreate.body.error.retryable, true);
    assert.equal(harness.app.roomService.getMetricsSnapshot().activeRooms, 0);

    harness.fakeLiveKit.failEnsureRoom = false;
    const created = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '房主', clientId: 'cid-1' },
    });
    assert.equal(created.status, 201);
    const roomId = created.body.roomId as string;
    const token = created.body.sessionToken as string;

    // Move clock to +70s (past 60s TTL, within 30s renew grace window)
    harness.setNow(startMs + 70_000);
    const expiredState = await jsonRequest(harness.baseUrl, 'GET', `/api/v1/rooms/${roomId}/state`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(expiredState.status, 401);
    assert.equal(expiredState.body.error.code, 'UNAUTHORIZED');

    const graceRenew = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/sessions/renew', {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(graceRenew.status, 200);

    // Move clock past grace window (+100s on original token -> rejected)
    harness.setNow(startMs + 100_000);
    const pastGraceRenew = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/sessions/renew', {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(pastGraceRenew.status, 401);
    assert.equal(pastGraceRenew.body.error.code, 'UNAUTHORIZED');

    // Join rate limit: 3 bad attempts return 404, 4th returns 429 RATE_LIMITED
    for (let i = 0; i < 3; i += 1) {
      const attempt = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
        body: { inviteCode: 'TM-ZZZZ-ZZZZ', nickname: '猜测者', clientId: `cid-brute-${i}` },
      });
      assert.equal(attempt.status, 404);
    }
    const throttled = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: 'TM-ZZZZ-ZZZZ', nickname: '猜测者', clientId: 'cid-brute-4' },
    });
    assert.equal(throttled.status, 429);
    assert.equal(throttled.body.error.code, 'RATE_LIMITED');
    assert.equal(throttled.body.error.retryable, true);
    assert.ok(Number(throttled.headers.get('retry-after')) >= 1);

    // Advance past rate-limit window -> allowed again
    harness.setNow(startMs + 115_000);
    const recovered = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: created.body.inviteCode, nickname: '正常成员', clientId: 'cid-ok' },
    });
    assert.equal(recovered.status, 200);
  } finally {
    await harness.close();
  }
});

test('updates manifest returns exact signed bytes, handles 404, streams downloads, and blocks path traversal', async () => {
  const tempDir = await fsp.mkdtemp(path.join(os.tmpdir(), 'tuomeng-updates-test-'));
  const harness = await startTestServer({ updatesDir: tempDir });

  try {
    // Missing manifest -> 404 JSON envelope
    const missingManifest = await jsonRequest(
      harness.baseUrl,
      'GET',
      '/api/v1/updates/manifest?channel=test',
    );
    assert.equal(missingManifest.status, 404);
    assert.equal(missingManifest.body.error.code, 'UPDATE_NOT_FOUND');

    // Invalid channel -> 400 INVALID_INPUT
    const badChannel = await jsonRequest(
      harness.baseUrl,
      'GET',
      '/api/v1/updates/manifest?channel=../../etc',
    );
    assert.equal(badChannel.status, 400);
    assert.equal(badChannel.body.error.code, 'INVALID_INPUT');

    // Prepare signed manifest + installer fixture in <tempDir>/test/
    const testChannelDir = path.join(tempDir, 'test');
    await fsp.mkdir(testChannelDir, { recursive: true });
    const installerBytes = Buffer.from('TUOMENG-INSTALLER-PAYLOAD-0.1.1');
    const installerName = 'TuoMeng-0.1.1-windows-x64-setup.exe';
    await fsp.writeFile(path.join(testChannelDir, installerName), installerBytes);
    await fsp.writeFile(path.join(tempDir, 'secret-outside.txt'), 'TOP-SECRET-OUTSIDE-CHANNEL');

    const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
    const fileSha256 = crypto.createHash('sha256').update(installerBytes).digest('hex');
    const fileSig = crypto.sign(null, installerBytes, privateKey).toString('base64');

    const manifestObj = {
      schemaVersion: 1,
      channel: 'test',
      generatedAt: '2026-12-30T08:00:00.000Z',
      platforms: {
        'windows-x64': {
          version: '0.1.1',
          buildNumber: 2,
          minSupportedBuild: 1,
          mandatory: false,
          notes: '测试版本更新',
          url: `/api/v1/updates/downloads/test/${installerName}`,
          sha256: fileSha256,
          sizeBytes: installerBytes.length,
          fileSignatureEd25519: fileSig,
          installerType: 'inno-setup',
        },
      },
    };
    const manifestBytes = Buffer.from(JSON.stringify(manifestObj, null, 2), 'utf8');
    const manifestSig = crypto.sign(null, manifestBytes, privateKey).toString('base64');
    await fsp.writeFile(path.join(testChannelDir, 'manifest.json'), manifestBytes);
    await fsp.writeFile(path.join(testChannelDir, 'manifest.sig'), `${manifestSig}\n`, 'utf8');

    // Fetch manifest with platform/arch -> exact raw bytes preserved & Ed25519 signature valid
    const manifestRes = await fetch(
      `${harness.baseUrl}/api/v1/updates/manifest?channel=test&platform=windows&arch=x64`,
    );
    assert.equal(manifestRes.status, 200);
    assert.equal(manifestRes.headers.get('x-tuomeng-manifest-signature'), manifestSig);
    assert.equal(manifestRes.headers.get('x-tuomeng-platform'), 'windows-x64');
    const receivedBytes = Buffer.from(await manifestRes.arrayBuffer());
    assert.deepEqual(receivedBytes, manifestBytes);
    const verified = crypto.verify(
      null,
      receivedBytes,
      publicKey,
      Buffer.from(manifestSig, 'base64'),
    );
    assert.equal(verified, true);

    // Download valid artifact -> streams exact bytes & Content-Length
    const dlRes = await fetch(
      `${harness.baseUrl}/api/v1/updates/downloads/test/${installerName}`,
    );
    assert.equal(dlRes.status, 200);
    assert.equal(dlRes.headers.get('content-length'), String(installerBytes.length));
    const downloadedBytes = Buffer.from(await dlRes.arrayBuffer());
    assert.deepEqual(downloadedBytes, installerBytes);

    // HEAD request works with Content-Length
    const headRes = await fetch(
      `${harness.baseUrl}/api/v1/updates/downloads/test/${installerName}`,
      { method: 'HEAD' },
    );
    assert.equal(headRes.status, 200);
    assert.equal(headRes.headers.get('content-length'), String(installerBytes.length));

    // Path traversal attempts MUST all fail cleanly
    const traversalPaths = [
      '/api/v1/updates/downloads/test/..%2Fsecret-outside.txt',
      '/api/v1/updates/downloads/test/%2e%2e%2fsecret-outside.txt',
      '/api/v1/updates/downloads/test/..',
      '/api/v1/updates/downloads/test/bad..name.exe',
      '/api/v1/updates/downloads/test/sub%5Cfile.exe',
      '/api/v1/updates/downloads/invalid/TuoMeng.exe',
    ];
    for (const attackPath of traversalPaths) {
      const res = await fetch(`${harness.baseUrl}${attackPath}`);
      assert.equal(res.status, 400, `expected 400 for ${attackPath}, got ${res.status}`);
      const json = (await res.json()) as Record<string, any>;
      assert.equal(json.error.code, 'INVALID_INPUT');
    }

    // Missing valid filename -> 404 JSON envelope
    const missingDl = await jsonRequest(
      harness.baseUrl,
      'GET',
      '/api/v1/updates/downloads/test/nonexistent-0.9.9.exe',
    );
    assert.equal(missingDl.status, 404);
    assert.equal(missingDl.body.error.code, 'UPDATE_FILE_NOT_FOUND');
  } finally {
    await harness.close();
    await fsp.rm(tempDir, { recursive: true, force: true });
  }
});

test('security edge cases: cross-room token isolation, tampered JWT, explicit livekitUrl, input validation, and healthz livekitReady=false', async () => {
  const harness = await startTestServer({
    livekitPublicUrl: 'wss://rtc.example.com',
  });

  try {
    // livekitReady reflects gateway health
    harness.fakeLiveKit.ready = false;
    const unhealthyLk = await jsonRequest(harness.baseUrl, 'GET', '/healthz');
    assert.equal(unhealthyLk.status, 200);
    assert.equal(unhealthyLk.body.ok, true);
    assert.equal(unhealthyLk.body.livekitReady, false);
    harness.fakeLiveKit.ready = true;

    // Input validation checks
    const badNick = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '   ', clientId: 'cid-valid' },
    });
    assert.equal(badNick.status, 400);
    assert.equal(badNick.body.error.code, 'INVALID_INPUT');

    const longNick = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '一二三四五六七八九十一二三四五六七八九十一二三四五', clientId: 'cid-valid' },
    });
    assert.equal(longNick.status, 400);
    assert.equal(longNick.body.error.code, 'INVALID_INPUT');

    const badClientId = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '合法昵称', clientId: 'bad client id!' },
    });
    assert.equal(badClientId.status, 400);
    assert.equal(badClientId.body.error.code, 'INVALID_INPUT');

    // Create two separate rooms -> explicit livekitPublicUrl returned verbatim
    const roomA = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '房主A', clientId: 'cid-room-a' },
    });
    const roomB = await jsonRequest(harness.baseUrl, 'POST', '/api/v1/rooms', {
      body: { nickname: '房主B', clientId: 'cid-room-b' },
    });
    assert.equal(roomA.status, 201);
    assert.equal(roomB.status, 201);
    assert.equal(roomA.body.livekitUrl, 'wss://rtc.example.com');

    // Cross-room token isolation: token for roomA cannot access roomB
    const crossState = await jsonRequest(
      harness.baseUrl,
      'GET',
      `/api/v1/rooms/${roomB.body.roomId}/state`,
      { headers: { Authorization: `Bearer ${roomA.body.sessionToken}` } },
    );
    assert.equal(crossState.status, 401);
    assert.equal(crossState.body.error.code, 'UNAUTHORIZED');

    // Host cannot kick themselves
    const selfKick = await jsonRequest(
      harness.baseUrl,
      'POST',
      `/api/v1/rooms/${roomA.body.roomId}/kick`,
      {
        headers: { Authorization: `Bearer ${roomA.body.sessionToken}` },
        body: { targetParticipantId: roomA.body.participantId },
      },
    );
    assert.equal(selfKick.status, 400);
    assert.equal(selfKick.body.error.code, 'INVALID_INPUT');

    // Tampered JWT and alg=none JWT rejected
    const parts = (roomA.body.sessionToken as string).split('.');
    const algNoneHeader = Buffer.from(JSON.stringify({ alg: 'none', typ: 'JWT' })).toString('base64url');
    const forgedNone = `${algNoneHeader}.${parts[1]}.${parts[2]}`;
    const forgedRes = await jsonRequest(
      harness.baseUrl,
      'GET',
      `/api/v1/rooms/${roomA.body.roomId}/state`,
      { headers: { Authorization: `Bearer ${forgedNone}` } },
    );
    assert.equal(forgedRes.status, 401);
    assert.equal(forgedRes.body.error.code, 'UNAUTHORIZED');
  } finally {
    await harness.close();
  }
});

test('monitor operator is independent of owners and admins, one time code and read-only worker survive a restart',async t=>{
  const dir=await fsp.mkdtemp(path.join(os.tmpdir(),'tm-monitor-'));
  const identityDb=path.join(dir,'test.sqlite');
  let server=await startTestServer({identityDb});
  t.after(async()=>{await server.close();await fsp.rm(dir,{recursive:true,force:true,maxRetries:4});});
  const post=(route:string,token?:string,body:object={})=>
    jsonRequest(server.baseUrl,'POST','/api/v1/'+route,{headers:token?bearer(token):{},body});
  const get=(route:string,token:string)=>
    jsonRequest(server.baseUrl,'GET','/api/v1/'+route,{headers:bearer(token)});
  const page=await fetch(server.baseUrl+'/api/v1/monitor');
  assert.equal(page.status,200);
  const nonce=page.headers.get('content-security-policy')?.match(/script-src 'nonce-([^']+)/)?.[1];
  assert.ok(nonce);
  const html=await page.text();
  assert.ok(html.includes('<script nonce="'+nonce+'">')&&html.includes('<style nonce="'+nonce+'">'));
  const actor=(await post('auth/local',undefined,{nickname:'监控员'})).body;
  const owner=(await post('auth/local',undefined,{nickname:'房主'})).body;
  const space=(await post('spaces',owner.token,{name:'private-test-name'})).body;
  const db=new DatabaseSync(monitorFile(identityDb));
  new MonitorAccess(db).configure(actor.user.id);
  db.close();
  assert.equal((await get('spaces',owner.token)).body.monitor,undefined);
  assert.equal((await get('spaces',actor.token)).body.monitor,true);
  assert.equal((await post('monitor/code',owner.token)).status,403);
  assert.equal((await get('monitor/data',actor.token)).status,401);
  const input={device:'0123456789abcdef',version:'0.3.9',platform:'windows',
    events:[{at:Date.now(),kind:'voice.gap',level:'warn',id:'01234567_a',data:{durationMs:9635,token:'secret-marker',body:'private-text'}}]};
  assert.equal((await post('diagnostics',undefined,input)).status,401);
  assert.equal((await post('diagnostics',owner.token,input)).body.accepted,1);
  assert.equal((await post('diagnostics',owner.token,input)).body.accepted,0);
  const call=(await post('spaces/'+space.id+'/voice',owner.token,{})).body;
  assert.ok(call.sessionToken);
  const code=(await post('monitor/code',actor.token)).body;
  const token=(await post('monitor/session',undefined,code)).body.token;
  assert.ok(token);
  assert.equal((await post('monitor/session',undefined,code)).status,401);
  const data=(await get('monitor/data',token)).body;
  assert.equal(data.devices.length,1);
  assert.equal(data.devices[0].device,'01234567');
  assert.equal(data.incidents[0].data.durationMs,9635);
  assert.equal(data.current.mediaOk,true);
  for(const privateValue of [owner.user.id,actor.user.id,'secret-marker','private-test-name','private-text',call.roomId,call.participantId])
    assert.ok(!JSON.stringify(data).includes(privateValue));
  assert.equal((await post('monitor/logout',token)).status,200);
  assert.equal((await get('monitor/data',token)).status,401);
  await server.close();
  server=await startTestServer({identityDb});
  assert.equal((await get('spaces',actor.token)).body.monitor,true);
  assert.equal((await get('rooms/'+call.roomId+'/state',call.sessionToken)).status,200);
  assert.equal((await post('sessions/renew',call.sessionToken)).body.participantId,call.participantId);
});
