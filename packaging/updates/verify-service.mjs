// Verify the endpoint in the actual AOT program, before packaging or upload.
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

export function serviceFromEnv(env) {
  const value = env.TUOMENG_DEFAULT_SERVER ?? '';
  if (value === '' && env.TUOMENG_ALLOW_EMPTY_SERVER === 'true') return '';
  const invalid = () => { throw new Error('Set TUOMENG_DEFAULT_SERVER to the HTTPS service base URL.'); };
  if (!/^https:\/\/[a-zA-Z0-9.-]+(?::\d+)?(?:\/[a-zA-Z0-9._~/-]*)?$/.test(value) ||
      /[\s\\]/.test(value) || !URL.canParse(value)) invalid();
  const url = new URL(value);
  if (!url.hostname.includes('.') || url.port === '0' || url.hostname.startsWith('127.') ||
      url.hostname === '0.0.0.0' || url.hostname.endsWith('.localhost') ||
      url.hostname.split('.').some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) ||
      /\/\.\.?(?:\/|$)/.test(value)) invalid();
  return value;
}

function checkBinary(bytes, endpoint, name) {
  if (!bytes.includes(Buffer.from(endpoint))) {
    throw new Error('Missing configured TUOMENG_DEFAULT_SERVER in ' + name);
  }
}

function unzip(args) {
  return execFileSync('unzip', args, { maxBuffer: 128 * 1024 * 1024 });
}

export function verifyService(target, env, root = 'apps/client/build', extract = unzip) {
  const endpoint = serviceFromEnv(env);
  if (!endpoint || target === 'config') return;
  if (target === 'windows') {
    const file = resolve(root, 'windows/x64/runner/Release/data/app.so');
    checkBinary(readFileSync(file), endpoint, 'Windows data/app.so');
  } else if (target === 'android') {
    const apk = resolve(root, 'app/outputs/flutter-apk/app-release.apk');
    const entries = extract(['-Z1', apk]).toString().split(/\r?\n/)
      .filter(name => /^lib\/[a-zA-Z0-9_-]+\/libapp\.so$/.test(name));
    for (const abi of ['arm64-v8a', 'armeabi-v7a', 'x86_64']) {
      if (!entries.includes('lib/' + abi + '/libapp.so')) throw new Error('Missing APK ABI ' + abi);
    }
    for (const name of entries) checkBinary(extract(['-p', apk, name]), endpoint, name);
  } else {
    throw new Error('Expected config, windows or android');
  }
}

if (import.meta.main) {
  verifyService(process.argv[2], process.env);
  console.log(process.env.TUOMENG_DEFAULT_SERVER
    ? 'Verified HTTPS service for ' + process.argv[2]
    : 'Unconfigured test build for a pull request or fork.');
}
