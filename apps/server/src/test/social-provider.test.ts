import assert from 'node:assert/strict';
import test from 'node:test';
import { AppError } from '../errors.js';
import { configuredProviders } from '../social-provider.js';

const base = 'https://voice.example.com/service/';
const qq = { QQ_APP_ID: 'mock-qq', QQ_APP_SECRET: 'mock-qq-only' };
const wechat = { WECHAT_APP_ID: 'mock-wx', WECHAT_APP_SECRET: 'mock-wx-only' };
const unused: typeof fetch = async () => {
  throw new Error('测试中禁止连接网络');
};

test('no third-party configuration is required for local development', () => {
  assert.deepEqual(configuredProviders({}, '', unused), []);
  assert.deepEqual(configuredProviders({ ...qq, ...wechat }, base, unused).map(p => p.name), ['qq', 'wechat']);
  for (const env of [
    { QQ_APP_ID: qq.QQ_APP_ID },
    { QQ_APP_SECRET: qq.QQ_APP_SECRET },
    { ...qq, WECHAT_APP_ID: wechat.WECHAT_APP_ID },
    { WECHAT_APP_SECRET: wechat.WECHAT_APP_SECRET },
  ]) {
    assert.throws(() => configuredProviders(env, base, unused), (err: Error) => {
      assert.match(err.message, /APP_ID.*APP_SECRET/);
      assert.doesNotMatch(err.message, /mock-/);
      return true;
    });
  }
});

test('social login needs a fixed HTTPS callback without credentials, local destinations or query data', () => {
  for (const invalid of [
    '', 'not-a-url', 'http://voice.example.com', 'https://localhost', 'https://192.0.2.1',
    'https://voice.local', 'https://[::1]', 'https://mock-user@voice.example.com',
    base + '?x=mock-value', base + '#mock-value',
  ]) {
    assert.throws(() => configuredProviders(qq, invalid, unused), (err: Error) => {
      assert.match(err.message, /PUBLIC_BASE_URL/);
      assert.doesNotMatch(err.message, /mock-/);
      return true;
    });
  }
});

for (const name of ['qq', 'wechat'] as const) {
  test(name + ' website login binds the callback and exchanges one code for the app-scoped subject only', async () => {
    const isQQ = name === 'qq';
    const id = isQQ ? qq.QQ_APP_ID : wechat.WECHAT_APP_ID;
    const expectedCallback = base + 'api/v1/auth/callback/' + name;
    const state = 'opaque-state-value';
    const code = 'mock+code&value';
    const requests: Request[] = [];
    const fake: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return Response.json({
        openid: 'mock-subject_1', access_token: 'mock-access', refresh_token: 'mock-refresh',
        unionid: 'mock-union', nickname: 'mock-ignored',
      });
    };
    const provider = configuredProviders(isQQ ? qq : wechat, base, fake)[0]!;
    const login = new URL(provider.authorizationUrl(state));
    assert.equal(login.origin + login.pathname, isQQ
      ? 'https://graph.qq.com/oauth2.0/authorize' : 'https://open.weixin.qq.com/connect/qrconnect');
    assert.equal(login.hash, isQQ ? '' : '#wechat_redirect');
    assert.deepEqual(Object.fromEntries(login.searchParams), {
      [isQQ ? 'client_id' : 'appid']: id,
      redirect_uri: expectedCallback,
      response_type: 'code',
      scope: isQQ ? 'get_user_info' : 'snsapi_login',
      state,
    });
    assert.throws(() => provider.authorizationUrl(' '), /状态无效/);
    await assert.rejects(provider.exchange(''), /授权码无效/);
    assert.equal(requests.length, 0);
    assert.deepEqual(await provider.exchange(code), { subject: 'mock-subject_1' });
    assert.equal(requests.length, 1);
    const request = requests[0]!;
    assert.equal(request.method, 'GET');
    assert.equal(request.redirect, 'error');
    assert.equal(request.cache, 'no-store');
    assert.equal(request.credentials, 'omit');
    const token = new URL(request.url);
    assert.equal(token.origin + token.pathname, isQQ
      ? 'https://graph.qq.com/oauth2.0/token' : 'https://api.weixin.qq.com/sns/oauth2/access_token');
    assert.deepEqual(Object.fromEntries(token.searchParams), {
      [isQQ ? 'client_id' : 'appid']: id,
      [isQQ ? 'client_secret' : 'secret']: isQQ ? qq.QQ_APP_SECRET : wechat.WECHAT_APP_SECRET,
      code, grant_type: 'authorization_code',
      ...(isQQ ? { fmt: 'json', need_openid: '1', redirect_uri: expectedCallback } : {}),
    });
  });
}

test('failed or malformed provider responses never reveal third-party data or create a subject', async () => {
  const success = { openid: 'mock-id', access_token: 'mock-access' };
  const failures: Array<() => Response> = [
    () => new Response('mock-internal', { status: 503 }),
    () => Response.redirect('https://other.example.com/'),
    () => new Response('mock-malformed-json'),
    () => Response.json({ ...success, error: 1, error_description: 'mock-error' }),
    () => Response.json({ ...success, errcode: 40029, errmsg: 'mock-wechat-error' }),
    () => Response.json({ ...success, client_id: 'mock-other-id' }),
    () => Response.json({ ...success, appid: 'mock-other-id' }),
    () => Response.json({ ...success, openid: [] }),
    () => Response.json({ ...success, openid: ' ' }),
    () => Response.json({ ...success, access_token: '' }),
    () => Response.json({ ...success, extra: 'a'.repeat(16384) }),
    () => { throw new Error('mock-sensitive-request-url'); },
  ];
  for (const fail of failures) {
    const providers = configuredProviders({ ...qq, ...wechat }, base, async () => fail());
    for (const provider of providers) {
      await assert.rejects(provider.exchange('mock-code'), (err: unknown) => {
        assert.ok(err instanceof AppError);
        assert.equal(err.statusCode, 401);
        assert.equal(err.cause, undefined);
        assert.doesNotMatch(JSON.stringify(err.toEnvelope()) + err.stack, /mock-/);
        return true;
      });
    }
  }
});

test('token request has a bounded timeout and a timeout never resends the one-use code', async (t) => {
  let attempts = 0;
  let deadline = 0;
  t.mock.method(AbortSignal, 'timeout', (ms: number) => {
    deadline = ms;
    return AbortSignal.abort(new Error('mock-timeout'));
  });
  const fake: typeof fetch = async (_, init) => {
    attempts += 1;
    init?.signal?.throwIfAborted();
    return Response.json({ openid: 'mock-id', access_token: 'mock-access' });
  };
  await assert.rejects(configuredProviders(qq, base, fake)[0]!.exchange('mock-code'), /第三方授权失败/);
  assert.ok(deadline > 0 && deadline <= 10_000);
  assert.equal(attempts, 1);
});
