#!/usr/bin/env node
/**
 * One-command local release & two-version upgrade drill for TuoMeng.
 *
 * All temporary keys, staged artifacts, published channel files, and simulated
 * client directories stay strictly under `.gitignore`-ignored `updates-staging/local-drill/`
 * (zero repository pollution).
 *
 * Usage:
 *   node scripts/release-local-drill.mjs
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

import { VALID_CHANNEL_RE, VALID_FILENAME_RE, sha256File } from '../packaging/updates/crypto-utils.mjs';
import { generateChannelKeypair } from '../packaging/updates/keygen.mjs';
import { publishRelease } from '../packaging/updates/publish-release.mjs';
import { checkAndDownloadUpdate, verifyLocalChannel } from '../packaging/updates/verify-manifest.mjs';
import { runHygieneCheck } from './hygiene-check.mjs';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(SCRIPT_DIR, '..');
const DRILL_ROOT = path.join(REPO_ROOT, 'updates-staging', 'local-drill');

async function startDrillServer(updatesDir) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (req.method === 'GET' && url.pathname === '/api/v1/updates/manifest') {
      const channel = url.searchParams.get('channel') || 'test';
      if (!VALID_CHANNEL_RE.test(channel)) {
        res.writeHead(400);
        res.end('invalid channel');
        return;
      }
      const mPath = path.join(updatesDir, channel, 'manifest.json');
      const sPath = path.join(updatesDir, channel, 'manifest.sig');
      if (!fs.existsSync(mPath) || !fs.existsSync(sPath)) {
        res.writeHead(404);
        res.end('not found');
        return;
      }
      const raw = fs.readFileSync(mPath);
      const sig = fs.readFileSync(sPath, 'utf8').trim();
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': raw.length,
        'X-TuoMeng-Manifest-Signature': sig,
      });
      res.end(raw);
      return;
    }

    const dl = url.pathname.match(/^\/api\/v1\/updates\/downloads\/([^/]+)\/([^/]+)$/);
    if (req.method === 'GET' && dl) {
      const [, channel, filename] = dl;
      if (!VALID_CHANNEL_RE.test(channel) || !VALID_FILENAME_RE.test(filename) || filename.includes('..')) {
        res.writeHead(400);
        res.end('bad filename');
        return;
      }
      const filePath = path.join(updatesDir, channel, filename);
      if (!fs.existsSync(filePath)) {
        res.writeHead(404);
        res.end('missing artifact');
        return;
      }
      const raw = fs.readFileSync(filePath);
      res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': raw.length });
      res.end(raw);
      return;
    }

    res.writeHead(404);
    res.end('not found');
  });

  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

async function main() {
  // Clean reset inside ignored updates-staging/local-drill
  fs.rmSync(DRILL_ROOT, { recursive: true, force: true });
  const keysDir = path.join(DRILL_ROOT, 'keys');
  const buildDir = path.join(DRILL_ROOT, 'build');
  const updatesDir = path.join(DRILL_ROOT, 'updates');
  const clientDir = path.join(DRILL_ROOT, 'client-sim');
  const downloadDir = path.join(DRILL_ROOT, 'downloads');

  fs.mkdirSync(buildDir, { recursive: true });
  fs.mkdirSync(clientDir, { recursive: true });

  console.log('[drill] Step 1/6: Generating isolated "test" channel Ed25519 keypair in updates-staging/local-drill/keys/test ...');
  const keys = generateChannelKeypair({ channel: 'test', outDir: keysDir });
  console.log(`        keyId=${keys.keyId}`);
  console.log(`        --dart-define=TUOMENG_UPDATE_PUBKEY=${keys.publicKeyBase64}`);

  console.log('[drill] Step 2/6: Publishing v0.1.0+1 (Windows + Android + iOS metadata) ...');
  const win1 = path.join(buildDir, 'TuoMeng-0.1.0-windows-x64-setup.exe');
  const apk1 = path.join(buildDir, 'TuoMeng-0.1.0-android-universal.apk');
  fs.writeFileSync(win1, JSON.stringify({ product: 'TuoMeng', version: '0.1.0', buildNumber: 1, target: 'windows-x64' }));
  fs.writeFileSync(apk1, JSON.stringify({ product: 'TuoMeng', version: '0.1.0', buildNumber: 1, target: 'android-universal' }));

  const pub1 = await publishRelease({
    channel: 'test',
    updatesDir,
    privateKeyPath: keys.privateKeyPath,
    version: '0.1.0',
    buildNumber: 1,
    notes: 'Local drill baseline 0.1.0+1',
    platforms: {
      'windows-x64': { file: win1, expectedSha256: (await sha256File(win1)).sha256, installerType: 'inno-setup' },
      'android-universal': { file: apk1, expectedSha256: (await sha256File(apk1)).sha256 },
      ios: { distribution: 'testflight', testflightUrl: '', notes: 'TestFlight signing pending' },
    },
  });
  const verify1 = await verifyLocalChannel({ channelDir: pub1.channelDir, pubkey: keys.publicKeyBase64 });
  assert.equal(verify1.ok, true, `v0.1.0+1 verify failed: ${verify1.errors.join('; ')}`);

  // Seed simulated v0.1.0+1 client user config
  const userConfig = {
    serverUrl: 'https://voice.example.com',
    nickname: 'DrillPlayer',
    manualMuted: true,
    pttKey: 'VK_XBUTTON2',
  };
  fs.writeFileSync(path.join(clientDir, 'user-config.json'), JSON.stringify(userConfig, null, 2));

  console.log('[drill] Step 3/6: Publishing v0.1.1+2 atomically (preserving iOS entry & saving rollback backup) ...');
  const win2 = path.join(buildDir, 'TuoMeng-0.1.1-windows-x64-setup.exe');
  const apk2 = path.join(buildDir, 'TuoMeng-0.1.1-android-universal.apk');
  fs.writeFileSync(win2, JSON.stringify({ product: 'TuoMeng', version: '0.1.1', buildNumber: 2, target: 'windows-x64' }));
  fs.writeFileSync(apk2, JSON.stringify({ product: 'TuoMeng', version: '0.1.1', buildNumber: 2, target: 'android-universal' }));

  const pub2 = await publishRelease({
    channel: 'test',
    updatesDir,
    privateKeyPath: keys.privateKeyPath,
    version: '0.1.1',
    buildNumber: 2,
    notes: 'Local drill upgrade 0.1.1+2',
    platforms: {
      'windows-x64': { file: win2, expectedSha256: (await sha256File(win2)).sha256 },
      'android-universal': { file: apk2, expectedSha256: (await sha256File(apk2)).sha256 },
    },
  });
  assert.deepEqual(pub2.preservedPlatforms, ['ios']);

  const server = await startDrillServer(updatesDir);
  try {
    console.log(`[drill] Step 4/6: Running live HTTP upgrade check 0.1.0+1 -> 0.1.1+2 against ${server.baseUrl} ...`);
    const winRes = await checkAndDownloadUpdate({
      baseUrl: server.baseUrl,
      channel: 'test',
      platform: 'windows-x64',
      currentBuildNumber: 1,
      pubkey: keys.publicKeyBase64,
      downloadDir,
    });
    assert.equal(winRes.status, 'update-ready');
    assert.equal(winRes.target.version, '0.1.1');
    assert.equal(winRes.target.buildNumber, 2);

    const apkRes = await checkAndDownloadUpdate({
      baseUrl: server.baseUrl,
      channel: 'test',
      platform: 'android-universal',
      currentBuildNumber: 1,
      pubkey: keys.publicKeyBase64,
      downloadDir,
    });
    assert.equal(apkRes.status, 'update-ready');
    assert.equal(apkRes.target.version, '0.1.1');

    // Verify simulated config remains untouched
    const afterConfig = JSON.parse(fs.readFileSync(path.join(clientDir, 'user-config.json'), 'utf8'));
    assert.deepEqual(afterConfig, userConfig);

    console.log('[drill] Step 5/6: Verifying partial single-platform publish (Windows 0.1.2+3 preserves Android 0.1.1+2) ...');
    const win3 = path.join(buildDir, 'TuoMeng-0.1.2-windows-x64-setup.exe');
    fs.writeFileSync(win3, JSON.stringify({ product: 'TuoMeng', version: '0.1.2', buildNumber: 3, target: 'windows-x64' }));
    const pub3 = await publishRelease({
      channel: 'test',
      updatesDir,
      privateKeyPath: keys.privateKeyPath,
      version: '0.1.2',
      buildNumber: 3,
      notes: 'Windows-only hotfix',
      platforms: { 'windows-x64': { file: win3 } },
    });
    assert.deepEqual(pub3.preservedPlatforms.sort(), ['android-universal', 'ios']);
    const verify3 = await verifyLocalChannel({ channelDir: pub3.channelDir, pubkey: keys.publicKeyBase64 });
    assert.equal(verify3.ok, true);
    assert.equal(verify3.manifest.platforms['windows-x64'].buildNumber, 3);
    assert.equal(verify3.manifest.platforms['android-universal'].buildNumber, 2);

    console.log('[drill] Step 6/6: Scanning published channel directory with hygiene-check --dir ...');
    const hygiene = runHygieneCheck({
      mode: 'dir',
      targetDir: pub3.channelDir,
      privateDenyPath: null,
    });
    assert.equal(hygiene.ok, true, `Published channel hygiene failed: ${JSON.stringify(hygiene.findings)}`);
    console.log(
      `[drill] PASS: 0.1.0+1 -> 0.1.1+2 -> partial 0.1.2+3 verified, user config preserved, ` +
        `published channel hygiene clean (${hygiene.scannedTextFiles} text, ${hygiene.skippedBinaryFiles} binary).`,
    );
  } finally {
    await server.close();
  }
}

main().catch((err) => {
  console.error(`[drill] FAIL: ${err.stack || err.message}`);
  process.exit(1);
});
