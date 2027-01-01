import assert from 'node:assert/strict';
import type { IncomingMessage } from 'node:http';
import { DatabaseSync } from 'node:sqlite';
import { Readable } from 'node:stream';
import test from 'node:test';
import sharp from 'sharp';
import { Avatars, encodeAvatar } from '../avatars.js';
import { Errors } from '../errors.js';
import { IdentityService } from '../identity-service.js';

const still = { create: { width: 512, height: 320, channels: 4 as const, background: 'red' } };

test('avatar transcoding bounds the image, respects phone orientation, strips metadata and preserves animation', async () => {
  for (const type of ['jpeg', 'png', 'webp', 'avif', 'tiff', 'gif'] as const) {
    const input = await sharp(still)[type]().toBuffer();
    const image = await sharp(await encodeAvatar(input)).metadata();
    assert.equal(image.format, 'webp');
    assert.deepEqual([image.width, image.height], [256, 160]);
  }
  const portrait = await sharp(still).withMetadata({ orientation: 6 }).jpeg().toBuffer();
  const rotated = await sharp(await encodeAvatar(portrait)).metadata();
  assert.deepEqual([rotated.width, rotated.height], [160, 256]);
  assert.equal(rotated.exif, undefined);
  assert.equal(rotated.icc, undefined);
  for (const type of ['gif', 'webp'] as const) {
    const frames = await Promise.all(['red', 'blue'].map(background =>
      sharp({ create: { ...still.create, background } }).png().toBuffer()));
    const input = await sharp(frames, { join: { animated: true } })[type]({ delay: [140, 220], loop: 0 }).toBuffer();
    const image = await sharp(await encodeAvatar(input), { animated: true }).metadata();
    assert.deepEqual([image.width, image.pageHeight, image.pages], [256, 160, 2]);
    assert.deepEqual(image.delay, [140, 220]);
    assert.equal(image.loop, 0);
  }
});

test('24- and 32-bit BMP handles row order and padding, rejects unsupported and incomplete pictures', async () => {
  for (const bpp of [3, 4]) {
    const data = Buffer.alloc(54 + 8);
    data.write('BM');
    data.writeUInt32LE(data.length, 2);
    data.writeUInt32LE(54, 10);
    data.writeUInt32LE(40, 14);
    data.writeInt32LE(1, 18);
    data.writeInt32LE(bpp === 3 ? 2 : -2, 22);
    data.writeUInt16LE(1, 26);
    data.writeUInt16LE(bpp * 8, 28);
    data.fill(255, bpp === 3 ? 54 : 58, bpp === 3 ? 57 : 61);
    const result = await sharp(await encodeAvatar(data)).greyscale().raw().toBuffer();
    assert.ok(result[0]! < 10 && result[1]! > 245);
    await assert.rejects(encodeAvatar(data.subarray(0, data.length - 1)), { code: 'INVALID_INPUT' });
    data.writeUInt32LE(1, 30);
    await assert.rejects(encodeAvatar(data), { code: 'INVALID_INPUT' });
  }
});

test('forged content, excessive dimensions, empty and oversized uploads are rejected', async () => {
  const wide = await sharp({ create: { ...still.create, width: 8193, height: 1 } }).png().toBuffer();
  for (const input of [Buffer.alloc(0), Buffer.from('GIF89a'), Buffer.from('<svg/>'), wide,
    Buffer.alloc(10 * 1024 * 1024 + 1)]) {
    await assert.rejects(encodeAvatar(input), { code: 'INVALID_INPUT' });
  }
});

test('a highly compressed AVIF must fit the decoder budget before resizing', async () => {
  const encoded = await sharp({ create: { ...still.create, width: 2048, height: 1025 } }).avif().toBuffer();
  assert.ok(encoded.length < 64 * 1024);
  await assert.rejects(encodeAvatar(encoded), { code: 'INVALID_INPUT' });
});

test('ten accounts changing avatars at once queue instead of rejecting unrelated users', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const identity = new IdentityService(db, []);
  const avatars = new Avatars(db);
  const bytes = await sharp(still).png().toBuffer();
  let readers = 0, peak = 0;
  const changes = Array.from({ length: 10 }, (_, i) => {
    const { user, token } = identity.local('成员' + i);
    const req = Object.assign(Readable.from((async function* () {
      peak = Math.max(++readers, peak);
      await new Promise<void>(resolve => setImmediate(resolve));
      readers--;
      yield bytes;
    })()), { headers: {} }) as IncomingMessage;
    return avatars.change(user.id, { kind: 'user', id: user.id }, req, false,
      () => { identity.authenticate(token); });
  });
  const results = await Promise.all(changes);
  assert.equal(peak, 3);
  assert.equal(new Set(results.map(r => r.avatarVersion)).size, 10);
  assert.equal(db.prepare('SELECT COUNT(*) n FROM user_avatars').get()?.n, 10);
});

test('avatar save rechecks identity after decoding, rejects overlap and limits writes per account', async t => {
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const identity = new IdentityService(db, []);
  const { user, token } = identity.local('手机');
  const avatars = new Avatars(db);
  const target = { kind: 'user' as const, id: user.id };
  const bytes = await sharp(still).png().toBuffer();
  const req = Object.assign(Readable.from([bytes]), { headers: {} }) as IncomingMessage;
  const authorize = () => { identity.authenticate(token); };
  const pending = avatars.change(user.id, target, req, false, authorize);
  const other = identity.local('电脑').user;
  const second = Object.assign(Readable.from([bytes]), {headers:{}}) as IncomingMessage;
  const independent = avatars.change(other.id, { kind:'user', id:other.id },second,false,()=>{});
  await assert.rejects(avatars.change(user.id, target, req, true, authorize), { code: 'RATE_LIMITED' });
  identity.logout(token);
   // Independent accounts do not wait for each other.
  await assert.rejects(pending, { code: 'UNAUTHORIZED' });
  assert.ok((await independent).avatarVersion);
  assert.throws(() => avatars.read(target, null), { code: 'ROOM_NOT_FOUND' });
  for (let i = 0; i < 10; i++) {
    await assert.rejects(avatars.change(user.id, target, req, false, () => { throw Errors.unauthorized(); }),
      { code: 'UNAUTHORIZED' });
  }
  await assert.rejects(avatars.change(user.id, target, req, true, authorize), { code: 'RATE_LIMITED' });
});
