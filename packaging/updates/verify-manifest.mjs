#!/usr/bin/env node
/**
 * Independent Ed25519 manifest & artifact SHA-256 / signature verifier for TuoMeng.
 *
 * Supports:
 *   1. Local channel directory verification (`--channel-dir <dir> --pubkey <b64|file>`)
 *   2. Remote HTTP update server verification (`--manifest-url <url> --pubkey <b64|file>`)
 *   3. Safe client update-check & verified download helper (non-blocking on outages,
 *      immediate temp-file cleanup on tamper/hash/signature mismatch, in-call guard).
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { isWindowsInstaller } from './windows-installer.mjs';

import {
  assertValidFilename,
  loadPublicKeyFromArg,
  sha256File,
  verifyBytesEd25519,
} from './crypto-utils.mjs';

function validateManifestStructure(manifest) {
  const errors = [];
  if (!manifest || typeof manifest !== 'object') {
    return ['Manifest JSON root must be an object'];
  }
  if (manifest.schemaVersion !== 1) {
    errors.push(`Unsupported schemaVersion: ${manifest.schemaVersion}`);
  }
  if (typeof manifest.channel !== 'string' || !manifest.channel) {
    errors.push('Missing manifest.channel');
  }
  if (!manifest.platforms || typeof manifest.platforms !== 'object') {
    errors.push('Missing manifest.platforms object');
  }
  return errors;
}

function extractFilenameFromUrl(urlPath) {
  if (typeof urlPath !== 'string' || !urlPath) return null;
  const clean = urlPath.split('?')[0].split('#')[0];
  const base = path.posix.basename(clean);
  return base || null;
}

/**
 * Verifies a local channel directory: manifest.json raw bytes against manifest.sig,
 * plus every binary platform entry's SHA-256, sizeBytes, and fileSignatureEd25519.
 */
export async function verifyLocalChannel({ channelDir, pubkey }) {
  const absDir = path.resolve(channelDir);
  const publicKey = loadPublicKeyFromArg(pubkey);
  const errors = [];
  const checkedPlatforms = [];

  const manifestPath = path.join(absDir, 'manifest.json');
  const sigPath = path.join(absDir, 'manifest.sig');

  if (!fs.existsSync(manifestPath)) {
    return { ok: false, errors: [`Missing manifest.json in ${absDir}`], checkedPlatforms };
  }
  if (!fs.existsSync(sigPath)) {
    return { ok: false, errors: [`Missing manifest.sig in ${absDir}`], checkedPlatforms };
  }

  const manifestBytes = fs.readFileSync(manifestPath);
  const manifestSig = fs.readFileSync(sigPath, 'utf8').trim();

  if (!verifyBytesEd25519(manifestBytes, manifestSig, publicKey)) {
    return {
      ok: false,
      errors: ['Manifest Ed25519 signature verification FAILED (manifest tampered or wrong public key)'],
      checkedPlatforms,
    };
  }

  let manifest;
  try {
    manifest = JSON.parse(manifestBytes.toString('utf8'));
  } catch (err) {
    return { ok: false, errors: [`Manifest JSON parse error: ${err.message}`], checkedPlatforms };
  }

  errors.push(...validateManifestStructure(manifest));
  if (errors.length > 0) {
    return { ok: false, errors, manifest, checkedPlatforms };
  }

  for (const [platformKey, entry] of Object.entries(manifest.platforms)) {
    if (platformKey.startsWith('windows') && !isWindowsInstaller(entry)) {
      errors.push(`[${platformKey}] Windows requires an Inno Setup installer`);
      continue;
    }
    if (entry.distribution === 'testflight' && !entry.url) {
      checkedPlatforms.push({ platform: platformKey, version: entry.version, buildNumber: entry.buildNumber, kind: 'metadata' });
      continue;
    }

    const filename = extractFilenameFromUrl(entry.url);
    try {
      assertValidFilename(filename);
    } catch (err) {
      errors.push(`[${platformKey}] ${err.message}`);
      continue;
    }

    const artifactPath = path.join(absDir, filename);
    if (!fs.existsSync(artifactPath)) {
      errors.push(`[${platformKey}] Referenced artifact missing on disk: ${filename}`);
      continue;
    }

    const actual = await sha256File(artifactPath);
    if (actual.sha256 !== String(entry.sha256 || '').toLowerCase()) {
      errors.push(`[${platformKey}] SHA-256 mismatch for ${filename}: manifest=${entry.sha256}, actual=${actual.sha256}`);
      continue;
    }
    if (entry.sizeBytes !== undefined && actual.sizeBytes !== entry.sizeBytes) {
      errors.push(`[${platformKey}] sizeBytes mismatch for ${filename}: manifest=${entry.sizeBytes}, actual=${actual.sizeBytes}`);
      continue;
    }

    const fileBytes = fs.readFileSync(artifactPath);
    if (!verifyBytesEd25519(fileBytes, entry.fileSignatureEd25519, publicKey)) {
      errors.push(`[${platformKey}] Ed25519 file signature verification FAILED for ${filename}`);
      continue;
    }

    checkedPlatforms.push({
      platform: platformKey,
      version: entry.version,
      buildNumber: entry.buildNumber,
      filename,
      sha256: actual.sha256,
      sizeBytes: actual.sizeBytes,
      kind: 'verified-binary',
    });
  }

  return {
    ok: errors.length === 0,
    channel: manifest.channel,
    manifest,
    checkedPlatforms,
    errors,
  };
}

/**
 * Fetches manifest over HTTP, verifies X-TuoMeng-Manifest-Signature on exact raw bytes,
 * optionally downloads & verifies a platform artifact (deleting temp file on any error).
 * Safe-degrades without throwing unhandled errors on network/server failure.
 */
export async function checkAndDownloadUpdate({
  baseUrl,
  channel = 'test',
  platform = 'windows-x64',
  currentBuildNumber = 0,
  pubkey,
  downloadDir = null,
  inActiveCall = false,
  timeoutMs = 5000,
}) {
  let publicKey;
  try {
    publicKey = loadPublicKeyFromArg(pubkey);
  } catch (err) {
    return {
      status: 'error',
      reason: 'invalid-pubkey',
      message: err.message,
      canStartApp: true,
      blocked: false,
    };
  }

  const normalizedBase = baseUrl.replace(/\/+$/, '');
  const manifestUrl = `${normalizedBase}/api/v1/updates/manifest?channel=${encodeURIComponent(channel)}`;

  let response;
  let manifestBytes;
  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      response = await fetch(manifestUrl, { signal: controller.signal });
      manifestBytes = Buffer.from(await response.arrayBuffer());
    } finally {
      clearTimeout(timer);
    }
  } catch (err) {
    return {
      status: 'degraded',
      reason: err.name === 'AbortError' ? 'timeout' : 'network-unavailable',
      message: err.message,
      canStartApp: true,
      blocked: false,
    };
  }

  if (!response.ok) {
    return {
      status: 'degraded',
      reason: `http-${response.status}`,
      message: `Update server returned HTTP ${response.status}`,
      canStartApp: true,
      blocked: false,
    };
  }

  const sigHeader = response.headers.get('x-tuomeng-manifest-signature');
  if (!sigHeader || !verifyBytesEd25519(manifestBytes, sigHeader, publicKey)) {
    return {
      status: 'rejected',
      reason: 'manifest-signature-invalid',
      message: 'Manifest Ed25519 signature verification failed',
      canStartApp: true,
      blocked: false,
    };
  }

  let manifest;
  try {
    manifest = JSON.parse(manifestBytes.toString('utf8'));
  } catch (err) {
    return {
      status: 'rejected',
      reason: 'manifest-json-invalid',
      message: err.message,
      canStartApp: true,
      blocked: false,
    };
  }

  const structureErrors = validateManifestStructure(manifest);
  if (structureErrors.length > 0) {
    return {
      status: 'rejected',
      reason: 'manifest-schema-invalid',
      message: structureErrors.join('; '),
      canStartApp: true,
      blocked: false,
    };
  }

  const target = manifest.platforms[platform];
  if (!target) {
    return {
      status: 'no-platform-entry',
      manifest,
      canStartApp: true,
      blocked: false,
    };
  }

  if (platform.startsWith('windows') && !isWindowsInstaller(target)) {
    return {
      status: 'rejected',
      reason: 'windows-installer-required',
      message: 'Windows requires an Inno Setup installer',
      canStartApp: true,
      blocked: false,
    };
  }

  if (Number(target.buildNumber) <= Number(currentBuildNumber)) {
    return {
      status: 'up-to-date',
      manifest,
      target,
      canStartApp: true,
      blocked: false,
    };
  }

  if (target.distribution === 'testflight' && !target.url) {
    return {
      status: 'external-update',
      manifest,
      target,
      canStartApp: true,
      blocked: false,
    };
  }

  const filename = extractFilenameFromUrl(target.url);
  assertValidFilename(filename);

  const downloadUrl = target.url.startsWith('http://') || target.url.startsWith('https://')
    ? target.url
    : `${normalizedBase}${target.url.startsWith('/') ? '' : '/'}${target.url}`;

  const outDir = downloadDir || fs.mkdtempSync(path.join(os.tmpdir(), 'tuomeng-upd-'));
  fs.mkdirSync(outDir, { recursive: true });
  const tempPath = path.join(outDir, `${filename}.download.${crypto.randomBytes(4).toString('hex')}`);

  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    let dlRes;
    let fileBytes;
    try {
      dlRes = await fetch(downloadUrl, { signal: controller.signal });
      if (!dlRes.ok) {
        return {
          status: 'degraded',
          reason: `download-http-${dlRes.status}`,
          message: `Artifact download failed with HTTP ${dlRes.status}`,
          canStartApp: true,
          blocked: false,
        };
      }
      fileBytes = Buffer.from(await dlRes.arrayBuffer());
    } finally {
      clearTimeout(timer);
    }

    fs.writeFileSync(tempPath, fileBytes);
    const actual = await sha256File(tempPath);

    if (actual.sha256 !== String(target.sha256 || '').toLowerCase()) {
      fs.unlinkSync(tempPath);
      return {
        status: 'rejected',
        reason: 'artifact-sha256-mismatch',
        message: `Downloaded file SHA-256 mismatch; temporary file deleted`,
        tempFilePath: tempPath,
        tempFileDeleted: !fs.existsSync(tempPath),
        canStartApp: true,
        blocked: false,
      };
    }

    if (target.sizeBytes !== undefined && actual.sizeBytes !== target.sizeBytes) {
      fs.unlinkSync(tempPath);
      return {
        status: 'rejected',
        reason: 'artifact-size-mismatch',
        message: `Downloaded file size mismatch; temporary file deleted`,
        tempFilePath: tempPath,
        tempFileDeleted: !fs.existsSync(tempPath),
        canStartApp: true,
        blocked: false,
      };
    }

    if (!verifyBytesEd25519(fileBytes, target.fileSignatureEd25519, publicKey)) {
      fs.unlinkSync(tempPath);
      return {
        status: 'rejected',
        reason: 'artifact-signature-invalid',
        message: 'Downloaded file Ed25519 signature verification failed; temporary file deleted',
        tempFilePath: tempPath,
        tempFileDeleted: !fs.existsSync(tempPath),
        canStartApp: true,
        blocked: false,
      };
    }

    const verifiedPath = path.join(outDir, filename);
    fs.renameSync(tempPath, verifiedPath);

    if (inActiveCall) {
      return {
        status: 'deferred-in-call',
        deferredReason: 'active-call',
        manifest,
        target,
        verifiedPath,
        canStartApp: true,
        blocked: false,
      };
    }

    return {
      status: 'update-ready',
      manifest,
      target,
      verifiedPath,
      canStartApp: true,
      blocked: false,
    };
  } catch (err) {
    if (fs.existsSync(tempPath)) {
      try {
        fs.unlinkSync(tempPath);
      } catch {
        // ignore
      }
    }
    return {
      status: 'degraded',
      reason: err.name === 'AbortError' ? 'download-timeout' : 'download-error',
      message: err.message,
      canStartApp: true,
      blocked: false,
    };
  }
}

function parseCliArgs(argv) {
  const opts = { json: false };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--channel-dir') opts.channelDir = argv[++i];
    else if (arg === '--base-url') opts.baseUrl = argv[++i];
    else if (arg === '--channel') opts.channel = argv[++i];
    else if (arg === '--platform') opts.platform = argv[++i];
    else if (arg === '--pubkey') opts.pubkey = argv[++i];
    else if (arg === '--download-dir') opts.downloadDir = argv[++i];
    else if (arg === '--json') opts.json = true;
    else if (arg === '-h' || arg === '--help') {
      console.log(
        [
          'Usage:',
          '  Local:  node packaging/updates/verify-manifest.mjs --channel-dir <dir> --pubkey <base64|file>',
          '  Remote: node packaging/updates/verify-manifest.mjs --base-url <url> --channel <ch> --platform <plat> --pubkey <base64|file>',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return opts;
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    const opts = parseCliArgs(process.argv.slice(2));
    if (opts.channelDir) {
      const res = await verifyLocalChannel({ channelDir: opts.channelDir, pubkey: opts.pubkey });
      if (opts.json) {
        console.log(JSON.stringify(res, null, 2));
      } else if (res.ok) {
        console.log(
          `[verify-manifest] PASS channel="${res.channel}" (${res.checkedPlatforms.length} platform entries verified)`,
        );
      } else {
        console.error('[verify-manifest] FAIL:');
        for (const e of res.errors) console.error(`  - ${e}`);
      }
      process.exit(res.ok ? 0 : 1);
    } else if (opts.baseUrl) {
      const res = await checkAndDownloadUpdate({
        baseUrl: opts.baseUrl,
        channel: opts.channel || 'test',
        platform: opts.platform || 'windows-x64',
        currentBuildNumber: 0,
        pubkey: opts.pubkey,
        downloadDir: opts.downloadDir,
      });
      if (opts.json) {
        console.log(JSON.stringify(res, null, 2));
      } else {
        console.log(`[verify-manifest] Remote check status="${res.status}"`);
      }
      process.exit(res.status === 'update-ready' || res.status === 'up-to-date' ? 0 : 1);
    } else {
      throw new Error('Provide either --channel-dir <dir> or --base-url <url>');
    }
  } catch (err) {
    console.error(`[verify-manifest] ERROR: ${err.message}`);
    process.exit(2);
  }
}
