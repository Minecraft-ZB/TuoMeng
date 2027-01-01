import { createSocket } from 'node:dgram';
import { STATUS_CODES } from 'node:http';
import { WebSocket, WebSocketServer } from 'ws';

// This module has no target configuration. A separate connected UDP socket
// per authenticated connection preserves both ICE's source port and packets.
const targetHost = 'livekit';
const targetPort = 7882;
const servers = new WeakMap();

function reject(socket, status) {
  if (socket.destroyed || !socket.writable) return socket.destroy();
  socket.on('error', () => socket.destroy());
  socket.setTimeout(1000, () => socket.destroy());
  socket.end(`HTTP/1.1 ${status} ${STATUS_CODES[status]}\r\n` +
    'Content-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n');
}

// Share a dispatcher across explicitly mounted paths. Do not intercept
// ordinary downloads or paths belonging to another upgrade handler.
function mount(server, path, accept) {
  let routes = servers.get(server);
  if (!routes) {
    routes = new Map();
    routes.dispatch = (req, socket, head) => {
      const route = routes.get(req.url);
      if (route) route(req, socket, head);
      else if (server.listenerCount('upgrade') === 1) reject(socket, 404);
    };
    server.on('upgrade', routes.dispatch);
    servers.set(server, routes);
  }
  if (routes.has(path)) throw new Error('Voice path already attached');
  routes.set(path, accept);
  return () => {
    routes.delete(path);
    if (!routes.size) {
      server.off('upgrade', routes.dispatch);
      servers.delete(server);
    }
  };
}

// Token buckets allow a one-second burst, then refill continuously.
function budget(packets, bytes) {
  let remaining = packets;
  let available = bytes;
  let last = performance.now();
  return (size) => {
    const now = performance.now();
    const elapsed = (now - last) / 1000;
    last = now;
    remaining = Math.min(packets, remaining + elapsed * packets);
    available = Math.min(bytes, available + elapsed * bytes);
    if (remaining < 1 || available < size) return false;
    remaining -= 1;
    available -= size;
    return true;
  };
}

/**
 * Attach to an existing HTTP(S) server behind the TLS terminator.
 * verify(token) must return a Promise resolving to exactly true. The supplied
 * verifier should bound its own I/O; a hung verification keeps one slot.
 * udpFactory is a trusted, process-local test seam, never request-supplied.
 */
export function attachVoicePath(server, {
  path = '/dreamlink-download/voice',
  verify,
  maxConnections = Number(process.env.TUOMENG_VOICE_CONNECTIONS || 1024),
  maxPending = 64,
  upgradesPerSecond = 256,
  handshakeTimeoutMs = 8000,
  idleTimeoutMs = 60000,
  maxDatagram = 8192,
  maxBufferedBytes = 512 * 1024,
  maxPendingSends = 64,
  packetsPerSecond = 1200,
  bytesPerSecond = 512 * 1024,
  downstreamPacketsPerSecond = 7500,
  downstreamBytesPerSecond = 3 * 1024 * 1024,
  udpFactory = () => createSocket('udp4'),
} = {}) {
  if (typeof verify !== 'function' || typeof udpFactory !== 'function') {
    throw new TypeError('An async verifier and UDP socket factory are required');
  }
  if (typeof path !== 'string' || !/^\/[\w-]+(?:\/[\w-]+)*$/.test(path)) {
    throw new TypeError('Expected a fixed absolute voice path');
  }
  const limits = [maxConnections, maxPending, upgradesPerSecond, handshakeTimeoutMs,
    idleTimeoutMs, maxDatagram, maxBufferedBytes, maxPendingSends, packetsPerSecond,
    bytesPerSecond, downstreamPacketsPerSecond, downstreamBytesPerSecond];
  if (limits.some((n) => !Number.isSafeInteger(n) || n < 1 || n > 2147483647) ||
      maxDatagram > 65507) throw new RangeError('Invalid voice path limit');
  const wss = new WebSocketServer({
    noServer: true, clientTracking: false, perMessageDeflate: false,
    maxPayload: maxDatagram, maxFragments: 64, maxBufferedChunks: 128,
    maxPendingAutoPongs: 8, closeTimeout: 1000,
  });
  const clients = new Set();
  const admissions = budget(upgradesPerSecond, upgradesPerSecond);
  let verifying = 0;
  let droppedUpstream = 0;
  let closed = false;

  function accept(req, socket, head) {
    if (closed || clients.size >= maxConnections || verifying >= maxPending ||
        !admissions(1)) return reject(socket, 503);
    if (req.method !== 'GET' || req.headers.upgrade?.toLowerCase() !== 'websocket' ||
        req.headers['sec-websocket-version'] !== '13' ||
        !/^[+/0-9A-Za-z]{22}==$/.test(req.headers['sec-websocket-key'] ?? '') ||
        req.headers['sec-websocket-protocol'] !== undefined) return reject(socket, 400);
    const bearer = /^Bearer ([A-Za-z0-9._~+\/-]{1,8192}=*)$/i.exec(req.headers.authorization ?? '');
    if (!bearer) return reject(socket, 401);

    socket.pause();
    let ws;
    let udp;
    let done = false;
    let pending = 0;
    let touched = performance.now();
    let timer = setTimeout(() => finish(408), handshakeTimeoutMs).unref();
    clients.add(finish);
    socket.once('error', () => finish());
    socket.once('close', () => finish());

    function finish(status) {
      if (done) return;
      done = true;
      clients.delete(finish);
      clearTimeout(timer);
      if (udp) {
        // A close before DNS/bind finishes may race a late connect callback.
        try { udp.close(); } catch { /* Already closed or never bound. */ }
      }
      if (ws) ws.terminate();
      else if (status) reject(socket, status);
      else socket.destroy();
    }

    function checkIdle() {
      if (done) return;
      const remaining = idleTimeoutMs - (performance.now() - touched);
      if (remaining <= 0) finish();
      else timer = setTimeout(checkIdle, Math.ceil(remaining)).unref();
    }

    function forward(client) {
      ws = client;
      clearTimeout(timer);
      touched = performance.now();
      timer = setTimeout(checkIdle, idleTimeoutMs).unref();
      const upstream = budget(packetsPerSecond, bytesPerSecond);
      const downstream = budget(downstreamPacketsPerSecond, downstreamBytesPerSecond);
      const control = budget(16, 2048);
      const onControl = (data) => { if (!control(data.length)) finish(); };
      ws.on('ping', onControl);
      ws.on('pong', onControl);
      ws.on('error', () => finish());
      ws.on('close', () => finish());
      ws.on('message', (data, binary) => {
        if (done) return;
        if (!binary || !Buffer.isBuffer(data) || !data.length ||
            data.length > maxDatagram || data.length > bytesPerSecond) return finish();
        if (!upstream(data.length)) {
          ++droppedUpstream;
          return;
        }
        // Dropping a late voice packet is preferable to an unbounded queue.
        if (pending >= maxPendingSends) return;
        ++pending;
        touched = performance.now();
        try {
          udp.send(data, (error) => {
            --pending;
            if (error) finish();
          });
        } catch { finish(); }
      });
      udp.on('message', (data) => {
        if (done || ws.readyState !== WebSocket.OPEN || !data.length ||
            data.length > maxDatagram || !downstream(data.length) ||
            ws.bufferedAmount + data.length > maxBufferedBytes) return;
        touched = performance.now();
        try {
          ws.send(data, { binary: true, compress: false }, (error) => {
            if (error) finish();
          });
        } catch { finish(); }
      });
      socket.resume();
    }

    function ready() {
      if (done) {
        try { udp.close(); } catch { /* Late bind after cancellation. */ }
        return;
      }
      try {
        wss.handleUpgrade(req, socket, head, forward);
      } catch { finish(); }
    }

    async function authorize(token) {
      ++verifying;
      let ok = false;
      try {
        const validation = verify(token);
        ok = typeof validation?.then === 'function' && (await validation) === true;
      } catch {
        // No raw errors, headers, tokens, addresses or payloads in logs.
      } finally {
        --verifying;
      }
      if (done) return;
      if (!ok) return finish(401);
      try {
        udp = udpFactory();
        udp.on('error', () => finish(503));
        udp.once('close', () => finish());
        udp.connect(targetPort, targetHost, ready);
      } catch { finish(503); }
    }
    void authorize(bearer[1]);
  }

  const unmount = mount(server, path, accept);
  function close() {
    if (closed) return;
    closed = true;
    unmount();
    server.off('close', close);
    for (const finish of clients) finish();
    wss.close();
  }
  server.once('close', close);
  return { close, get size() { return clients.size; },
    get droppedUpstream() { return droppedUpstream; } };
}
