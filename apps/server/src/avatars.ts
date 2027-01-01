import { randomUUID } from 'node:crypto';
import type { IncomingMessage } from 'node:http';
import type { DatabaseSync } from 'node:sqlite';
import sharp from 'sharp';
import { Errors, isAppError } from './errors.js';
import { SlidingWindowRateLimiter } from './security.js';

const MAX_BYTES = 10 * 1024 * 1024;
const MP = 1024 * 1024;
const MAX_PIXELS = 24 * MP;
const MAX_FRAMES = 180;
const MAX_SIDE = 8192;

// Keep the shared voice host responsive even when several members edit pictures.
sharp.cache(false);
sharp.concurrency(1);

function invalidImage() {
  return Errors.invalidInput('图片损坏或格式不支持，请换一张 JPG、PNG、GIF、WebP、BMP、TIFF 或 AVIF 图片');
}

function checkDimensions(width: number, height: number, pages = 1) {
  if (!width || !height || width > MAX_SIDE || height > MAX_SIDE ||
      pages > MAX_FRAMES || width * height * pages > MAX_PIXELS) {
    throw Errors.invalidInput('图片尺寸过大或动图过长，请缩小图片或减少帧数');
  }
}

// The bundled libvips has no BMP loader. Only standard uncompressed Windows
// true-colour bitmaps are accepted. Read bounded rows, including 4-byte padding.
function bitmap(data: Buffer) {
  if (data.length < 54) throw invalidImage();
  const offset = data.readUInt32LE(10);
  const header = data.readUInt32LE(14);
  const width = data.readInt32LE(18);
  const signedHeight = data.readInt32LE(22);
  const height = Math.abs(signedHeight);
  const bpp = data.readUInt16LE(28) / 8;
  if (header < 40 || offset < 14 + header || width < 1 || data.readUInt16LE(26) !== 1 ||
      (bpp !== 3 && bpp !== 4) || data.readUInt32LE(30) !== 0) throw invalidImage();
  checkDimensions(width, height);
  const stride = (width * bpp + 3) & ~3;
  if (data.length < offset + stride * height) throw invalidImage();
  const rgb = Buffer.alloc(width * height * 3);
  let out = 0;
  for (let y = 0; y < height; y++) {
    let src = offset + (signedHeight > 0 ? height - y - 1 : y) * stride;
    for (let x = 0; x < width; x++, src += bpp) {
      rgb[out++] = data[src + 2]!;
      rgb[out++] = data[src + 1]!;
      rgb[out++] = data[src]!;
    }
  }
  return sharp(rgb, { raw: { width, height, channels: 3 } });
}

async function openImage(data: Buffer) {
  if (data.toString('latin1', 0, 2) === 'BM') return bitmap(data);
  // Restrict the decoders before doing any parsing. A user-supplied filename,
  // HTTP MIME type, or an SVG claiming to be a raster image is never enough.
  const signature = data.subarray(0, 12).toString('hex');
  const gif = signature.startsWith('474946383761') || signature.startsWith('474946383961');
  const webp = signature.startsWith('52494646') && signature.endsWith('57454250');
  const avif = ['ftypavif', 'ftypavis'].includes(data.toString('latin1', 4, 12));
  if (!gif && !webp && !avif && !['89504e470d0a1a0a', 'ffd8ff', '49492a00', '4d4d002a']
    .some(prefix => signature.startsWith(prefix))) throw invalidImage();
  // AV1 decoding allocates multiple full-size reference frames, before the
  // resizer can shrink them. Bound this decoder separately even on small files.
  const image = sharp(data, {
    failOn: 'warning', limitInputPixels: avif ? 2 * MP : MAX_PIXELS, limitInputChannels: 4,
    animated: gif || webp,
  });
  const meta = await image.metadata().catch((error: unknown) => {
    if (avif) throw Errors.invalidInput('请使用有效的 AVIF 图片，最多约 210 万像素，也可以先转成 JPG');
    if (error instanceof Error && error.message.includes('pixel limit')) {
      throw Errors.invalidInput('图片或动图累计像素过多，请缩小图片后再试');
    }
    throw invalidImage();
  });
  if (!['jpeg', 'png', 'gif', 'webp', 'tiff', 'heif'].includes(meta.format)) throw invalidImage();
  const height = meta.pageHeight ?? meta.height;
  checkDimensions(meta.width, height, meta.pages);
  // Baseline JPEG supports early shrink-on-load. Limit full-frame decoders
  // and progressive images so a single picture cannot monopolize the server.
  const stillLimit = meta.format === 'jpeg' && !meta.isProgressive ? MAX_PIXELS : 14 * MP;
  const frameLimit = (meta.pages ?? 1) > 1 ? 4 * MP : stillLimit;
  if (meta.width * height > frameLimit) throw Errors.invalidInput('请先缩小这张图片的分辨率');
  return gif || webp ? image : image.autoOrient();
}

// Only this bounded re-encoding is stored and served. Sharp strips EXIF/GPS,
// thumbnails and other original metadata; animation timings are preserved.
export async function encodeAvatar(data: Buffer): Promise<Buffer> {
  if (!data.length || data.length > MAX_BYTES) throw Errors.invalidInput('头像文件不能为空，最大 10 MiB');
  try {
    const image = await openImage(data);
    const result = await image.resize(256, 256, { fit: 'inside', withoutEnlargement: true })
      .webp({ quality: 82, effort: 2 }).timeout({ seconds: 6 }).toBuffer();
    if (result.length > 2 * 1024 * 1024) throw Errors.invalidInput('动图太大，请缩短后再试');
    return result;
  } catch (error) {
    if (isAppError(error)) throw error;
    throw invalidImage();
  }
}

async function receiveImage(req: IncomingMessage) {
  const tooLarge = () => {
    req.resume();
    return Errors.invalidInput('每张头像最多 10 MiB');
  };
  const declared = Number(req.headers['content-length']);
  if (declared > MAX_BYTES) throw tooLarge();
  // Most uploads include the length. Keep only one copy, including on BMP
  // conversion where the RGB output buffer is separate from the file.
  const single = declared > 0 ? Buffer.alloc(declared) : undefined;
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += buffer.length;
    if (size > MAX_BYTES) throw tooLarge();
    if (single) buffer.copy(single, size - buffer.length);
    else chunks.push(buffer);
  }
  if (single && size !== declared) throw invalidImage();
  return single ?? Buffer.concat(chunks, size);
}

export interface AvatarTarget { kind: 'user' | 'space'; id: string }

function table(target: AvatarTarget) {
  return target.kind === 'user' ? 'user_avatars' : 'space_avatars';
}

export class Avatars {
  private readonly writes = new SlidingWindowRateLimiter(60_000, 12);
  private readonly busy = new Set<string>();
  // Buffer and decode at most three uploads at once. Unrelated accounts
  // wait with the request stream paused, without holding a decoded frame.
  private active = 0;
  private waiters: Array<() => void> = [];

  constructor(private readonly db: DatabaseSync) {}

  read(target: AvatarTarget, version: string | null): Uint8Array {
    const row = this.db.prepare(`SELECT content FROM ${table(target)}
      WHERE owner_id = ? AND (? IS NULL OR version = ?)`).get(target.id, version, version);
    if (!(row?.content instanceof Uint8Array)) throw Errors.roomNotFound('头像已更新或不存在');
    return row.content;
  }

  async change(actorId: string, target: AvatarTarget, req: IncomingMessage,
    clear: boolean, authorize: () => void) {
    const rate = this.writes.checkAndConsume(actorId);
    if (!rate.allowed) throw Errors.rateLimited(rate.retryAfterSeconds);
    if (this.busy.has(actorId)) throw Errors.rateLimited(2);
    authorize();
    const name = table(target);
    if (clear) {
      this.db.prepare(`DELETE FROM ${name} WHERE owner_id = ?`).run(target.id);
      return { avatarVersion: null };
    }
    this.busy.add(actorId);
    const deadline = setTimeout(() => req.destroy(), 30_000).unref();
    try {
      if (this.active === 3) {
        await new Promise<void>(resolve => this.waiters.push(resolve));
        if (req.destroyed) throw Errors.invalidInput('头像上传已中断，请重试。');
        authorize();
      } else {
        this.active++;
      }
      const output = await encodeAvatar(await receiveImage(req));
      // The session or space may have disappeared during upload or decoding.
      authorize();
      const avatarVersion = randomUUID();
      this.db.prepare(`INSERT INTO ${name} (owner_id, version, content) VALUES (?, ?, ?)
        ON CONFLICT(owner_id) DO UPDATE SET version = excluded.version, content = excluded.content`)
        .run(target.id, avatarVersion, output);
      return { avatarVersion };
    } finally {
      clearTimeout(deadline);
      this.busy.delete(actorId);
      const next = this.waiters.shift();
      if (next) next();
      else this.active--;
    }
  }
}
