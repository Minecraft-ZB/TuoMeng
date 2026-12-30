import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempDisposableSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { serviceFromEnv, verifyService } from './verify-service.mjs';

const service = 'https://voice.example.com/dreamlink';
const env = { TUOMENG_DEFAULT_SERVER: service };
const binary = Buffer.from('\0' + service + '\0');

test('only isolated test builds may omit the service', () => {
  assert.equal(serviceFromEnv(env), service);
  assert.equal(serviceFromEnv({ TUOMENG_ALLOW_EMPTY_SERVER: 'true' }), '');
  for (const value of [
    undefined, '', ' ', 'http://voice.example.com', 'https://localhost', 'https://127.0.0.1:8780',
    'https://user@voice.example.com', service + '?a', service + '#', service + '\n', service + '/../x',
    'https://example.com:99999', 'https://bad..example.com',
  ]) {
    assert.throws(() => serviceFromEnv({ TUOMENG_DEFAULT_SERVER: value }), /HTTPS/);
  }
});

test('Windows needs the exact configured address inside the compiled app, not a sidecar', t => {
  const tmp = mkdtempDisposableSync(join(tmpdir(), 'tuomeng-service-'));
  t.after(() => tmp.remove());
  const dir = join(tmp.path, 'windows/x64/runner/Release');
  mkdirSync(join(dir, 'data'), { recursive: true });
  writeFileSync(join(dir, 'tuomeng-endpoint.txt'), service);
  const app = join(dir, 'data/app.so');
  writeFileSync(app, 'https://other.example.com');
  assert.throws(() => verifyService('windows', env, tmp.path), /app\.so/);
  writeFileSync(app, binary);
  verifyService('windows', env, tmp.path);
});

test('Android checks all universal ABI files and any additional architecture', () => {
  const entries = new Map(['arm64-v8a', 'armeabi-v7a', 'x86_64', 'riscv64']
    .map(abi => ['lib/' + abi + '/libapp.so', binary]));
  const check = () => verifyService('android', env, '.', ([op, apk, name]) => {
    assert.match(apk, /app-release\.apk$/);
    if (op === '-Z1') return Buffer.from([...entries.keys()].join('\n'));
    assert.equal(op, '-p');
    return entries.get(name);
  });
  check();
  for (const name of entries.keys()) {
    entries.set(name, Buffer.from('wrong'));
    assert.throws(check, /Missing configured/);
    entries.set(name, binary);
  }
  entries.delete('lib/arm64-v8a/libapp.so');
  assert.throws(check, /Missing APK ABI/);
});

test('official CI and release workflows check the service and embed it on every platform', () => {
  for (const name of ['ci', 'release']) {
    const yaml = readFileSync(new URL('../../.github/workflows/' + name + '.yml', import.meta.url), 'utf8');
    assert.ok(yaml.includes('vars.TUOMENG_DEFAULT_SERVER'));
    assert.ok(yaml.includes('node packaging/updates/verify-service.mjs config'));
    if (name === 'release') assert.ok(!yaml.includes('TUOMENG_ALLOW_EMPTY_SERVER'));
    else assert.ok(yaml.includes("github.event_name == 'pull_request' || github.repository != 'Minecraft-ZB/TuoMeng'"));
    for (const platform of ['windows', 'android', 'ios']) {
      const job = yaml.split(/^  (?=[a-z-]+:\s*$)/m)
        .find(block => block.startsWith((name === 'ci' ? 'build-' : 'release-') + platform));
      assert.ok(job?.includes('--dart-define=TUOMENG_DEFAULT_SERVER='), name + ' ' + platform);
      assert.ok(job.includes('--dart-define=TUOMENG_UPDATE_PUBKEY='));
      if (platform !== 'ios') {
        const verify = job.indexOf('node packaging/updates/verify-service.mjs ' + platform);
        assert.ok(verify > 0 && verify < job.indexOf('actions/upload-artifact'));
      }
    }
  }
});
