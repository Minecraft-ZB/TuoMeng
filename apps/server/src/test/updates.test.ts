import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import * as fs from 'node:fs/promises';
import { handleUpdatesDownload, handleUpdatesManifest, installerRange, ALLOWED_CHANNELS } from '../updates.js';

test('single byte range parser rejects malformed sets and handles suffixes', () => {
  assert.deepEqual(installerRange('bytes=-2', 8), { start: 6, end: 7 });
  assert.deepEqual(installerRange('bytes=0-20', 8), { start: 0, end: 7 });
  for (const header of ['bytes=8-', 'bytes=-0', 'bytes=1-3,4-5', 'bytes=-', 'bytes=5-2']) {
    assert.equal(installerRange(header, 8), null);
  }
});

test('friends-beta manifest preserves bytes and interrupted downloads resume over real HTTP', async t => {
  assert.deepEqual([...ALLOWED_CHANNELS].sort(), ['beta', 'friends-beta', 'stable', 'test']);
  const temp = await fs.mkdtemp(join(tmpdir(), 'tuomeng-update-'));
  t.after(() => fs.rm(temp, { recursive: true, force: true }));
  const dir = join(temp, 'friends-beta');
  await fs.mkdir(dir);
  await fs.writeFile(join(dir, 'app.apk'), 'abcdefgh');
  await fs.writeFile(join(dir, 'manifest.json'), '{"version":1}\n');
  await fs.writeFile(join(dir, 'manifest.sig'), 'test-fixture');
  const server = createServer((req, res) => {
    const job = req.url === '/manifest' ?
      handleUpdatesManifest(temp, new URLSearchParams({ channel: 'friends-beta' }), res) :
      handleUpdatesDownload(temp, 'friends-beta', 'app.apk', req.method!, res);
    void job.catch(() => res.destroy());
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => { server.close(); });
  const address = server.address() as import('node:net').AddressInfo;
  const base = 'http://127.0.0.1:' + address.port;
  const manifest = await fetch(base + '/manifest');
  assert.equal(manifest.status, 200);
  assert.equal(await manifest.text(), '{"version":1}\n');
  const partial = await fetch(base, { headers: { Range: 'bytes=3-' } });
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get('Content-Range'), 'bytes 3-7/8');
  assert.equal(await partial.text(), 'defgh');
  const bad = await fetch(base, { headers: { Range: 'bytes=8-' } });
  assert.equal(bad.status, 416);
  assert.equal(bad.headers.get('Content-Range'), 'bytes */8');
  const fresh = await fetch(base, { headers: { Range: 'bytes=3-', 'If-Range': 'stale' } });
  assert.equal(fresh.status, 200);
  assert.equal(await fresh.text(), 'abcdefgh');
});
