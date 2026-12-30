import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { signingEnvironment } from './signing-environment.mjs';

// PowerShell pipelines may add a UTF-8 byte order mark and line endings.
// Reject malformed input instead of silently accepting a truncated keystore.
const raw = readFileSync(0, 'utf8');
const encoded = raw.replace(/^\uFEFF/, '').replace(/[ \t\r\n]/g, '');
const data = Buffer.from(encoded, 'base64');
if (!data.length || data.toString('base64') !== encoded) {
  console.error('Android signing configuration is not valid Base64. Re-import the matching signing file through the encrypted CI settings.');
  process.exitCode = 1;
} else {
  writeFileSync(process.argv[2], data, { mode: 0o600, flag: 'wx' });
  if (process.argv[3] === '--configure') {
    const values = signingEnvironment(process.env);
    const cert = spawnSync('keytool', [
      '-exportcert', '-keystore', process.argv[2], '-storepass:env', 'TUOMENG_ANDROID_STORE_PASSWORD',
      '-alias', values.TUOMENG_ANDROID_KEY_ALIAS,
    ], { env: { ...process.env, ...values } });
    if (cert.status !== 0 || !cert.stdout.length) {
      throw new Error('Cannot load the configured Android signing certificate. Check the matching store, password and alias.');
    }
    for (const [name, value] of Object.entries(values)) {
      // Keep normalized values out of diagnostics in later steps.
      if (process.env.GITHUB_ACTIONS === 'true') console.log('::add-mask::' + value.replaceAll('%', '%25'));
      appendFileSync(process.env.GITHUB_ENV, name + '=' + value + '\n');
    }
    appendFileSync(process.env.GITHUB_OUTPUT, 'cert_sha256=' + createHash('sha256').update(cert.stdout).digest('hex') + '\n');
  }
}
