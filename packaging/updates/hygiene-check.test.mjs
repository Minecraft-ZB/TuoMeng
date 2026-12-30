import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, it } from 'node:test';

import {
  checkForbiddenPath,
  isPublicIPv4,
  loadPrivateDenyPatterns,
  runHygieneCheck,
  scanTextContent,
} from '../../scripts/hygiene-check.mjs';

function makeTempDir(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

describe('hygiene-check: IPv4 classification', () => {
  it('allows RFC 5737 documentation ranges, RFC 1918 private, loopback, CGNAT, and unspecified', () => {
    const allowed = [
      '0.0.0.0',
      '10.0.0.1',
      '10.255.255.254',
      '100.64.0.1',
      '100.127.255.254',
      '127.0.0.1',
      '169.254.1.1',
      '172.16.0.1',
      '172.31.255.254',
      '192.0.2.10',
      '192.168.1.1',
      '198.18.0.1',
      '198.51.100.42',
      '203.0.113.10',
      '224.0.0.1',
      '255.255.255.255',
    ];
    for (const ip of allowed) {
      assert.equal(isPublicIPv4(ip), false, `expected ${ip} to be allowed`);
    }
  });

  it('flags routable public IPv4 literals', () => {
    const publicIps = [
      [1, 1, 1, 1].join('.'),
      [8, 8, 8, 8].join('.'),
      [45, 76, 12, 34].join('.'),
      [172, 32, 0, 1].join('.'),
      [198, 51, 101, 1].join('.'),
      [203, 0, 114, 5].join('.'),
    ];
    for (const ip of publicIps) {
      assert.equal(isPublicIPv4(ip), true, `expected ${ip} to be flagged as public IPv4`);
    }
  });
});

describe('hygiene-check: forbidden path detection', () => {
  it('flags .env, keystores, signing keys, and deploy/local paths', () => {
    const forbidden = [
      '.env',
      '.env.production',
      '.env.local',
      'apps/client/android/release.jks',
      'apps/client/android/upload.keystore',
      'apps/client/android/key.properties',
      'deploy/local/docker-compose.yml',
      'secrets/signing.pem',
      'updates/prod.ed25519.key',
      'keys/id_ed25519',
      'compose.override.yml',
    ];
    for (const rel of forbidden) {
      const res = checkForbiddenPath(rel);
      assert.ok(res.length > 0, `expected forbidden path violation for ${rel}`);
      assert.equal(res[0].rule, 'forbidden-path');
    }
  });

  it('allows clean open-source template and source files', () => {
    const allowed = [
      '.env.example',
      'apps/server/src/index.ts',
      'docs/self-host-guangzhou.md',
      'deploy/docker/docker-compose.yml',
      'packaging/windows/tuomeng.iss',
      '.github/workflows/ci.yml',
    ];
    for (const rel of allowed) {
      const res = checkForbiddenPath(rel);
      assert.equal(res.length, 0, `expected ${rel} to be allowed, got ${JSON.stringify(res)}`);
    }
  });
});

describe('hygiene-check: content scanning positive & negative cases', () => {
  it('passes completely clean open-source documentation and config', () => {
    const cleanText = [
      '# TuoMeng Self-Host Example',
      'PUBLIC_HOST=voice.example.com',
      'NODE_IP=203.0.113.10',
      'LAN_IP=192.168.1.25',
      'LIVEKIT_URL=ws://127.0.0.1:7880',
      'LIVEKIT_API_SECRET=REPLACE_WITH_STRONG_RANDOM_SECRET',
      'JWT_SIGNING_KEY=${{ secrets.JWT_SIGNING_KEY }}',
      'VALUE "FileVersion", "1.0.0.0"',
      'Linux service dir: /opt/tuomeng/updates',
    ].join('\n');

    const findings = scanTextContent('docs/example.md', cleanText);
    assert.deepEqual(findings, []);
  });

  it('detects Windows, macOS, Linux, and WSL personal absolute paths', () => {
    const winPath = ['C:', 'Users', 'alice', 'squad-voice'].join('\\');
    const winSlash = ['D:', 'Projects', 'tuomeng'].join('/');
    const macPath = ['', 'Users', 'alice', 'Desktop'].join('/');
    const linuxPath = ['', 'home', 'bob', 'workspace'].join('/');
    const wslPath = ['', 'mnt', 'c', 'work'].join('/');

    for (const sample of [winPath, winSlash, macPath, linuxPath, wslPath]) {
      const findings = scanTextContent('notes.md', `path = ${sample}`);
      assert.ok(
        findings.some((f) => f.rule === 'local-abs-path'),
        `expected local-abs-path violation for sample`,
      );
    }
  });

  it('detects private key headers', () => {
    const pemHeader = ['-----BEGIN', 'PRIVATE KEY-----'].join(' ');
    const opensshHeader = ['-----BEGIN', 'OPENSSH', 'PRIVATE KEY-----'].join(' ');
    assert.ok(scanTextContent('leak.txt', pemHeader).some((f) => f.rule === 'private-key-header'));
    assert.ok(scanTextContent('leak.txt', opensshHeader).some((f) => f.rule === 'private-key-header'));
  });

  it('detects suspected tokens and high-entropy secret assignments while ignoring placeholders', () => {
    const ghToken = ['ghp', 'a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8'].join('_');
    const jwtSample = ['eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c'].join('.');
    const rawSecret = ['LIVEKIT_API_SECRET', '=', '9fK3mP8xQ2vL7nR4tW6yB1cD5eG8hJ0k'].join('');

    assert.ok(scanTextContent('a.txt', ghToken).some((f) => f.rule === 'suspected-secret'));
    assert.ok(scanTextContent('b.txt', jwtSample).some((f) => f.rule === 'suspected-secret'));
    assert.ok(scanTextContent('c.env.example', rawSecret).some((f) => f.rule === 'suspected-secret'));

    const safePlaceholder = [
      'LIVEKIT_API_SECRET=REPLACE_WITH_32_BYTE_RANDOM_HEX',
      'SESSION_SIGNING_SECRET=replace_with_at_least_32_char_random_session_secret',
      'LIVEKIT_KEYS: "${LIVEKIT_API_KEY:?LIVEKIT_API_KEY is required}: ${LIVEKIT_API_SECRET:?LIVEKIT_API_SECRET is required}"',
      'LIVEKIT_API_SECRET: DEV_LIVEKIT_API_SECRET,',
      'SESSION_SIGNING_SECRET: DEV_SESSION_SIGNING_SECRET,',
      "const SESSION_SIGNING_SECRET = 'tuomeng-local-dev-session-secret-do-not-use-in-prod';",
    ].join('\n');
    assert.equal(scanTextContent('.env.example', safePlaceholder).length, 0);

    const realSessionSecret = ['SESSION_SIGNING_SECRET', '=', 'a4F9kL2pM7xR1vQ8nW3zB6cT0yH5jD9e'].join('');
    assert.ok(scanTextContent('leak.env', realSessionSecret).some((f) => f.rule === 'suspected-secret'));
    const realHexSecret = ['LIVEKIT_API_SECRET', '=', '9f8e7d6c5b4a3210fedcba9876543210a1b2c3d4e5f60718293a4b5c6d7e8f90'].join('');
    assert.ok(scanTextContent('leak2.env', realHexSecret).some((f) => f.rule === 'suspected-secret'));
  });

  it('detects public IPv4 literals while ignoring RFC 5737 and version strings', () => {
    const badIpLine = `server = http://${[45, 76, 12, 34].join('.')}:8780`;
    const findings = scanTextContent('config.yaml', badIpLine);
    assert.ok(findings.some((f) => f.rule === 'public-ipv4'));

    const safeVersion = 'VALUE "ProductVersion", "1.0.0.0"';
    assert.equal(scanTextContent('Runner.rc', safeVersion).length, 0);

    const safeRfc = 'NODE_IP=203.0.113.10';
    assert.equal(scanTextContent('docs/deploy.md', safeRfc).length, 0);
  });

  it('loads untracked private-deny.regex and redacts matched secret terms from output', () => {
    const tmpDir = makeTempDir('tuomeng-hygiene-deny-');
    try {
      const denyFile = path.join(tmpDir, 'private-deny.regex');
      const secretAlias = ['my', 'secret', 'host', 'alias'].join('-');
      fs.writeFileSync(denyFile, `# comment\n${secretAlias}\n`, 'utf8');

      const loaded = loadPrivateDenyPatterns(denyFile);
      assert.equal(loaded.loaded, true);
      assert.equal(loaded.patterns.length, 1);

      const findings = scanTextContent('docs/note.md', `connect to ${secretAlias} now`, {
        privateDenyPatterns: loaded.patterns,
      });
      assert.equal(findings.length, 1);
      assert.equal(findings[0].rule, 'private-deny');
      assert.equal(findings[0].message.includes(secretAlias), false, 'must never echo private term');
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});

describe('hygiene-check: --dir artifact directory scanning', () => {
  it('passes clean release output dir and fails when .env or public IP log leaks in', () => {
    const tmpDir = makeTempDir('tuomeng-hygiene-dir-');
    try {
      fs.writeFileSync(path.join(tmpDir, 'SHA256SUMS.txt'), 'abcdef0123456789  TuoMeng-0.1.0-windows-x64-setup.exe\n');
      fs.writeFileSync(path.join(tmpDir, 'TuoMeng-0.1.0-windows-x64-setup.exe'), Buffer.from([0x4d, 0x5a, 0x00, 0x90]));

      const cleanReport = runHygieneCheck({ mode: 'dir', targetDir: tmpDir, privateDenyPath: null });
      assert.equal(cleanReport.ok, true);
      assert.equal(cleanReport.scannedTextFiles, 1);
      assert.equal(cleanReport.skippedBinaryFiles, 1);

      // Inject a leaked .env and a build log with a public IPv4
      fs.writeFileSync(path.join(tmpDir, '.env'), 'PORT=8780\n');
      fs.writeFileSync(path.join(tmpDir, 'build.log'), `uploaded to ${[45, 76, 12, 34].join('.')}\n`);

      const dirtyReport = runHygieneCheck({ mode: 'dir', targetDir: tmpDir, privateDenyPath: null });
      assert.equal(dirtyReport.ok, false);
      assert.ok(dirtyReport.findings.some((f) => f.rule === 'forbidden-path'));
      assert.ok(dirtyReport.findings.some((f) => f.rule === 'public-ipv4'));
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
