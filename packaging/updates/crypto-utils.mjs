/**
 * Shared zero-dependency Ed25519, SHA-256, and atomic-write utilities
 * for TuoMeng self-hosted update signing & verification (Node.js 24+).
 *
 * Wire convention (aligned with docs/protocol-v1.md Section 4 & Dart `cryptography`):
 * - Public key (TUOMENG_UPDATE_PUBKEY): raw 32-byte Ed25519 key in standard Base64 (44 chars).
 *   Verifiers also transparently accept 44-byte SPKI DER Base64 or PEM.
 * - Manifest signature (manifest.sig / X-TuoMeng-Manifest-Signature):
 *   standard Base64 (64 bytes) Ed25519 signature over exact raw manifest.json bytes.
 * - File signature (fileSignatureEd25519):
 *   standard Base64 (64 bytes) Ed25519 signature over exact raw installer file bytes.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
export const ED25519_PKCS8_PREFIX = Buffer.from('302e020100300506032b657004220420', 'hex');

export const VALID_CHANNEL_RE = /^[a-z0-9][a-z0-9-]{0,31}$/;
export const VALID_FILENAME_RE = /^[A-Za-z0-9._-]+$/;

export function assertValidChannel(channel) {
  if (typeof channel !== 'string' || !VALID_CHANNEL_RE.test(channel) ||
      !['stable', 'beta', 'test', 'friends-beta'].includes(channel)) {
    throw new Error(`Invalid channel "${channel}"; expected stable, beta, test or friends-beta`);
  }
}

export function assertValidFilename(filename) {
  if (
    typeof filename !== 'string' ||
    !VALID_FILENAME_RE.test(filename) ||
    filename === '.' ||
    filename === '..' ||
    filename.includes('..')
  ) {
    throw new Error(`Invalid artifact filename "${filename}"; only [A-Za-z0-9._-] without ".." allowed`);
  }
}

export function exportRawPublicKeyBase64(publicKey) {
  const spki = publicKey.export({ type: 'spki', format: 'der' });
  if (spki.length !== ED25519_SPKI_PREFIX.length + 32) {
    throw new Error(`Unexpected Ed25519 SPKI DER length: ${spki.length}`);
  }
  return spki.subarray(spki.length - 32).toString('base64');
}

export function exportSpkiPublicKeyBase64(publicKey) {
  return publicKey.export({ type: 'spki', format: 'der' }).toString('base64');
}

export function parseEd25519PublicKey(input) {
  if (!input) {
    throw new Error('Missing Ed25519 public key');
  }
  if (input instanceof crypto.KeyObject) {
    return input;
  }
  const normalized = String(input).replace(/\r\n/g, '\n').trim();
  if (normalized.startsWith('-----BEGIN PUBLIC KEY-----')) {
    return crypto.createPublicKey(normalized);
  }
  const buf = Buffer.from(normalized.replace(/\s+/g, ''), 'base64');
  if (buf.length === 32) {
    const spki = Buffer.concat([ED25519_SPKI_PREFIX, buf]);
    return crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
  }
  if (buf.length === 44 && buf.subarray(0, 12).equals(ED25519_SPKI_PREFIX)) {
    return crypto.createPublicKey({ key: buf, format: 'der', type: 'spki' });
  }
  const maybePem = buf.toString('utf8').replace(/\r\n/g, '\n').trim();
  if (maybePem.startsWith('-----BEGIN PUBLIC KEY-----')) {
    return crypto.createPublicKey(maybePem);
  }
  throw new Error(
    `Unsupported Ed25519 public key format (decoded ${buf.length} bytes; expected 32-byte raw Base64, 44-byte SPKI Base64, or PEM)`,
  );
}

export function parseEd25519PrivateKey(input) {
  if (!input) {
    throw new Error('Missing Ed25519 private key');
  }
  if (input instanceof crypto.KeyObject) {
    return input;
  }
  const normalized = String(input).replace(/\r\n/g, '\n').trim();
  if (normalized.startsWith('-----BEGIN')) {
    return crypto.createPrivateKey(normalized);
  }
  const buf = Buffer.from(normalized.replace(/\s+/g, ''), 'base64');
  if (buf.length === 32) {
    const pkcs8 = Buffer.concat([ED25519_PKCS8_PREFIX, buf]);
    return crypto.createPrivateKey({ key: pkcs8, format: 'der', type: 'pkcs8' });
  }
  if (buf.length === 48 && buf.subarray(0, 16).equals(ED25519_PKCS8_PREFIX)) {
    return crypto.createPrivateKey({ key: buf, format: 'der', type: 'pkcs8' });
  }
  const maybePem = buf.toString('utf8').replace(/\r\n/g, '\n').trim();
  if (maybePem.startsWith('-----BEGIN')) {
    return crypto.createPrivateKey(maybePem);
  }
  throw new Error(
    `Unsupported Ed25519 private key format (decoded ${buf.length} bytes; expected PEM, 48-byte PKCS#8 Base64, or 32-byte seed Base64)`,
  );
}

export function loadPublicKeyFromArg(pubkeyOrPath) {
  if (!pubkeyOrPath) {
    throw new Error('Public key value or path is required');
  }
  if (fs.existsSync(pubkeyOrPath) && fs.statSync(pubkeyOrPath).isFile()) {
    const raw = fs.readFileSync(pubkeyOrPath, 'utf8').trim();
    if (raw.startsWith('{')) {
      const parsed = JSON.parse(raw);
      return parseEd25519PublicKey(parsed.publicKeyBase64 || parsed.publicKeySpkiBase64);
    }
    return parseEd25519PublicKey(raw);
  }
  return parseEd25519PublicKey(pubkeyOrPath);
}

export function loadPrivateKeyFromFileOrEnv(privateKeyPath, envValue) {
  let keyText = null;
  let metaPath = null;
  if (privateKeyPath) {
    if (!fs.existsSync(privateKeyPath)) {
      throw new Error(`Private key file does not exist: ${privateKeyPath}`);
    }
    keyText = fs.readFileSync(privateKeyPath, 'utf8');
    const candidateMeta = path.join(path.dirname(path.resolve(privateKeyPath)), 'key-meta.json');
    if (fs.existsSync(candidateMeta)) {
      metaPath = candidateMeta;
    }
  } else if (envValue) {
    keyText = envValue;
  } else {
    throw new Error('Provide --private-key <path> or set TUOMENG_UPDATE_SIGNING_PRIVATE_KEY');
  }

  const privateKey = parseEd25519PrivateKey(keyText);
  const publicKey = crypto.createPublicKey(privateKey);
  let keyMeta = null;
  if (metaPath) {
    try {
      keyMeta = JSON.parse(fs.readFileSync(metaPath, 'utf8'));
    } catch {
      keyMeta = null;
    }
  }
  return { privateKey, publicKey, keyMeta, metaPath };
}

export function sha256Buffer(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

export async function sha256File(filePath) {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    let sizeBytes = 0;
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => {
      sizeBytes += chunk.length;
      hash.update(chunk);
    });
    stream.on('error', reject);
    stream.on('end', () => {
      resolve({ sha256: hash.digest('hex'), sizeBytes });
    });
  });
}

export function signBytesEd25519(bytes, privateKey) {
  return crypto.sign(null, bytes, privateKey).toString('base64');
}

export function verifyBytesEd25519(bytes, signatureBase64, publicKey) {
  if (!signatureBase64 || typeof signatureBase64 !== 'string') return false;
  let sigBuf;
  try {
    sigBuf = Buffer.from(signatureBase64.trim(), 'base64');
  } catch {
    return false;
  }
  if (sigBuf.length !== 64) return false;
  try {
    return crypto.verify(null, bytes, publicKey, sigBuf);
  } catch {
    return false;
  }
}

export function computeKeyFingerprint(publicKey) {
  const raw = Buffer.from(exportRawPublicKeyBase64(publicKey), 'base64');
  return crypto.createHash('sha256').update(raw).digest('hex').slice(0, 16);
}

/**
 * Writes data to a sibling temp file, fsyncs, and atomically renames into place.
 */
export function atomicWriteFileSync(destPath, data) {
  const dir = path.dirname(destPath);
  fs.mkdirSync(dir, { recursive: true });
  const nonce = crypto.randomBytes(6).toString('hex');
  const tmpPath = path.join(dir, `.${path.basename(destPath)}.tmp.${process.pid}.${nonce}`);
  let fd;
  try {
    fd = fs.openSync(tmpPath, 'w', 0o644);
    const buf = Buffer.isBuffer(data) ? data : Buffer.from(String(data), 'utf8');
    fs.writeSync(fd, buf, 0, buf.length, 0);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, destPath);
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore close error
      }
    }
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch {
      // ignore cleanup error
    }
    throw err;
  }
}

/**
 * Copies a source file to a sibling temp file, fsyncs, verifies SHA-256 on disk,
 * and atomically renames into destination.
 */
export async function atomicCopyAndVerifyFile(srcPath, destPath, expectedSha256) {
  const dir = path.dirname(destPath);
  fs.mkdirSync(dir, { recursive: true });
  const nonce = crypto.randomBytes(6).toString('hex');
  const tmpPath = path.join(dir, `.${path.basename(destPath)}.staging.${process.pid}.${nonce}`);
  try {
    fs.copyFileSync(srcPath, tmpPath);
    const fd = fs.openSync(tmpPath, 'r+');
    try {
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    const stagedHash = await sha256File(tmpPath);
    if (stagedHash.sha256 !== expectedSha256.toLowerCase()) {
      throw new Error(
        `Staged file SHA-256 mismatch for ${path.basename(destPath)}: expected ${expectedSha256}, got ${stagedHash.sha256}`,
      );
    }
    fs.renameSync(tmpPath, destPath);
    const finalHash = await sha256File(destPath);
    if (finalHash.sha256 !== expectedSha256.toLowerCase()) {
      throw new Error(
        `Post-rename SHA-256 mismatch for ${path.basename(destPath)}: expected ${expectedSha256}, got ${finalHash.sha256}`,
      );
    }
    return finalHash;
  } catch (err) {
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch {
      // ignore cleanup error
    }
    throw err;
  }
}
