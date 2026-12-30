import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { describe, it } from 'node:test';

import {
  VALID_CHANNEL_RE,
  VALID_FILENAME_RE,
  exportRawPublicKeyBase64,
  parseEd25519PrivateKey,
  parseEd25519PublicKey,
  sha256File,
} from './crypto-utils.mjs';
import { generateChannelKeypair } from './keygen.mjs';
import { publishRelease } from './publish-release.mjs';
import { checkAndDownloadUpdate, verifyLocalChannel } from './verify-manifest.mjs';

function makeTempDir(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

/**
 * Ephemeral local update HTTP server implementing docs/protocol-v1.md Section 4:
 * - GET /api/v1/updates/manifest?channel=...  (raw manifest.json bytes + X-TuoMeng-Manifest-Signature)
 * - GET /api/v1/updates/downloads/:channel/:filename (strict filename allowlist)
 */
async function startMockUpdateServer(updatesDir, behavior = {}) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');

    if (behavior.hangMs) {
      setTimeout(() => {
        if (!res.writableEnded) {
          res.writeHead(504, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: { code: 'INTERNAL_ERROR', message: 'timeout', retryable: true } }));
        }
      }, behavior.hangMs);
      return;
    }

    if (behavior.forceStatus) {
      res.writeHead(behavior.forceStatus, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 'INTERNAL_ERROR', message: 'forced outage', retryable: true } }));
      return;
    }

    if (req.method === 'GET' && url.pathname === '/api/v1/updates/manifest') {
      const channel = url.searchParams.get('channel') || 'stable';
      if (!VALID_CHANNEL_RE.test(channel)) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { code: 'INVALID_INPUT', message: 'bad channel', retryable: false } }));
        return;
      }
      const manifestPath = path.join(updatesDir, channel, 'manifest.json');
      const sigPath = path.join(updatesDir, channel, 'manifest.sig');
      if (!fs.existsSync(manifestPath) || !fs.existsSync(sigPath)) {
        res.writeHead(404, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { code: 'NOT_FOUND', message: 'channel missing', retryable: false } }));
        return;
      }
      const rawManifest = fs.readFileSync(manifestPath);
      const sig = fs.readFileSync(sigPath, 'utf8').trim();
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': rawManifest.length,
        'X-TuoMeng-Manifest-Signature': sig,
      });
      res.end(rawManifest);
      return;
    }

    const dlMatch = url.pathname.match(/^\/api\/v1\/updates\/downloads\/([^/]+)\/([^/]+)$/);
    if (req.method === 'GET' && dlMatch) {
      const [, channel, filename] = dlMatch;
      if (!VALID_CHANNEL_RE.test(channel) || !VALID_FILENAME_RE.test(filename) || filename.includes('..')) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { code: 'INVALID_INPUT', message: 'bad filename', retryable: false } }));
        return;
      }
      const filePath = path.join(updatesDir, channel, filename);
      if (!fs.existsSync(filePath)) {
        res.writeHead(404, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { code: 'NOT_FOUND', message: 'file not found', retryable: false } }));
        return;
      }
      let data = fs.readFileSync(filePath);
      if (behavior.corruptDownload) {
        data = Buffer.from(data);
        data[0] ^= 0xff;
      }
      res.writeHead(200, {
        'Content-Type': 'application/octet-stream',
        'Content-Length': data.length,
      });
      res.end(data);
      return;
    }

    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { code: 'NOT_FOUND', message: 'not found', retryable: false } }));
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

/**
 * Simulates an installed client directory with user config preserved across upgrades.
 */
function simulateClientUpgrade(installDir, verifiedArtifactPath, targetEntry) {
  const payload = JSON.parse(fs.readFileSync(verifiedArtifactPath, 'utf8'));
  const appMetaPath = path.join(installDir, 'app-version.json');
  fs.writeFileSync(
    appMetaPath,
    JSON.stringify({
      version: targetEntry.version,
      buildNumber: targetEntry.buildNumber,
      payloadBuild: payload.buildNumber,
    }),
    'utf8',
  );
  // Note: user-config.json is intentionally untouched by installer upgrade
  return {
    installed: JSON.parse(fs.readFileSync(appMetaPath, 'utf8')),
    userConfig: JSON.parse(fs.readFileSync(path.join(installDir, 'user-config.json'), 'utf8')),
  };
}

describe('update signing, atomic publish, and two-version upgrade (0.1.0+1 -> 0.1.1+2)', () => {
  it('enforces key-channel isolation and completes full 0.1.0+1 -> 0.1.1+2 verified upgrade preserving user config', async () => {
    const workDir = makeTempDir('tuomeng-upgrade-flow-');
    const keysDir = path.join(workDir, 'keys');
    const artifactsDir = path.join(workDir, 'artifacts');
    const updatesDir = path.join(workDir, 'updates');
    const clientInstallDir = path.join(workDir, 'client-install');
    const downloadDir = path.join(workDir, 'downloads');

    fs.mkdirSync(artifactsDir, { recursive: true });
    fs.mkdirSync(clientInstallDir, { recursive: true });

    let server;
    try {
      // 1. Physically separate test & friends-beta keypairs
      const testKeys = generateChannelKeypair({ channel: 'test', outDir: keysDir });
      const betaKeys = generateChannelKeypair({ channel: 'friends-beta', outDir: keysDir });
      assert.notEqual(testKeys.publicKeyBase64, betaKeys.publicKeyBase64);
      assert.equal(Buffer.from(testKeys.publicKeyBase64, 'base64').length, 32);

      // Build mock 0.1.0+1 artifacts
      const winV1 = path.join(artifactsDir, 'TuoMeng-0.1.0-windows-x64-setup.exe');
      const apkV1 = path.join(artifactsDir, 'TuoMeng-0.1.0-android-universal.apk');
      fs.writeFileSync(winV1, JSON.stringify({ app: 'TuoMeng', platform: 'windows-x64', version: '0.1.0', buildNumber: 1 }));
      fs.writeFileSync(apkV1, JSON.stringify({ app: 'TuoMeng', platform: 'android-universal', version: '0.1.0', buildNumber: 1 }));

      // Shift Left: test key MUST NOT sign friends-beta channel
      await assert.rejects(
        () =>
          publishRelease({
            channel: 'friends-beta',
            updatesDir,
            privateKeyPath: testKeys.privateKeyPath,
            version: '0.1.0',
            buildNumber: 1,
            platforms: { 'windows-x64': { file: winV1 } },
          }),
        /Channel key isolation violation/,
      );

      // 2. Publish 0.1.0+1 to test channel (Windows + Android + iOS)
      const pub1 = await publishRelease({
        channel: 'test',
        updatesDir,
        privateKeyPath: testKeys.privateKeyPath,
        version: '0.1.0',
        buildNumber: 1,
        notes: 'Initial test release',
        platforms: {
          'windows-x64': { file: winV1, expectedSha256: (await sha256File(winV1)).sha256, installerType: 'inno-setup' },
          'android-universal': { file: apkV1, expectedSha256: (await sha256File(apkV1)).sha256 },
          ios: { distribution: 'testflight', testflightUrl: '', notes: 'TestFlight pending Apple cert' },
        },
      });
      assert.deepEqual(pub1.updatedPlatforms.sort(), ['android-universal', 'ios', 'windows-x64']);

      const localVerify1 = await verifyLocalChannel({
        channelDir: pub1.channelDir,
        pubkey: testKeys.publicKeyBase64,
      });
      assert.equal(localVerify1.ok, true, JSON.stringify(localVerify1.errors));

      // Seed installed 0.1.0+1 client with user settings
      const originalConfig = {
        serverUrl: 'https://voice.example.com',
        nickname: 'SquadLead',
        inputMode: 'ptt',
        pttKey: 'VK_XBUTTON1',
        manualMuted: true,
        perUserVolume: { p_teammate1: 1.35 },
      };
      fs.writeFileSync(path.join(clientInstallDir, 'app-version.json'), JSON.stringify({ version: '0.1.0', buildNumber: 1 }));
      fs.writeFileSync(path.join(clientInstallDir, 'user-config.json'), JSON.stringify(originalConfig));

      server = await startMockUpdateServer(updatesDir);

      // Already on 0.1.0+1 -> up-to-date
      const checkV1 = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: testKeys.publicKeyBase64,
        downloadDir,
      });
      assert.equal(checkV1.status, 'up-to-date');

      // 3. Publish 0.1.1+2 to test channel
      const winV2 = path.join(artifactsDir, 'TuoMeng-0.1.1-windows-x64-setup.exe');
      const apkV2 = path.join(artifactsDir, 'TuoMeng-0.1.1-android-universal.apk');
      fs.writeFileSync(winV2, JSON.stringify({ app: 'TuoMeng', platform: 'windows-x64', version: '0.1.1', buildNumber: 2 }));
      fs.writeFileSync(apkV2, JSON.stringify({ app: 'TuoMeng', platform: 'android-universal', version: '0.1.1', buildNumber: 2 }));

      await publishRelease({
        channel: 'test',
        updatesDir,
        privateKeyPath: testKeys.privateKeyPath,
        version: '0.1.1',
        buildNumber: 2,
        notes: 'Stability fix + overwrite upgrade verification',
        platforms: {
          'windows-x64': { file: winV2, expectedSha256: (await sha256File(winV2)).sha256 },
          'android-universal': { file: apkV2, expectedSha256: (await sha256File(apkV2)).sha256 },
        },
      });

      // Verify previous manifest backup exists for instant rollback
      assert.equal(fs.existsSync(path.join(pub1.channelDir, 'manifest.prev.json')), true);
      assert.equal(fs.existsSync(path.join(pub1.channelDir, 'manifest.prev.sig')), true);

      // Active call must defer installation rather than interrupting voice chat
      const deferred = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: testKeys.publicKeyBase64,
        downloadDir,
        inActiveCall: true,
      });
      assert.equal(deferred.status, 'deferred-in-call');
      assert.equal(deferred.deferredReason, 'active-call');

      // Idle 0.1.0+1 client discovers 0.1.1+2, verifies manifest & binary, upgrades & keeps user config
      const ready = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: testKeys.publicKeyBase64,
        downloadDir,
        inActiveCall: false,
      });
      assert.equal(ready.status, 'update-ready');
      assert.equal(ready.target.version, '0.1.1');
      assert.equal(ready.target.buildNumber, 2);

      const upgraded = simulateClientUpgrade(clientInstallDir, ready.verifiedPath, ready.target);
      assert.equal(upgraded.installed.version, '0.1.1');
      assert.equal(upgraded.installed.buildNumber, 2);
      assert.deepEqual(upgraded.userConfig, originalConfig, 'user config must survive upgrade intact');

      // 4. Wrong public key (friends-beta key against test channel) rejected immediately
      const wrongKeyRes = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: betaKeys.publicKeyBase64,
        downloadDir,
      });
      assert.equal(wrongKeyRes.status, 'rejected');
      assert.equal(wrongKeyRes.reason, 'manifest-signature-invalid');
      assert.equal(wrongKeyRes.canStartApp, true);

      // 5. Tampered manifest rejected immediately
      const manifestPath = path.join(pub1.channelDir, 'manifest.json');
      const goodManifestBytes = fs.readFileSync(manifestPath);
      fs.writeFileSync(manifestPath, goodManifestBytes.toString('utf8').replace('Stability fix', 'Tampered fix'));

      const tamperedManifestRes = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: testKeys.publicKeyBase64,
        downloadDir,
      });
      assert.equal(tamperedManifestRes.status, 'rejected');
      assert.equal(tamperedManifestRes.reason, 'manifest-signature-invalid');
      // Restore valid manifest
      fs.writeFileSync(manifestPath, goodManifestBytes);

      // 6. Single-platform publish failure / partial release preserves other platforms
      const winV3 = path.join(artifactsDir, 'TuoMeng-0.1.2-windows-x64-setup.exe');
      fs.writeFileSync(winV3, JSON.stringify({ app: 'TuoMeng', platform: 'windows-x64', version: '0.1.2', buildNumber: 3 }));

      // 6a. Bad expectedSha256 aborts BEFORE touching manifest.json
      await assert.rejects(
        () =>
          publishRelease({
            channel: 'test',
            updatesDir,
            privateKeyPath: testKeys.privateKeyPath,
            version: '0.1.2',
            buildNumber: 3,
            platforms: {
              'windows-x64': { file: winV3, expectedSha256: '0'.repeat(64) },
            },
          }),
        /Pre-flight SHA-256 mismatch/,
      );
      const afterAbort = await verifyLocalChannel({ channelDir: pub1.channelDir, pubkey: testKeys.publicKeyBase64 });
      assert.equal(afterAbort.ok, true);
      assert.equal(afterAbort.manifest.platforms['windows-x64'].buildNumber, 2);

      // 6b. Partial publish (Windows succeeds at 0.1.2+3, Android failed so omitted) preserves Android 0.1.1+2 & iOS 0.1.0+1
      const partialPub = await publishRelease({
        channel: 'test',
        updatesDir,
        privateKeyPath: testKeys.privateKeyPath,
        version: '0.1.2',
        buildNumber: 3,
        notes: 'Windows-only hotfix',
        platforms: {
          'windows-x64': { file: winV3 },
        },
      });
      assert.deepEqual(partialPub.updatedPlatforms, ['windows-x64']);
      assert.deepEqual(partialPub.preservedPlatforms.sort(), ['android-universal', 'ios']);

      const afterPartial = await verifyLocalChannel({ channelDir: pub1.channelDir, pubkey: testKeys.publicKeyBase64 });
      assert.equal(afterPartial.ok, true);
      assert.equal(afterPartial.manifest.platforms['windows-x64'].buildNumber, 3);
      assert.equal(afterPartial.manifest.platforms['android-universal'].buildNumber, 2);
      assert.equal(afterPartial.manifest.platforms.ios.buildNumber, 1);
    } finally {
      if (server) await server.close();
      fs.rmSync(workDir, { recursive: true, force: true });
    }
  });

  it('rejects tampered installer download and immediately deletes temporary file', async () => {
    const workDir = makeTempDir('tuomeng-tamper-bin-');
    const keysDir = path.join(workDir, 'keys');
    const updatesDir = path.join(workDir, 'updates');
    const downloadDir = path.join(workDir, 'downloads');
    let server;
    try {
      const keys = generateChannelKeypair({ channel: 'test', outDir: keysDir });
      const winBin = path.join(workDir, 'TuoMeng-0.1.1-windows-x64-setup.exe');
      fs.writeFileSync(winBin, crypto.randomBytes(4096));

      await publishRelease({
        channel: 'test',
        updatesDir,
        privateKeyPath: keys.privateKeyPath,
        version: '0.1.1',
        buildNumber: 2,
        platforms: { 'windows-x64': { file: winBin } },
      });

      // Server serves valid signed manifest, but corrupts 1 byte of the binary stream
      server = await startMockUpdateServer(updatesDir, { corruptDownload: true });
      const res = await checkAndDownloadUpdate({
        baseUrl: server.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: keys.publicKeyBase64,
        downloadDir,
      });

      assert.equal(res.status, 'rejected');
      assert.equal(res.reason, 'artifact-sha256-mismatch');
      assert.equal(res.tempFileDeleted, true);
      assert.equal(fs.existsSync(res.tempFilePath), false, 'corrupted temp file must be removed immediately');
      assert.equal(res.canStartApp, true);
    } finally {
      if (server) await server.close();
      fs.rmSync(workDir, { recursive: true, force: true });
    }
  });

  it('degrades safely without blocking startup on unreachable server, HTTP 503, and timeout', async () => {
    const workDir = makeTempDir('tuomeng-outage-');
    const keysDir = path.join(workDir, 'keys');
    const updatesDir = path.join(workDir, 'updates');
    let server503;
    let slowServer;
    try {
      const keys = generateChannelKeypair({ channel: 'test', outDir: keysDir });

      // 1. Connection refused (start and immediately close a server to get an unused port)
      const tempSrv = await startMockUpdateServer(updatesDir);
      const deadUrl = tempSrv.baseUrl;
      await tempSrv.close();

      const offlineRes = await checkAndDownloadUpdate({
        baseUrl: deadUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: keys.publicKeyBase64,
        timeoutMs: 1000,
      });
      assert.equal(offlineRes.status, 'degraded');
      assert.equal(offlineRes.reason, 'network-unavailable');
      assert.equal(offlineRes.canStartApp, true);
      assert.equal(offlineRes.blocked, false);

      // 2. HTTP 503 outage
      server503 = await startMockUpdateServer(updatesDir, { forceStatus: 503 });
      const res503 = await checkAndDownloadUpdate({
        baseUrl: server503.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: keys.publicKeyBase64,
      });
      assert.equal(res503.status, 'degraded');
      assert.equal(res503.reason, 'http-503');
      assert.equal(res503.canStartApp, true);
      assert.equal(res503.blocked, false);

      // 3. Timeout
      slowServer = await startMockUpdateServer(updatesDir, { hangMs: 2000 });
      const resTimeout = await checkAndDownloadUpdate({
        baseUrl: slowServer.baseUrl,
        channel: 'test',
        platform: 'windows-x64',
        currentBuildNumber: 1,
        pubkey: keys.publicKeyBase64,
        timeoutMs: 150,
      });
      assert.equal(resTimeout.status, 'degraded');
      assert.equal(resTimeout.reason, 'timeout');
      assert.equal(resTimeout.canStartApp, true);
      assert.equal(resTimeout.blocked, false);
    } finally {
      if (server503) await server503.close();
      if (slowServer) await slowServer.close();
      fs.rmSync(workDir, { recursive: true, force: true });
    }
  });

  it('tolerates CRLF/whitespace-wrapped Base64 and Base64-wrapped PEM keys uploaded from Windows', () => {
    const workDir = makeTempDir('tuomeng-crlf-key-');
    try {
      const keys = generateChannelKeypair({ channel: 'test', outDir: workDir });
      const rawPem = fs.readFileSync(keys.privateKeyPath, 'utf8');
      const crlfPem = rawPem.replace(/\n/g, '\r\n');
      const b64WrappedPem = `${Buffer.from(crlfPem, 'utf8').toString('base64').slice(0, 40)}\r\n${Buffer.from(crlfPem, 'utf8').toString('base64').slice(40)}\r\n`;
      const crlfPub = `${keys.publicKeyBase64.slice(0, 20)}\r\n ${keys.publicKeyBase64.slice(20)}\r\n`;

      const privFromCrlf = parseEd25519PrivateKey(crlfPem);
      const privFromB64Pem = parseEd25519PrivateKey(b64WrappedPem);
      const pubFromCrlf = parseEd25519PublicKey(crlfPub);

      assert.equal(exportRawPublicKeyBase64(crypto.createPublicKey(privFromCrlf)), keys.publicKeyBase64);
      assert.equal(exportRawPublicKeyBase64(crypto.createPublicKey(privFromB64Pem)), keys.publicKeyBase64);
      assert.equal(exportRawPublicKeyBase64(pubFromCrlf), keys.publicKeyBase64);
    } finally {
      fs.rmSync(workDir, { recursive: true, force: true });
    }
  });
});
