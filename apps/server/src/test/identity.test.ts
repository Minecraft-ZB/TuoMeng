import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import test, { type TestContext } from 'node:test';
import { IdentityService } from '../identity-service.js';
import type { SocialProvider } from '../social-provider.js';

function mockProvider(name: SocialProvider['name']): SocialProvider {
  return {
    name,
    authorizationUrl: (state) => 'https://example.com/login?state=' + state,
    exchange: async () => ({ subject: 'test-subject-only' }),
  };
}

function fixture(t: TestContext) {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const qq = mockProvider('qq');
  const providers = [qq, mockProvider('wechat')];
  let now = Date.now();
  const createService = () => new IdentityService(db, providers, () => now);
  const service = createService();
  const start = (name = 'qq') => {
    const { authorizationUrl, pollToken } = service.start(name);
    const state = new URL(authorizationUrl).searchParams.get('state');
    assert.ok(state);
    assert.ok(!authorizationUrl.includes(pollToken));
    return { state, pollToken };
  };
  const login = async (name = 'qq') => {
    const { state, pollToken } = start(name);
    await service.complete(name, state, 'test-code');
    const result = service.poll(pollToken);
    assert.ok(result);
    return result;
  };
  return { db, qq, service, createService, start, login, advance(ms: number) { now += ms; } };
}

test('callback and app poll are separate, provider-specific and consumed once', async (t) => {
  const { service, start, qq } = fixture(t);
  let exchanges = 0;
  qq.exchange = async () => {
    exchanges += 1;
    return { subject: 'provider-id', nickname: ' 星星 ' };
  };
  assert.throws(() => service.start('unknown'), { code: 'INVALID_INPUT' });
  const { state, pollToken } = start();
  assert.equal(service.poll(pollToken), null);
  assert.throws(() => service.poll(state), { code: 'UNAUTHORIZED' });
  await assert.rejects(service.complete('wechat', state, 'test-code'), { code: 'UNAUTHORIZED' });
  const finishing = service.complete('qq', state, 'test-code');
  const replay = service.complete('qq', state, 'test-code');
  await finishing;
  await assert.rejects(replay, { code: 'UNAUTHORIZED' });
  assert.equal(exchanges, 1);
  const first = service.poll(pollToken);
  assert.equal(first?.user.nickname, '星星');
  assert.throws(() => service.poll(pollToken), { code: 'UNAUTHORIZED' });
});

test('re-login retains the chosen nickname, distinct providers stay separate and logout affects this device', async (t) => {
  const { db, service, createService, login, advance } = fixture(t);
  const first = await login();
  assert.match(first.user.nickname, /^梦友\d{4}$/);
  const renamed = service.rename(first.user.id, '  清风  ');
  assert.equal(renamed.nickname, '清风');
  assert.deepEqual(service.authenticate(first.token), renamed);
  assert.throws(() => service.rename(first.user.id, '  '), { code: 'INVALID_INPUT' });
  assert.throws(() => service.rename('absent', '星星'), { code: 'UNAUTHORIZED' });
  const second = await login();
  const other = await login('wechat');
  assert.deepEqual(second.user, renamed);
  assert.notEqual(second.token, first.token);
  assert.notEqual(other.user.id, first.user.id);
  const records = JSON.stringify([
    db.prepare('SELECT * FROM identity_users').all(),
    db.prepare('SELECT * FROM identity_sessions').all(),
  ]);
  assert.ok(!records.includes('test-subject-only'));
  assert.ok(!records.includes(first.token));
  const restarted = createService();
  assert.deepEqual(restarted.authenticate(first.token), renamed);
  restarted.logout(first.token);
  assert.throws(() => service.authenticate(first.token), { code: 'UNAUTHORIZED' });
  assert.deepEqual(service.authenticate(second.token), renamed);
  advance(30 * 24 * 60 * 60 * 1000);
  assert.throws(() => restarted.authenticate(second.token), { code: 'UNAUTHORIZED' });
});

test('development nicknames are display names, never identifiers', async (t) => {
  const { service } = fixture(t);
  const one = service.local('开黑队友');
  const two = service.local('开黑队友');
  assert.notEqual(one.user.id, two.user.id);
  for (const bad of [null, 1, ' ', '昵称\n昵称', '梦'.repeat(25)]) {
    assert.throws(() => service.local(bad), { code: 'INVALID_INPUT' });
    assert.throws(() => service.rename(one.user.id, bad), { code: 'INVALID_INPUT' });
  }
});

test('cancellation, callback errors and timeouts do not create a session or disclose provider errors', async (t) => {
  const { db, service, start, qq, advance } = fixture(t);
  const a = start();
  service.cancel('qq', a.state);
  await assert.rejects(service.complete('qq', a.state, 'test-code'));
  assert.throws(() => service.poll(a.pollToken), { code: 'UNAUTHORIZED' });

  qq.exchange = async () => { throw new Error('private provider error'); };
  const b = start();
  await assert.rejects(service.complete('qq', b.state, 'test-code'), { message: '授权未完成，请重新登录' });
  assert.throws(() => service.poll(b.pollToken), { code: 'UNAUTHORIZED' });

  const c = start();
  qq.exchange = async () => {
    advance(300_000);
    return { subject: 'delayed' };
  };
  await assert.rejects(service.complete('qq', c.state, 'test-code'), { code: 'UNAUTHORIZED' });
  assert.throws(() => service.poll(c.pollToken), { code: 'UNAUTHORIZED' });

  const d = start('wechat');
  await service.complete('wechat', d.state, 'test-code');
  advance(300_000);
  assert.throws(() => service.poll(d.pollToken), { code: 'UNAUTHORIZED' });
  assert.equal(db.prepare('SELECT count(*) AS n FROM identity_sessions').get()?.n, 0);
});

test('device renewal survives session cleanup, restarts and account rename; logout is per device', async t => {
  const { service, createService, db, advance, login } = fixture(t);
  const first = service.local('房主');
  const { deviceKey } = service.remember(first.token);
  const { recoveryCode } = service.rotateRecovery(first.token);
  const second = service.recover(recoveryCode.toLowerCase());
  assert.throws(()=>service.recover(recoveryCode));
  const alternate = service.remember(second.token);
  assert.deepEqual(second.user, first.user);
  const user = service.rename(first.user.id, '新名');
  const social = await login();
  assert.throws(() => service.remember(social.token));
  assert.throws(() => service.rotateRecovery(social.token));
  assert.throws(() => service.authenticate(deviceKey));
  assert.throws(() => service.renew(first.token));
  assert.throws(() => service.recover('新名'));
  const backup = JSON.stringify([
    db.prepare('SELECT * FROM identity_devices').all(),
    db.prepare('SELECT * FROM identity_recovery').all(),
  ]);
  assert.ok(!backup.includes(deviceKey) && !backup.includes(recoveryCode.replace(/-/g, '').slice(3)));
  advance(400 * 86400000);
  assert.notEqual(service.local('新名').user.id, user.id);
  assert.throws(() => service.authenticate(first.token));
  assert.throws(() => service.remember(first.token));
  const restarted = createService();
  const renewed = restarted.renew(deviceKey);
  assert.deepEqual(restarted.authenticate(renewed.token), user);
  const replacement = restarted.rotateRecovery(renewed.token);
  assert.throws(() => restarted.recover(recoveryCode));
  assert.deepEqual(restarted.recover(replacement.recoveryCode).user, user);
  restarted.logout(renewed.token);
  assert.throws(() => restarted.renew(deviceKey));
  assert.throws(() => restarted.authenticate(renewed.token));
  assert.deepEqual(restarted.renew(alternate.deviceKey).user, user);
  advance(31 * 86400000);
  restarted.logout(alternate.deviceKey);
  assert.throws(() => restarted.renew(alternate.deviceKey));
});

test('expired attempts release capacity', (t) => {
  const { service, start, advance } = fixture(t);
  const first = start();
  for (let i = 1; i < 256; i += 1) start();
  assert.throws(() => start(), { code: 'RATE_LIMITED' });
  advance(300_000);
  start();
  assert.throws(() => service.poll(first.pollToken), { code: 'UNAUTHORIZED' });
});
test('revocation rejects remembered keys, consumes recovery and keeps this device',t=>{
  const db=new DatabaseSync(':memory:'); t.after(()=>db.close());
  const auth=new IdentityService(db,[]);
  const first=auth.local('电脑');
  const second=auth.recover(auth.rotateRecovery(first.token).recoveryCode);
  const key=auth.remember(second.token).deviceKey;
  const spare=auth.rotateRecovery(first.token).recoveryCode;
  assert.equal(auth.sessions(first.token).devices.length,2);
  assert.equal(typeof auth.sessions(first.token).recoveredAt,'number');
  assert.equal(auth.sessions(first.token,'others').devices.length,1);
  assert.throws(()=>auth.authenticate(second.token));
  assert.throws(()=>auth.renew(key));
  assert.throws(()=>auth.recover(spare));
  assert.equal(auth.authenticate(first.token).id,first.user.id);
});
