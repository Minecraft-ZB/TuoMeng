import test from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { randomBytes } from 'node:crypto';
import http from 'node:http';
import { Trace, serve } from './service.mjs';

const stamp = 1700000000000;
function sample(id, seq, at) {
  return {
    op: 'chunk',
    id,
    seq,
    at,
    capture: 1,
    render: 2,
    members: 3,
    gain: 100,
    margin: 20,
    delay: 524,
    flags: Buffer.from([8, 17, ...Array(98).fill(7)]).toString('base64'),
    audio: Buffer.alloc(24000, 255).toString('base64'),
  };
}
test('one operator, 25 minutes at voice cadence, bounded RAM and expiry even after pause', () => {
  const t = new Trace();
  const { id } = t.write({ op: 'start' }, 1, stamp);
  for (let n = 0; n < 1500; n++) {
    const at = stamp + n * 1000;
    t.write(sample(id, n + 1, at), 1, at);
  }
  const end = stamp + 1499000;
  t.write({ op: 'stop', id }, 1, end);
  const list = t.list(end);
  assert.equal(list.live, false);
  assert.equal(list.blocks.length, 1200);
  assert.equal(list.blocks[0].seq, 301);
  assert.equal(
    t.play(
      list.blocks.slice(0, 30).map((r) => r.id),
      end,
    ).length,
    720000,
  );
  assert.equal(list.blocks[0].empty, 1);
  assert.equal(list.blocks[0].partial, 1);
  assert.equal(list.blocks[0].sound, 98);
  assert.equal(list.blocks[0].adjusted, 1);
  assert.equal(list.blocks[0].repairs, 1);
  assert.equal(list.blocks[0].audio, undefined);
  const bytes = t.blocks.at(-1).bytes;
  assert.equal(t.list(end + 1199999).blocks.length, 1);
  assert.equal(t.list(end + 1200000).blocks.length, 0);
  assert(!bytes.some(Boolean));
  assert.throws(
    () => t.play([list.blocks.at(-1).id], end + 1200000),
    (e) => e === 410,
  );
});
test('replaced, stale, forged and oversized frames cannot enter the new stream', () => {
  const t = new Trace();
  const old = t.write({ op: 'start' }, 1, stamp);
  const { id } = t.write({ op: 'start' }, 1, stamp);
  const body = sample(id, 1, stamp);
  for (const bad of [
    { id: old.id },
    { audio: '' },
    { flags: '!' },
    { gain: 201 },
    { at: stamp + 120001 },
    { file: 'no' },
  ]) {
    assert.throws(() => t.write({ ...body, ...bad }, 1, stamp));
  }
  assert.throws(() => t.write(body, 2, stamp));
  t.write(body, 1, stamp);
  assert.throws(() => t.write(body, 1, stamp));
  assert.throws(() => t.write(sample(id, 2, stamp + 12001), 1, stamp + 12001));
  t.erase();
  assert.equal(t.list(stamp).blocks.length, 0);
});
test('time offset separates local capture time and server lifetime, scopes timeline to operator', () => {
  const t = new Trace();
  const actor = '0123456789ab';
  const { id } = t.write({ op: 'start' }, actor, stamp);
  t.write(sample(id, 1, stamp - 9800), actor, stamp);
  const event = { at: stamp - 9000, user: actor.slice(0, 10), platform: 'windows', kind: 'audio.issue' };
  const rows = t.list(stamp, [
    event,
    { ...event, user: 'someoneelse' },
    { ...event, platform: 'android' },
  ]).blocks;
  assert.equal(rows[0].events.length, 1);
  assert.equal(rows[0].receivedAt, stamp);
  assert.equal(rows[0].expires, stamp + 1200000);
});
async function boot(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return 'http://127.0.0.1:' + server.address().port;
}
test('private same-origin receiver, monitor and client grants cannot substitute for each other', async (t) => {
  const token = () => 'Bearer ' + randomBytes(32).toString('base64url');
  const member = token(),
    actor = token(),
    consoleSession = token();
  let revoked = false;
  const peer = http.createServer((req, res) => {
    const grant = req.headers.authorization;
    if (req.url === '/api/v1/spaces' && (grant === member || grant === actor))
      return res.end(JSON.stringify({ monitor: grant === actor && !revoked, user: { id: 'test' } }));
    if (req.url === '/api/v1/monitor/data?minutes=60' && grant === consoleSession && !revoked)
      return res.end('{"events":[]}');
    res.writeHead(403).end();
  });
  const server = serve(await boot(peer), () => stamp);
  const base = (await boot(server)) + '/api/v1/monitor/echo';
  t.after(() => {
    server.close();
    peer.close();
  });
  const send = (end, body, auth) =>
    fetch(base + '/' + end, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...(auth ? { Authorization: auth } : {}) },
      body: JSON.stringify(body),
    });
  const page = await fetch(base);
  assert.match(page.headers.get('content-security-policy'), /nonce-/);
  assert.match(page.headers.get('cache-control'), /no-store/);
  assert.doesNotMatch(await page.text(), /@@NONCE@@/);
  assert.equal((await send('write', { op: 'start' })).status, 401);
  assert.equal((await send('write', { op: 'start' }, member)).status, 403);
  assert.equal((await send('write', { op: 'start' }, consoleSession)).status, 403);
  assert.equal((await send('read', { op: 'list' }, actor)).status, 403);
  assert.equal((await send('write', { op: 'start', bad: 'a'.repeat(40000) }, actor)).status, 413);
  const { id } = await (await send('write', { op: 'start' }, actor)).json();
  assert.equal((await send('write', sample(id, 1, stamp), actor)).status, 200);
  const { blocks } = await (await send('read', { op: 'list' }, consoleSession)).json();
  const play = { op: 'play', ids: [blocks[0].id] };
  const sound = await send('read', play, consoleSession);
  assert.match(sound.headers.get('cache-control'), /no-store/);
  assert.equal((await sound.arrayBuffer()).byteLength, 24000);
  revoked = true;
  assert.equal((await send('read', play, consoleSession)).status, 403);
  assert.equal((await send('write', sample(id, 2, stamp), actor)).status, 403);
});
