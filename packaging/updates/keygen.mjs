#!/usr/bin/env node
/**
 * Generate channel-isolated Ed25519 update signing keypairs (Node.js 24+ native crypto).
 *
 * Strictly separates `test` keys from `friends-beta` / `beta` / `stable` keys,
 * refuses writing private keys into tracked repository directories, and emits
 * the Base64 public key for `--dart-define=TUOMENG_UPDATE_PUBKEY=...`.
 *
 * Usage:
 *   node packaging/updates/keygen.mjs --channel test --out-dir updates-staging/keys
 *   node packaging/updates/keygen.mjs --channel friends-beta --out-dir /path/outside/repo/keys
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';

import {
  assertValidChannel,
  computeKeyFingerprint,
  exportRawPublicKeyBase64,
  exportSpkiPublicKeyBase64,
} from './crypto-utils.mjs';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(SCRIPT_DIR, '..', '..');

const IGNORED_REPO_SUBDIRS = [
  'updates-staging',
  'updates-data',
  'deploy/local',
  'secrets',
];

function isSafeKeyOutputDir(absOutDir, repoRoot = REPO_ROOT) {
  const rel = path.relative(repoRoot, absOutDir);
  // Outside the repository root is always safe
  if (rel.startsWith('..') || path.isAbsolute(rel)) {
    return true;
  }
  const norm = rel.replace(/\\/g, '/');
  return IGNORED_REPO_SUBDIRS.some((prefix) => norm === prefix || norm.startsWith(`${prefix}/`));
}

/**
 * Generates an Ed25519 keypair into `<outDir>/<channel>/`.
 */
export function generateChannelKeypair({
  channel,
  outDir,
  force = false,
  repoRoot = REPO_ROOT,
}) {
  assertValidChannel(channel);
  if (!outDir) {
    throw new Error('--out-dir is required (must be outside repo or inside a .gitignore ignored dir)');
  }

  const absOutDir = path.resolve(outDir);
  if (!isSafeKeyOutputDir(absOutDir, repoRoot)) {
    throw new Error(
      'Refusing to generate private signing keys inside a tracked repository directory. ' +
        'Use an external directory or a .gitignore ignored directory (e.g. updates-staging/keys, deploy/local/keys, secrets/).',
    );
  }

  const channelKeyDir = path.join(absOutDir, channel);
  const privateKeyPath = path.join(channelKeyDir, `update-signing-${channel}.ed25519.key`);
  const publicKeyPath = path.join(channelKeyDir, `update-signing-${channel}.pub.txt`);
  const metaPath = path.join(channelKeyDir, 'key-meta.json');

  if (!force && fs.existsSync(privateKeyPath)) {
    throw new Error(
      `Private key already exists at ${privateKeyPath}. Pass --force only if you intentionally want to rotate/overwrite it.`,
    );
  }

  fs.mkdirSync(channelKeyDir, { recursive: true });

  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  const privateKeyPem = privateKey.export({ type: 'pkcs8', format: 'pem' });
  const publicKeyBase64 = exportRawPublicKeyBase64(publicKey);
  const publicKeySpkiBase64 = exportSpkiPublicKeyBase64(publicKey);
  const keyId = `${channel}-${computeKeyFingerprint(publicKey)}`;

  fs.writeFileSync(privateKeyPath, privateKeyPem, { encoding: 'utf8', mode: 0o600 });
  fs.writeFileSync(publicKeyPath, `${publicKeyBase64}\n`, { encoding: 'utf8', mode: 0o644 });

  const meta = {
    schemaVersion: 1,
    channel,
    keyId,
    algorithm: 'Ed25519',
    publicKeyFormat: 'raw-32byte-base64',
    publicKeyBase64,
    publicKeySpkiBase64,
    createdAt: new Date().toISOString(),
    isolationPolicy:
      channel === 'test'
        ? 'TEST-ONLY KEY: never use for friends-beta or stable releases'
        : `RELEASE KEY (${channel}): keep private key offline / in CI secrets; never mix with test channel`,
  };
  fs.writeFileSync(metaPath, `${JSON.stringify(meta, null, 2)}\n`, { encoding: 'utf8', mode: 0o644 });

  return {
    channel,
    keyId,
    channelKeyDir,
    privateKeyPath,
    publicKeyPath,
    metaPath,
    publicKeyBase64,
    publicKeySpkiBase64,
  };
}

function parseCliArgs(argv) {
  let channel = null;
  let outDir = null;
  let force = false;
  let json = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--channel') {
      channel = argv[++i];
    } else if (arg === '--out-dir') {
      outDir = argv[++i];
    } else if (arg === '--force') {
      force = true;
    } else if (arg === '--json') {
      json = true;
    } else if (arg === '-h' || arg === '--help') {
      console.log(
        [
          'Usage: node packaging/updates/keygen.mjs --channel <test|friends-beta|beta|stable> --out-dir <dir> [--force] [--json]',
          '',
          'Generates a channel-isolated Ed25519 keypair. Private keys are refused inside tracked repo paths.',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return { channel, outDir, force, json };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    const opts = parseCliArgs(process.argv.slice(2));
    const result = generateChannelKeypair(opts);
    if (opts.json) {
      console.log(JSON.stringify(result, null, 2));
    } else {
      console.log(`[keygen] Generated Ed25519 keypair for channel "${result.channel}" (keyId: ${result.keyId})`);
      console.log(`  Public key (raw 32-byte Base64): ${result.publicKeyBase64}`);
      console.log(`  Flutter build flag: --dart-define=TUOMENG_UPDATE_PUBKEY=${result.publicKeyBase64}`);
      console.log(`  Private key saved (NEVER commit): ${path.basename(result.privateKeyPath)}`);
    }
  } catch (err) {
    console.error(`[keygen] ERROR: ${err.message}`);
    process.exit(1);
  }
}
