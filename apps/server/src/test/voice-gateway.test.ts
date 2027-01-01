import assert from 'node:assert/strict';
import test from 'node:test';
import { VoiceGateway } from '../voice-gateway.js';

test('voice DNS hint is limited to the configured public HTTPS service and reused', async () => {
  const lookups: string[] = [];
  const gateway = new VoiceGateway('https://team.example.com/service', async host => {
    lookups.push(host);
    return ['10.5.6.1', '198.18.5.4', '203.0.113.14'];
  });
  const batch = await Promise.all(Array.from({length: 20}, () => gateway.get()));
  assert.ok(batch.every(value => value === '203.0.113.14'));
  assert.equal(await gateway.get(), '203.0.113.14');
  assert.deepEqual(lookups, ['team.example.com']);
});

test('no route hint is better than a synthetic, private or failed answer', async () => {
  for (const base of ['', 'http://team.example', 'https://team.example:8443',
    'https://user@team.example', 'https://192.168.3.1', 'https://127.0.0.1']) {
    const service = new VoiceGateway(base, async () => ['203.0.113.12']);
    assert.equal(await service.get(), undefined);
  }
  for (const ip of ['::1','224.0.0.1','198.19.9.12','172.16.5.1','169.254.1.2','100.64.3.7','0.0.0.0']) {
    assert.equal(await new VoiceGateway('https://team.example', async () => [ip]).get(), undefined);
  }
  assert.equal(await new VoiceGateway('https://team.example', async () => {
    throw new Error('DNS unavailable');
  }).get(), undefined);
});
