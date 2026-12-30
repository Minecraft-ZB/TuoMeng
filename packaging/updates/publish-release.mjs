#!/usr/bin/env node
/**
 * Atomic, platform-preserving self-hosted update publisher for TuoMeng.
 *
 * Pipeline:
 *   1. Enforce channel-key isolation (blocks test key <-> friends-beta/stable cross-use).
 *   2. Verify source artifact existence and SHA-256 (against expected hash if provided).
 *   3. Stage artifacts to target channel dir, fsync, re-verify SHA-256 on disk,
 *      atomically move into place, and sign raw artifact bytes with Ed25519.
 *   4. Preserve untouched platforms' last good versions, excluding retired Windows archives.
 *   5. Sign exact raw manifest.json bytes to manifest.sig, self-verify, back up previous
 *      manifest as manifest.prev.json/sig for instant rollback, and atomically swap.
 */

import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { isWindowsInstaller, windowsInstallerName } from './windows-installer.mjs';

import {
  assertValidChannel,
  assertValidFilename,
  atomicCopyAndVerifyFile,
  atomicWriteFileSync,
  loadPrivateKeyFromFileOrEnv,
  sha256File,
  signBytesEd25519,
  verifyBytesEd25519,
} from './crypto-utils.mjs';

const DEFAULT_ANDROID_APP_ID = 'io.github.minecraftzb.tuomeng';
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;

function assertChannelKeyIsolation(targetChannel, keyMeta) {
  if (!keyMeta || !keyMeta.channel) return;
  if (keyMeta.channel !== targetChannel) {
    throw new Error(
      `Channel key isolation violation: key belongs to channel "${keyMeta.channel}" ` +
        `(keyId: ${keyMeta.keyId || 'unknown'}) and cannot sign channel "${targetChannel}". ` +
        'Test and friends-beta/stable signing keys must remain strictly separated.',
    );
  }
}

function readExistingManifest(channelDir) {
  const manifestPath = path.join(channelDir, 'manifest.json');
  if (!fs.existsSync(manifestPath)) {
    return null;
  }
  const raw = fs.readFileSync(manifestPath, 'utf8');
  const parsed = JSON.parse(raw);
  if (!parsed || typeof parsed !== 'object' || typeof parsed.platforms !== 'object') {
    throw new Error(`Existing manifest at ${manifestPath} is malformed`);
  }
  return parsed;
}

function backupPreviousManifest(channelDir) {
  const manifestPath = path.join(channelDir, 'manifest.json');
  const sigPath = path.join(channelDir, 'manifest.sig');
  if (fs.existsSync(manifestPath)) {
    atomicWriteFileSync(path.join(channelDir, 'manifest.prev.json'), fs.readFileSync(manifestPath));
  }
  if (fs.existsSync(sigPath)) {
    atomicWriteFileSync(path.join(channelDir, 'manifest.prev.sig'), fs.readFileSync(sigPath));
  }
}

/**
 * Publishes one or more platform artifacts atomically to `<updatesDir>/<channel>/`.
 *
 * @param {object} options
 * @param {string} options.channel - Release channel (e.g. "test", "beta", "friends-beta", "stable")
 * @param {string} options.updatesDir - Root directory serving update channels
 * @param {string} [options.privateKeyPath] - Path to Ed25519 private key file
 * @param {string} [options.privateKeyEnv] - Raw Ed25519 private key (PEM or Base64)
 * @param {object} [options.keyMeta] - Optional key metadata for channel-isolation check
 * @param {string} options.version - SemVer string (e.g. "0.1.1")
 * @param {number} options.buildNumber - Monotonic integer build number (e.g. 2)
 * @param {number} [options.minSupportedBuild=1]
 * @param {boolean} [options.mandatory=false]
 * @param {string} [options.notes=""]
 * @param {string} [options.urlPrefix] - Download URL prefix (defaults to /api/v1/updates/downloads/<channel>)
 * @param {object} options.platforms - Map of platform key -> spec
 *   - "windows-x64": { file, filename?, expectedSha256?, installerType?, notes?, mandatory?, minSupportedBuild?, version?, buildNumber? }
 *   - "android-universal": { file, filename?, expectedSha256?, applicationId?, signingCertSha256?, notes?, mandatory?, minSupportedBuild?, version?, buildNumber? }
 *   - "ios": { distribution?, testflightUrl?, notes?, version?, buildNumber? }
 */
export async function publishRelease(options) {
  const {
    channel,
    updatesDir,
    privateKeyPath,
    privateKeyEnv = process.env.TUOMENG_UPDATE_SIGNING_PRIVATE_KEY,
    version,
    buildNumber,
    minSupportedBuild = 1,
    mandatory = false,
    notes = '',
    platforms = {},
  } = options;

  assertValidChannel(channel);
  if (!updatesDir) throw new Error('updatesDir is required');
  if (!version || !SEMVER_RE.test(version)) {
    throw new Error(`Invalid SemVer version "${version}"`);
  }
  const parsedBuild = Number(buildNumber);
  if (!Number.isInteger(parsedBuild) || parsedBuild < 1) {
    throw new Error(`Invalid buildNumber "${buildNumber}"; expected positive integer`);
  }

  const platformEntries = Object.entries(platforms).filter(([, spec]) => spec != null);
  if (platformEntries.length === 0) {
    throw new Error('At least one platform artifact or metadata entry must be supplied');
  }

  const loaded = loadPrivateKeyFromFileOrEnv(privateKeyPath, privateKeyEnv);
  const effectiveKeyMeta = options.keyMeta || loaded.keyMeta;
  assertChannelKeyIsolation(channel, effectiveKeyMeta);

  const absUpdatesDir = path.resolve(updatesDir);
  const channelDir = path.join(absUpdatesDir, channel);
  fs.mkdirSync(channelDir, { recursive: true });

  const urlPrefix = (options.urlPrefix || `/api/v1/updates/downloads/${channel}`).replace(/\/+$/, '');

  // Step 1: Pre-flight verify ALL source files & expected hashes BEFORE mutating channelDir
  const preparedArtifacts = [];
  for (const [platformKey, spec] of platformEntries) {
    if (platformKey === 'ios' && !spec.file) {
      preparedArtifacts.push({ platformKey, spec, isMetadataOnly: true });
      continue;
    }

    if (!spec.file) {
      throw new Error(`Platform "${platformKey}" requires a "file" path`);
    }
    const srcPath = path.resolve(spec.file);
    if (!fs.existsSync(srcPath) || !fs.statSync(srcPath).isFile()) {
      throw new Error(`Artifact file for "${platformKey}" does not exist: ${srcPath}`);
    }
    const filename = spec.filename || path.basename(srcPath);
    assertValidFilename(filename);
    if (platformKey.startsWith('windows')) {
      const expected = windowsInstallerName(spec.version || version);
      if (platformKey !== 'windows-x64' || filename !== expected || path.basename(srcPath) !== expected ||
          (spec.installerType !== undefined && spec.installerType !== 'inno-setup')) {
        throw new Error(`Windows requires the Inno Setup installer ${expected}`);
      }
    }

    const srcHash = await sha256File(srcPath);
    if (srcHash.sizeBytes === 0) {
      throw new Error(`Artifact file for "${platformKey}" is empty: ${filename}`);
    }
    if (spec.expectedSha256) {
      const normalizedExpected = spec.expectedSha256.trim().toLowerCase();
      if (srcHash.sha256 !== normalizedExpected) {
        throw new Error(
          `Pre-flight SHA-256 mismatch for "${platformKey}" (${filename}): ` +
            `expected ${normalizedExpected}, got ${srcHash.sha256}`,
        );
      }
    }

    preparedArtifacts.push({
      platformKey,
      spec,
      isMetadataOnly: false,
      srcPath,
      filename,
      sourceSha256: srcHash.sha256,
      sourceSizeBytes: srcHash.sizeBytes,
    });
  }

  // Step 2: Copy & re-verify on-disk files, compute Ed25519 signatures over exact disk bytes
  const updatedPlatformRecords = {};
  for (const item of preparedArtifacts) {
    const entryVersion = item.spec.version || version;
    const entryBuild = item.spec.buildNumber !== undefined ? Number(item.spec.buildNumber) : parsedBuild;
    const entryNotes = item.spec.notes !== undefined ? item.spec.notes : notes;

    if (item.isMetadataOnly) {
      updatedPlatformRecords[item.platformKey] = {
        version: entryVersion,
        buildNumber: entryBuild,
        notes: entryNotes || '通过 TestFlight 分发',
        distribution: item.spec.distribution || 'testflight',
        testflightUrl: item.spec.testflightUrl || '',
      };
      continue;
    }

    const destPath = path.join(channelDir, item.filename);
    const verifiedDisk = await atomicCopyAndVerifyFile(item.srcPath, destPath, item.sourceSha256);

    const diskBytes = fs.readFileSync(destPath);
    const fileSignatureEd25519 = signBytesEd25519(diskBytes, loaded.privateKey);
    if (!verifyBytesEd25519(diskBytes, fileSignatureEd25519, loaded.publicKey)) {
      throw new Error(`Self-verification of file signature failed for ${item.filename}`);
    }

    const baseRecord = {
      version: entryVersion,
      buildNumber: entryBuild,
      minSupportedBuild:
        item.spec.minSupportedBuild !== undefined ? Number(item.spec.minSupportedBuild) : Number(minSupportedBuild),
      mandatory: item.spec.mandatory !== undefined ? Boolean(item.spec.mandatory) : Boolean(mandatory),
      notes: entryNotes,
      url: `${urlPrefix}/${item.filename}`,
      sha256: verifiedDisk.sha256,
      sizeBytes: verifiedDisk.sizeBytes,
      fileSignatureEd25519,
    };

    if (item.platformKey.startsWith('windows')) {
      baseRecord.installerType = 'inno-setup';
    } else if (item.platformKey.startsWith('android')) {
      baseRecord.applicationId = item.spec.applicationId || DEFAULT_ANDROID_APP_ID;
      if (item.spec.signingCertSha256) {
        baseRecord.signingCertSha256 = item.spec.signingCertSha256.toLowerCase();
      }
    }

    updatedPlatformRecords[item.platformKey] = baseRecord;
  }

  // Step 3: Merge with existing manifest so untouched platforms retain previous versions
  const existing = readExistingManifest(channelDir);
  const mergedPlatforms = {
    ...(existing?.platforms || {}),
    ...updatedPlatformRecords,
  };
  // Android/iOS-only releases must not re-sign an obsolete Windows ZIP.
  for (const [key, entry] of Object.entries(mergedPlatforms)) {
    if (key.startsWith('windows') && (key !== 'windows-x64' || !isWindowsInstaller(entry))) {
      delete mergedPlatforms[key];
    }
  }

  const manifest = {
    schemaVersion: 1,
    channel,
    generatedAt: new Date().toISOString(),
    platforms: mergedPlatforms,
  };

  const manifestBytes = Buffer.from(`${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
  const manifestSig = signBytesEd25519(manifestBytes, loaded.privateKey);
  if (!verifyBytesEd25519(manifestBytes, manifestSig, loaded.publicKey)) {
    throw new Error('Self-verification of manifest signature failed');
  }

  // Step 4: Backup previous manifest & atomically swap manifest.sig + manifest.json
  backupPreviousManifest(channelDir);
  const manifestPath = path.join(channelDir, 'manifest.json');
  const manifestSigPath = path.join(channelDir, 'manifest.sig');
  atomicWriteFileSync(manifestSigPath, `${manifestSig}\n`);
  atomicWriteFileSync(manifestPath, manifestBytes);

  // Step 5: Final post-swap disk verification
  const finalManifestBytes = fs.readFileSync(manifestPath);
  const finalSig = fs.readFileSync(manifestSigPath, 'utf8').trim();
  if (!verifyBytesEd25519(finalManifestBytes, finalSig, loaded.publicKey)) {
    throw new Error('Post-swap manifest verification failed');
  }

  const preservedPlatforms = Object.keys(mergedPlatforms).filter(
    (k) => !(k in updatedPlatformRecords),
  );

  return {
    channel,
    channelDir,
    manifestPath,
    manifestSigPath,
    manifest,
    manifestSig: finalSig,
    updatedPlatforms: Object.keys(updatedPlatformRecords),
    preservedPlatforms,
  };
}

function parseCliArgs(argv) {
  const opts = {
    platforms: {},
    minSupportedBuild: 1,
    mandatory: false,
    notes: '',
    json: false,
  };

  let windowsSpec = null;
  let androidSpec = null;
  let iosSpec = null;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--channel') opts.channel = argv[++i];
    else if (arg === '--updates-dir') opts.updatesDir = argv[++i];
    else if (arg === '--private-key') opts.privateKeyPath = argv[++i];
    else if (arg === '--version') opts.version = argv[++i];
    else if (arg === '--build-number') opts.buildNumber = Number(argv[++i]);
    else if (arg === '--min-supported-build') opts.minSupportedBuild = Number(argv[++i]);
    else if (arg === '--mandatory') opts.mandatory = true;
    else if (arg === '--notes') opts.notes = argv[++i];
    else if (arg === '--url-prefix') opts.urlPrefix = argv[++i];
    else if (arg === '--windows-file') {
      windowsSpec = windowsSpec || {};
      windowsSpec.file = argv[++i];
    } else if (arg === '--windows-sha256') {
      windowsSpec = windowsSpec || {};
      windowsSpec.expectedSha256 = argv[++i];
    } else if (arg === '--windows-installer-type') {
      windowsSpec = windowsSpec || {};
      windowsSpec.installerType = argv[++i];
    } else if (arg === '--android-file') {
      androidSpec = androidSpec || {};
      androidSpec.file = argv[++i];
    } else if (arg === '--android-sha256') {
      androidSpec = androidSpec || {};
      androidSpec.expectedSha256 = argv[++i];
    } else if (arg === '--android-cert-sha256') {
      androidSpec = androidSpec || {};
      androidSpec.signingCertSha256 = argv[++i];
    } else if (arg === '--include-ios') {
      iosSpec = iosSpec || { distribution: 'testflight', testflightUrl: '' };
    } else if (arg === '--ios-testflight-url') {
      iosSpec = iosSpec || { distribution: 'testflight' };
      iosSpec.testflightUrl = argv[++i];
    } else if (arg === '--ios-notes') {
      iosSpec = iosSpec || { distribution: 'testflight' };
      iosSpec.notes = argv[++i];
    } else if (arg === '--artifacts-json') {
      const jsonPath = argv[++i];
      const loaded = JSON.parse(fs.readFileSync(jsonPath, 'utf8'));
      Object.assign(opts.platforms, loaded);
    } else if (arg === '--json') {
      opts.json = true;
    } else if (arg === '-h' || arg === '--help') {
      console.log(
        [
          'Usage: node packaging/updates/publish-release.mjs --channel <ch> --updates-dir <dir> \\',
          '         --version <semver> --build-number <int> [--private-key <path>] \\',
          '         [--windows-file <path>] [--android-file <path>] [--include-ios]',
        ].join('\n'),
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  if (windowsSpec) opts.platforms['windows-x64'] = windowsSpec;
  if (androidSpec) opts.platforms['android-universal'] = androidSpec;
  if (iosSpec) opts.platforms.ios = iosSpec;

  return opts;
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    const opts = parseCliArgs(process.argv.slice(2));
    const result = await publishRelease(opts);
    if (opts.json) {
      console.log(JSON.stringify(result, null, 2));
    } else {
      console.log(
        `[publish-release] Published channel="${result.channel}" updated=[${result.updatedPlatforms.join(', ')}] ` +
          `preserved=[${result.preservedPlatforms.join(', ') || 'none'}]`,
      );
    }
  } catch (err) {
    console.error(`[publish-release] ERROR: ${err.message}`);
    process.exit(1);
  }
}
