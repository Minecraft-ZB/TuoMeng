import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { setTimeout as wait } from 'node:timers/promises';
import { WebSocket } from 'ws';
import { attachVoicePath } from './voice-path.mjs';

// Real WebSocket framing on loopback, fake UDP only. No DNS, ICE or
// connections to a media server, and no microphone or live credentials.
class TestUdp extends EventEmitter {
  sends = [];
  pending = [];
  stopped = false;
  connect(port, host, callback) {
    this.destination = [port, host];
    this.ready = callback;
    if (!this.stall) queueMicrotask(callback);
  }
  send(...args) {
    this.sends.push(args);
    this.emit('sent');
    if (this.slow) this.pending.push(args[1]);
    else args[1](null);
  }
  close() {
    if (this.stopped) return;
    this.stopped = true;
    this.emit('close');
  }
}

const defaultPath = '/dreamlink-download/voice';
const good = 'Bearer synthetic.example';

async function fixture(t, options = {}) {
  const sockets = [];
  const tokens = [];
  const clients = new Set();
  const server = createServer((req, res) => res.end('normal'));
  const route = attachVoicePath(server, {
    verify: async token => { tokens.push(token); return token === 'synthetic.example'; },
    udpFactory() {
      const socket = new TestUdp();
      sockets.push(socket);
      return socket;
    },
    ...options,
  });
  t.after(async () => {
    route.close();
    for (const client of clients) client.terminate();
    server.closeAllConnections();
    if (server.listening) await new Promise(resolve => server.close(resolve));
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const origin = '127.0.0.1:' + server.address().port;
  function client(path = options.path ?? defaultPath, auth = good) {
    const ws = new WebSocket('ws://' + origin + path, {
      headers: auth ? { Authorization: auth } : {}, handshakeTimeout: 2000,
    });
    clients.add(ws);
    ws.on('close', () => clients.delete(ws));
    ws.on('error', () => {});
    return ws;
  }
  async function connect(...args) {
    const ws = client(...args);
    await once(ws, 'open');
    return ws;
  }
  async function denied(code, ...args) {
    const ws = client(...args);
    const [, response] = await once(ws, 'unexpected-response');
    response.resume();
    ws.terminate();
    assert.equal(response.statusCode, code);
  }
  return { server, sockets, tokens, clients, route, origin, client, connect, denied };
}

test('fixed defaults, one isolated connected UDP socket per client, raw binary boundaries', async t => {
  const f = await fixture(t);
  const a = await f.connect();
  const b = await f.connect();
  assert.equal(f.route.size, 2);
  assert.deepEqual(f.tokens, ['synthetic.example', 'synthetic.example']);
  for (const s of f.sockets) assert.deepEqual(s.destination, [7882, 'livekit']);
  const [first, second] = f.sockets;
  const packets = [Buffer.from([0, 2, 7, 255]), Buffer.from([0x80, 9, 1]), Buffer.alloc(1420, 2)];
  for (const data of packets) {
    const sent = once(first, 'sent');
    a.send(data);
    await sent;
  }
  assert.deepEqual(first.sends.map(args => args[0]), packets);
  for (const args of first.sends) {
    assert.equal(args.length, 2);
    assert.equal(typeof args[1], 'function');
  }
  assert.deepEqual(second.sends, []);
  const bData = [];
  b.on('message', data => bData.push(data));
  for (const data of packets) {
    const reply = once(a, 'message');
    first.emit('message', data);
    const [received, binary] = await reply;
    assert.equal(binary, true);
    assert.deepEqual(received, data);
  }
  assert.deepEqual(bData, []);
  const ended = once(first, 'close');
  a.close();
  await ended;
  assert.equal(f.route.size, 1);
  assert.equal(second.stopped, false);
  f.route.close();
  assert.ok(second.stopped);
  assert.equal(f.route.size, 0);
  assert.equal(f.server.listenerCount('upgrade'), 0);
});

test('configured exact route, no URL credentials, no anonymous or wrong token and no UDP before authorization', async t => {
  const f = await fixture(t, { path: '/dreamlink-voice' });
  assert.equal(await (await fetch('http://' + f.origin + '/download')).text(), 'normal');
  await f.denied(404, defaultPath);
  await f.denied(404, '/dreamlink-voice?option=ignored');
  await f.denied(401, undefined, '');
  await f.denied(401, undefined, 'Basic invalid');
  await f.denied(401, undefined, 'Bearer wrong');
  assert.deepEqual(f.tokens, ['wrong']);
  assert.equal(f.sockets.length, 0);
  await f.connect();
  assert.equal(f.sockets.length, 1);
});

test('verifier must explicitly resolve true and invalid limits fail at setup', async t => {
  assert.throws(() => attachVoicePath(createServer()), TypeError);
  assert.throws(() => attachVoicePath(createServer(), { verify: async () => true, maxConnections: 0 }), RangeError);
  for (const verify of [async () => 1, () => true, async () => { throw new Error('synthetic'); }]) {
    const f = await fixture(t, { verify });
    await f.denied(401);
    assert.equal(f.sockets.length, 0);
  }
});

test('one connection limit, idle cleanup, and live traffic refreshes the timer', async t => {
  const f = await fixture(t, { maxConnections: 1, idleTimeoutMs: 150 });
  const ws = await f.connect();
  await f.denied(503);
  for (let i = 0; i < 3; ++i) {
    await wait(65);
    const sent = once(f.sockets[0], 'sent');
    ws.send(Buffer.from([i]));
    await sent;
  }
  await once(ws, 'close');
  assert.ok(f.sockets[0].stopped);
  assert.equal(f.route.size, 0);
  await f.connect();
});

test('pending authentication is capped, timed out and cannot open a socket late', async t => {
  const gate = Promise.withResolvers();
  const started = Promise.withResolvers();
  const f = await fixture(t, {
    maxPending: 1, handshakeTimeoutMs: 150,
    verify: async () => { started.resolve(); return gate.promise; },
  });
  const timed = f.denied(408);
  await started.promise;
  await f.denied(503);
  await timed;
  gate.resolve(true);
  await wait(10);
  assert.equal(f.route.size, 0);
  assert.equal(f.sockets.length, 0);
});

test('UDP timeout, startup failure and asynchronous transport errors reclaim resources', async t => {
  const stalled = new TestUdp();
  stalled.stall = true;
  const f = await fixture(t, { udpFactory: () => stalled, handshakeTimeoutMs: 50 });
  await f.denied(408);
  assert.ok(stalled.stopped);
  stalled.ready();
  assert.equal(f.route.size, 0);
  const failed = await fixture(t, { udpFactory() { throw new Error('synthetic'); } });
  await failed.denied(503);
  const live = await fixture(t);
  const ws = await live.connect();
  const ended = once(ws, 'close');
  live.sockets[0].emit('error', new Error('synthetic'));
  await ended;
  assert.equal(live.route.size, 0);
});

test('text, empty, oversized and over-budget datagrams never reach the target', async t => {
  for (const data of ['not binary', Buffer.alloc(0), Buffer.alloc(300), Buffer.alloc(65)]) {
    const f = await fixture(t, { maxDatagram: 256, bytesPerSecond: 64 });
    const ws = await f.connect();
    const ended = once(f.sockets[0], 'close');
    ws.send(data);
    await ended;
    assert.equal(f.sockets[0].sends.length, 0);
  }
  const f = await fixture(t, { packetsPerSecond: 1 });
  const ws = await f.connect();
  const pong = once(ws, 'pong');
  ws.send(Buffer.alloc(16));
  ws.send(Buffer.alloc(16));
  ws.ping();
  await pong;
  assert.equal(f.route.droppedUpstream, 1);
  assert.equal(f.route.size, 1);
  assert.equal(f.sockets[0].sends.length, 1);
});

test('a 700 packet voice burst does not close an authorized connection', async t => {
  const f = await fixture(t);
  const ws = await f.connect();
  for (let i = 0; i < 700; ++i) ws.send(Buffer.alloc(20));
  const pong = once(ws, 'pong');
  ws.ping();
  await pong;
  assert.equal(f.route.size, 1);
  assert.equal(f.route.droppedUpstream, 0);
});

test('bounded backpressure drops late packets and resumes once drained', async t => {
  const f = await fixture(t, { maxPendingSends: 1, maxBufferedBytes: 20 });
  const ws = await f.connect();
  const udp = f.sockets[0];
  udp.slow = true;
  const pong = once(ws, 'pong');
  ws.send(Buffer.from([1]));
  ws.send(Buffer.from([2]));
  ws.ping();
  await pong;
  assert.equal(udp.sends.length, 1);
  udp.pending.shift()(null);
  const sent = once(udp, 'sent');
  ws.send(Buffer.from([3]));
  await sent;
  assert.deepEqual(udp.sends[1][0], Buffer.from([3]));
  const received = once(ws, 'message');
  udp.emit('message', Buffer.alloc(21));
  udp.emit('message', Buffer.from([4]));
  assert.deepEqual((await received)[0], Buffer.from([4]));
});

test('independent explicit paths can coexist without intercepting unrelated HTTP', async t => {
  const f = await fixture(t);
  const extra = attachVoicePath(f.server, {
    path: '/dreamlink-voice',
    verify: async token => token === 'synthetic.example',
    udpFactory: () => new TestUdp(),
  });
  t.after(extra.close);
  const first = await f.connect();
  const second = await f.connect('/dreamlink-voice');
  await f.denied(404, '/dreamlink-voice/');
  assert.equal(extra.size, 1);
  assert.equal(f.route.size, 1);
  const ended = once(second, 'close');
  extra.close();
  await ended;
  assert.equal(first.readyState, WebSocket.OPEN);
  await f.denied(404, '/dreamlink-voice');
  assert.equal(await (await fetch('http://' + f.origin + '/')).text(), 'normal');
});

test('downstream rate limiter bounds bursts independently of upstream traffic', async t => {
  const f = await fixture(t, { downstreamPacketsPerSecond: 1 });
  const ws = await f.connect();
  const udp = f.sockets[0];
  const received = [];
  ws.on('message', data => received.push(data));
  for (let i = 0; i < 10; ++i) udp.emit('message', Buffer.from([i]));
  const pong = once(ws, 'pong');
  ws.ping();
  await pong;
  assert.deepEqual(received, [Buffer.from([0])]);
  const sent = once(udp, 'sent');
  ws.send(Buffer.from([42]));
  await sent;
  assert.equal(udp.sends.length, 1);
});
