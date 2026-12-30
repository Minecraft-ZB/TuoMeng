import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const cli = fileURLToPath(new URL('./prepare-android-signing.mjs', import.meta.url));

test('Android signing input accepts PowerShell BOM and CRLF without changing binary data', t => {
  const dir = mkdtempSync(join(tmpdir(), 'tuomeng-format-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const dest = join(dir, 'example.bin');
  const run = input => spawnSync(process.execPath, [cli, dest], { input, encoding: 'utf8' });
  for (const input of ['', 'Zg', 'Zg$=', 'Zg==!!', 'Zg==Zg==']) {
    const result = run(input);
    assert.notEqual(result.status, 0);
    assert.equal(result.stdout, '');
    if (input) assert.equal(result.stderr.includes(input), false);
    assert.equal(existsSync(dest), false);
  }
  const bytes = Buffer.from([0, 1, 254, 255, 0, 9, 6]);
  const base64 = bytes.toString('base64');
  const valid = run('\uFEFF' + base64.slice(0, 4) + '\r\n\t' + base64.slice(4) + '\r\n');
  assert.equal(valid.status, 0);
  assert.deepEqual(readFileSync(dest), bytes);
  assert.notEqual(run('Zg==').status, 0);
  assert.deepEqual(readFileSync(dest), bytes);
});
