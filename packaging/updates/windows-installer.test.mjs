import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';

import { exportRawPublicKeyBase64, signBytesEd25519 } from './crypto-utils.mjs';
import { publishRelease } from './publish-release.mjs';
import { checkAndDownloadUpdate, verifyLocalChannel } from './verify-manifest.mjs';

const version = '0.2.1';
const setup = 'TuoMeng-0.2.1-windows-x64-setup.exe';
const oldZip = 'TuoMeng-0.2.0-windows-x64-portable.zip';
const repo = path.resolve(import.meta.dirname, '../..');

test('in-place updates retain the registered app identity, install scope and shortcut targets', () => {
  const iss = fs.readFileSync(path.join(repo, 'packaging/windows/tuomeng.iss'), 'utf8');
  const lines = iss.split(/\r?\n/).map(line => line.trim());
  // Preserve the exact AppId string used by existing installations, including both final braces.
  for (const directive of [
    'AppId={{B7A3F91C-4E6D-4A28-9C51-7F2E8D1B6A04}}',
    '#define AppName "托梦"', '#define AppNameEn "TuoMeng"',
    'PrivilegesRequired=lowest', 'UsePreviousAppDir=yes', 'UsePreviousGroup=yes',
    'DefaultDirName={localappdata}\\{#AppNameEn}',
  ]) assert.ok(lines.includes(directive), `Missing upgrade invariant: ${directive}`);
  assert.doesNotMatch(iss, /^\s*PrivilegesRequiredOverridesAllowed\s*=/im);
  const icons = lines.filter(line => line.startsWith('Name: "{auto'));
  assert.equal(icons.length, 2);
  for (const location of ['autoprograms', 'autodesktop']) {
    assert.ok(icons.some(line => line.startsWith(
      `Name: "{${location}}\\{#AppName}"; Filename: "{app}\\{#AppExeName}"`
    )));
  }
});

function workspace(t) {
  const tmp = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'tuomeng-installer-'));
  t.after(() => tmp.remove());
  return tmp.path;
}

test('Windows installer localizes, registers invites and waits for the verified in-app updater to exit', () => {
  const script = fs.readFileSync(path.join(repo, 'packaging/windows/tuomeng.iss'), 'utf8');
  assert.match(script, /MessagesFile: "compiler:Languages\\ChineseSimplified\.isl"/);
  assert.match(script, /Software\\Classes\\tuomeng\\shell\\open\\command.*""%1""/);
  assert.match(script, /ValueName: "URL Protocol"/);
  assert.match(script, /CurrentVersion\\Run"; ValueType: none; ValueName: "TuoMeng"; Flags: uninsdeletevalue/);
  assert.match(script, /if not IsAppUpdate then Exit;[\s\S]*TUOMENGPID[\s\S]*WaitForSingleObject\(Client, 12000\)[\s\S]*CloseHandle\(Client\)/);
  assert.doesNotMatch(script, /TerminateProcess|taskkill/i);
});

test('Windows publishing rejects archive paths, renames, wrong versions and installer types before copying', async t => {
  const dir = workspace(t);
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  const options = {
    channel: 'test', updatesDir: path.join(dir, 'updates'), privateKeyEnv: privateKey, version, buildNumber: 3,
  };
  const file = path.join(dir, setup);
  const archive = path.join(dir, oldZip);
  fs.writeFileSync(file, 'MZ test installer');
  fs.writeFileSync(archive, 'PK archive');
  for (const spec of [
    { file: archive },
    { file: archive, filename: setup, installerType: 'inno-setup' },
    { file, filename: oldZip },
    { file, installerType: 'portable-zip' },
    { file, version: '0.2.0' },
  ]) {
    await assert.rejects(publishRelease({ ...options, platforms: { 'windows-x64': spec } }), /Inno Setup/);
    assert.deepEqual(fs.readdirSync(path.join(options.updatesDir, 'test')), []);
  }
  await publishRelease({ ...options, platforms: { 'windows-x64': { file } } });
  const result = await publishRelease({ ...options, platforms: { ios: {} } });
  assert.deepEqual(result.preservedPlatforms, ['windows-x64']);
  assert.equal(result.manifest.platforms['windows-x64'].installerType, 'inno-setup');
  assert.equal(result.manifest.platforms['windows-x64'].url, `/api/v1/updates/downloads/test/${setup}`);
  const verified = await verifyLocalChannel({ channelDir: result.channelDir, pubkey: exportRawPublicKeyBase64(publicKey) });
  assert.equal(verified.ok, true, verified.errors.join('\n'));
});

test('a signed legacy Windows ZIP cannot be downloaded or re-signed by an unrelated release', async t => {
  const dir = workspace(t);
  const channelDir = path.join(dir, 'test');
  fs.mkdirSync(channelDir);
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  const pubkey = exportRawPublicKeyBase64(publicKey);
  const manifest = Buffer.from(JSON.stringify({
    schemaVersion: 1, channel: 'test',
    platforms: {
      'windows-x64': { url: `/test/${oldZip}`, version: '0.2.0', buildNumber: 2, installerType: 'portable-zip' },
    },
  }));
  const signature = signBytesEd25519(manifest, privateKey);
  fs.writeFileSync(path.join(channelDir, 'manifest.json'), manifest);
  fs.writeFileSync(path.join(channelDir, 'manifest.sig'), signature);
  const local = await verifyLocalChannel({ channelDir, pubkey });
  assert.match(local.errors[0], /Inno Setup/);
  const requests = t.mock.method(globalThis, 'fetch', async () =>
    new Response(manifest, { headers: { 'x-tuomeng-manifest-signature': signature } }));
  const remote = await checkAndDownloadUpdate({ baseUrl: 'https://example.invalid', pubkey });
  assert.equal(remote.reason, 'windows-installer-required');
  assert.equal(requests.mock.callCount(), 1);
  const release = await publishRelease({
    channel: 'test', updatesDir: dir, privateKeyEnv: privateKey, version, buildNumber: 3, platforms: { ios: {} },
  });
  assert.deepEqual(release.preservedPlatforms, []);
  assert.deepEqual(Object.keys(release.manifest.platforms), ['ios']);
});

test('Windows CI and release select the exact EXE and checksum while keeping the iOS archive', () => {
  for (const [name, folder] of [['ci', 'windows-ci'], ['release', 'release-windows']]) {
    const text = fs.readFileSync(path.join(repo, '.github/workflows', `${name}.yml`), 'utf8');
    const windowsJob = text.split(/^  (?:build|release)-windows:/m)[1].split(/^  (?:build|release)-android:/m)[0];
    assert.doesNotMatch(windowsJob, /portable|\.zip|RequireInnoSetup/i);
    const paths = windowsJob.split(/\r?\n/).map(line => line.trim()).filter(line => line.startsWith(`updates-staging/${folder}/`));
    assert.equal(paths.length, 2);
    assert.match(paths[0], /\/TuoMeng-\$\{\{ .*\.outputs\.version \}\}-windows-x64-setup\.exe$/);
    assert.equal(paths[1], `updates-staging/${folder}/SHA256SUMS.txt`);
    if (name === 'release') {
      assert.match(text, /cp "\$WIN_SETUP" updates-staging\/release-assets\//);
      assert.doesNotMatch(text, /release-windows-x64\/\*/);
      assert.match(text, /release-ios\/\*\.zip/);
    }
  }
});

test('Windows packager requires ISCC and a clean output, then hashes only the setup EXE', {
  skip: process.platform !== 'win32',
}, t => {
  const dir = workspace(t);
  const source = path.join(dir, 'app');
  const output = path.join(dir, 'dist');
  const compiler = path.join(dir, 'iscc.cmd');
  fs.mkdirSync(source);
  fs.writeFileSync(path.join(source, 'tuomeng.exe'), 'MZ app');
  const env = { ...process.env, TM_SETUP: path.join(output, setup) };
  // Scope compiler discovery to this child process. Never invoke a real installed compiler.
  for (const key of Object.keys(env)) {
    if (/^(path|programfiles(\(x86\))?|localappdata)$/i.test(key)) env[key] = dir;
    if (/^PSModulePath$/i.test(key)) delete env[key];
  }
  env.PSModulePath = path.join(process.env.SystemRoot, 'System32/WindowsPowerShell/v1.0/Modules');
  const run = () => {
    // Cold PowerShell startup can exceed 15s on a hosted Windows runner.
    // Report launch/timeout errors before asserting the packager's stderr.
    const result = spawnSync(path.join(process.env.SystemRoot, 'System32/WindowsPowerShell/v1.0/powershell.exe'), [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
      '-File', path.join(repo, 'packaging/windows/package-windows.ps1'),
      '-Version', version, '-SourceDir', source, '-OutputDir', output, '-SkipHygieneCheck',
    ], { env, encoding: 'utf8', windowsHide: true, timeout: 60_000 });
    assert.ifError(result.error);
    assert.equal(result.signal, null, 'Windows installer test process was interrupted');
    return result;
  };
  const missing = run();
  assert.notEqual(missing.status, 0);
  assert.match(missing.stderr, /Inno Setup compiler/);
  assert.deepEqual(fs.readdirSync(output), []);
  fs.writeFileSync(compiler, '@exit /b 9\r\n');
  assert.match(run().stderr, /ChineseSimplified\.isl/);
  fs.mkdirSync(path.join(dir, 'Languages'));
  fs.writeFileSync(path.join(dir, 'Languages', 'ChineseSimplified.isl'), 'mock');
  assert.match(run().stderr, /ISCC failed/);
  assert.deepEqual(fs.readdirSync(output), []);
  fs.writeFileSync(compiler, '@echo MZ mock installer>"%TM_SETUP%"\r\n@exit /b 0\r\n');
  fs.writeFileSync(path.join(output, oldZip), 'old');
  assert.match(run().stderr, /OutputDir must be empty/);
  assert.deepEqual(fs.readdirSync(output), [oldZip]);
  fs.renameSync(path.join(output, oldZip), path.join(source, oldZip));
  assert.match(run().stderr, /stale Windows archives/);
  fs.unlinkSync(path.join(source, oldZip));
  const endpoint = path.join(source, 'tuomeng-endpoint.txt');
  env.GITHUB_ACTIONS = 'true';
  fs.writeFileSync(endpoint, 'https://voice.example.com\n');
  assert.match(run().stderr, /private service endpoint/);
  assert.deepEqual(fs.readdirSync(output), []);
  fs.unlinkSync(endpoint);
  const result = run();
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(fs.readdirSync(output).sort(), ['SHA256SUMS.txt', setup]);
  const hash = crypto.createHash('sha256').update(fs.readFileSync(env.TM_SETUP)).digest('hex');
  assert.equal(fs.readFileSync(path.join(output, 'SHA256SUMS.txt'), 'utf8'), `${hash}  ${setup}\n`);
});
