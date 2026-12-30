import { readFileSync, writeFileSync } from 'node:fs';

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
}
