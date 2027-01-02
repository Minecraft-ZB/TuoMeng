import assert from 'node:assert/strict';
import test from 'node:test';
import { cleanData, day, readEvents } from '../diagnostic-events.js';
import { mediaEvents } from '../monitor.js';
import { monitorData } from '../monitor-query.js';
import { MonitorStore, type Sample } from '../monitor-store.js';

const now = Date.now();
test('audio samples survive storage and exclude arbitrary labels and audio', () => {
  const sample = {point:'after', count:3, captureSession:2, gainPercent:100, autoGain:true,
    echoCancellation:true, noiseSuppression:true, enhancedNoise:false, suppressPlayback:true,
    legacyEcho:false, balance:true, inputDbfs:-32, referenceDbfs:-22, apmDbfs:-42,
    filteredDbfs:-45, outputDbfs:-44, captureFrames:2500, matchedFrames:1200,
    referenceFrames:1600, voicedFrames:100, mutedFrames:50, discontinuities:1,
    reopens:0, recoveries:1, recoveryReason:3, echoDelayMs:260};
  assert.deepEqual(cleanData({...sample, raw:'audio', deviceName:'test'}), sample);
  assert.deepEqual(cleanData({point:'private', inputDbfs:'recording', autoGain:'secret'}), {});
});
test('diagnostics accept known labels only and thin routine legacy samples', t => {
  const store = new MonitorStore(':memory:');
  t.after(() => store.close());
  assert.deepEqual(cleanData({ reason:'DLR-' + 'TEST-'.repeat(7), route:'dk_local', phase:'connected' }), { phase:'connected' });
  const events = batch(now - 60000, 0, 60);
  events.forEach((e,i) => { e.at += i * 1000; });
  for(let i=0;i<100;i++) {
    const device = String(i).padStart(8,'0');
    const user = 'test'+i;
    const values = events.map(e=>({...e,device,user,unique:device+e.unique}));
    assert.equal(store.ingestClient(values),2);
    assert.equal(store.ingestClient(values.map(e => ({
      ...e,kind:'api.request',data:{method:'GET',status:200,durationMs:5}
    }))),0);
  }
});
const current: Sample = {
  at: now,
  apiOk: true,
  mediaOk: true,
  mediaSeats: 1,
  rooms: 1,
  seats: 1,
  lagMs: 5,
  cpuPct: 4,
  ramPct: 44,
  memoryMB: 60,
  diskFreeGB: 15,
  inKbps: 200,
  outKbps: 125,
  rssPct: 20,
  apiRequests: 15,
  apiErrors: 1,
  slowMs: 86,
};
test('screen statistics are separate from voice quality and never log a window, frame or source', t => {
  const store = new MonitorStore(':memory:');
  t.after(() => store.close());
  const stats = { videoFps:30, viewers:4, videoWidth:1280, videoHeight:720, videoDrops:3,
    videoLimitKbps:2500, videoSendKbps:1640, videoRecvKbps:590, sharing:true, watching:true, shareAudio:false };
  const events = readEvents({ device:'abcdefff01234567', platform:'windows', version:'0.4.2+26',
    events: [{ at:now, id:'screen_case_1', kind:'share.state', level:'info',
      data:{...stats, title:'hidden', frame:'private', sourceId:'secret'} }] }, 'u_x', now);
  assert.equal(store.put(events),1);
  store.sample(current);
  const report = monitorData(store.db, '', current, now);
  assert.deepEqual(report.events[0]?.data,stats);
  const row: Record<string,unknown> = report.series[0]!;
  assert.equal(row.videoSendKbps,1640);
  assert.equal(row.viewers,4);
  assert.equal(row.sendKbps,undefined);
  const other: Record<string,unknown> = monitorData(store.db, 'device=77777777', current, now).series[0]!;
  assert.equal(other.viewers,undefined);
});

function batch(at: number, offset: number, n: number) {
  return readEvents(
    {
      device: 'abcdefff01234567',
      platform: 'android',
      version: '0.3.9+22',
      events: Array.from({ length: n }, (_, i) => ({
        at,
        id: 'batch_one_' + (i + offset),
        kind: 'voice.quality',
        level: 'info',
        data: {
          rttMs: 32 + i,
          phase: 'connected',
          trace: 'a'.repeat(16),
          file: 'private',
          route: 'system',
          token: 'secret',
        },
      })),
    },
    'u_x',
    now,
  );
}
test('overlapping media samples, 210 simultaneous client events, cursor, focus and chart peaks', (t) => {
  const store = new MonitorStore(':memory:');
  t.after(() => store.close());
  const { db } = store;
  assert.throws(() => batch(now, 0, 81));
  for (let i = 0; i < 3; i++) assert.equal(store.put(batch(now, i * 70, 70)), 70);
  store.sample(current);
  const first = monitorData(db, '', current, now);
  assert.equal(first.series[0]?.rttMs, 101);
  assert.equal(first.current.online, 1);
  assert.equal(first.events.length, 200);
  assert.equal(first.events[0]?.data.file, undefined);
  const id = Number(first.events.at(-1)?.id);
  const second = monitorData(db, 'before=' + first.nextBefore + '&beforeId=' + id, current, now);
  assert.equal(second.events.length, 10);
  assert.equal(
    monitorData(db, 'focus=4', current, now).events.some((e) => e.id === 4),
    true,
  );
  assert.equal(monitorData(db, 'device=77777777', current, now).events.length, 0);
  const media = mediaEvents(
    [
      {
        at: now,
        key: 'a'.repeat(32),
        kind: 'media.gap',
        level: 'warn',
        data: { room: 'raw identity', durationMs: 9312, participant: 'f'.repeat(10), untrusted: 'message' },
      },
    ],
    now,
  );
  assert.equal(store.put(media), 1);
  assert.equal(store.put(media), 0);
  const data = monitorData(db, '', current, now);
  assert.deepEqual(data.incidents[0]?.data, { participant: 'f'.repeat(10), durationMs: 9312 });
  store.trim(now + 8 * day);
  assert.equal(monitorData(db, '', current, now).events.length, 200);
  store.trim(now + 31 * day);
  assert.equal(monitorData(db, '', current, now).events.length, 0);
});
test('maintenance removes routine data and expired grants, an operator change revokes existing sessions', (t) => {
  const store = new MonitorStore(':memory:');
  t.after(() => store.close());
  const { db, access } = store;
  store.put(batch(now, 0, 2));
  access.configure('operator1');
  const { token } = access.exchange(access.issue('operator1'));
  const outstanding = access.issue('operator1');
  access.configure('operator2');
  assert.throws(() => access.verify(token));
  assert.throws(() => access.exchange(outstanding));
  const code = access.issue();
  store.trim(now + 8 * day);
  assert.throws(() => access.exchange(code));
  const summary = monitorData(db, '', current, now);
  assert.equal(summary.devices.length, 0);
  assert.equal(summary.events.length, 0);
});
