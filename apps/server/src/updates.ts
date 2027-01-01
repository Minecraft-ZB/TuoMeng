import fs from 'node:fs';
import fsp from 'node:fs/promises';
import type http from 'node:http';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { setTimeout as wait } from 'node:timers/promises';
import { Errors } from './errors.js';

export const ALLOWED_CHANNELS = new Set(['stable', 'beta', 'test', 'friends-beta']);
const SAFE_FILENAME_RE = /^[A-Za-z0-9._-]+$/;
const SAFE_QUERY_TOKEN_RE = /^[A-Za-z0-9_-]{1,32}$/;

function validateChannel(raw: string): string {
  const normalized = raw.trim().toLowerCase();
  if (!ALLOWED_CHANNELS.has(normalized)) {
    throw Errors.invalidInput(`channel 仅支持 ${[...ALLOWED_CHANNELS].join('、')}`);
  }
  return normalized;
}

function validateDownloadFilename(rawSegment: string): string {
  let decoded: string;
  try {
    decoded = decodeURIComponent(rawSegment);
  } catch {
    throw Errors.invalidInput('下载文件名编码无效');
  }
  if (
    !SAFE_FILENAME_RE.test(rawSegment) ||
    !SAFE_FILENAME_RE.test(decoded) ||
    decoded === '.' ||
    decoded === '..' ||
    decoded.includes('..') ||
    decoded.includes('/') ||
    decoded.includes('\\')
  ) {
    throw Errors.invalidInput('下载文件名包含非法字符');
  }
  return decoded;
}

function resolveSafeChildPath(baseDir: string, ...segments: string[]): string {
  const resolvedBase = path.resolve(baseDir);
  const resolvedTarget = path.resolve(resolvedBase, ...segments);
  const expectedPrefix = resolvedBase.endsWith(path.sep)
    ? resolvedBase
    : `${resolvedBase}${path.sep}`;
  if (!resolvedTarget.startsWith(expectedPrefix)) {
    throw Errors.invalidInput('非法的文件路径');
  }
  return resolvedTarget;
}

function matchTargetPlatformKey(
  rawManifestBytes: Buffer,
  platform?: string,
  arch?: string,
): string | null {
  if (!platform) {
    return null;
  }
  try {
    const parsed = JSON.parse(rawManifestBytes.toString('utf8')) as {
      platforms?: Record<string, unknown>;
    };
    if (!parsed || typeof parsed !== 'object' || !parsed.platforms || typeof parsed.platforms !== 'object') {
      return null;
    }
    const candidates: string[] = [];
    if (arch) {
      candidates.push(`${platform}-${arch}`);
    }
    candidates.push(`${platform}-universal`, platform);
    for (const candidate of candidates) {
      if (Object.prototype.hasOwnProperty.call(parsed.platforms, candidate)) {
        return candidate;
      }
    }
  } catch {
    return null;
  }
  return null;
}

function isEnoent(err: unknown): boolean {
  return (
    typeof err === 'object' &&
    err !== null &&
    (err as NodeJS.ErrnoException).code === 'ENOENT'
  );
}

export async function handleUpdatesManifest(
  updatesDir: string,
  searchParams: URLSearchParams,
  res: http.ServerResponse,
): Promise<void> {
  const rawChannel = searchParams.get('channel') ?? 'stable';
  const channel = validateChannel(rawChannel);

  const rawPlatform = searchParams.get('platform')?.trim().toLowerCase() ?? '';
  const rawArch = searchParams.get('arch')?.trim().toLowerCase() ?? '';
  if (rawPlatform && !SAFE_QUERY_TOKEN_RE.test(rawPlatform)) {
    throw Errors.invalidInput('platform 参数格式无效');
  }
  if (rawArch && !SAFE_QUERY_TOKEN_RE.test(rawArch)) {
    throw Errors.invalidInput('arch 参数格式无效');
  }

  const manifestPath = resolveSafeChildPath(updatesDir, channel, 'manifest.json');
  const sigPath = resolveSafeChildPath(updatesDir, channel, 'manifest.sig');

  let manifestBytes: Buffer;
  let signature: string;
  try {
    [manifestBytes, signature] = await Promise.all([
      fsp.readFile(manifestPath),
      fsp.readFile(sigPath, 'utf8').then((s) => s.trim()),
    ]);
  } catch (err) {
    if (isEnoent(err)) {
      throw Errors.updateNotFound();
    }
    throw err;
  }

  if (!signature) {
    throw Errors.updateNotFound('更新清单签名缺失');
  }

  // IMPORTANT: Always return exact untouched bytes of manifest.json so offline Ed25519
  // signature verification against X-TuoMeng-Manifest-Signature remains cryptographically valid.
  const matchedPlatform = matchTargetPlatformKey(
    manifestBytes,
    rawPlatform || undefined,
    rawArch || undefined,
  );

  const headers: Record<string, string> = {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': String(manifestBytes.length),
    'X-TuoMeng-Manifest-Signature': signature,
    'Cache-Control': 'no-cache',
    'X-Content-Type-Options': 'nosniff',
  };
  if (matchedPlatform) {
    headers['X-TuoMeng-Platform'] = matchedPlatform;
  }

  res.writeHead(200, headers);
  res.end(manifestBytes);
}

// Resume a single interrupted installer download. No multipart byte ranges.
export function installerRange(header: string, size: number): { start: number; end: number } | null {
  const parsed = /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!parsed || !size || (!parsed[1] && !parsed[2])) return null;
  const first = Number(parsed[1]);
  const last = Number(parsed[2]);
  if (!Number.isSafeInteger(first) || !Number.isSafeInteger(last)) return null;
  const start = parsed[1] ? first : Math.max(0, size - last);
  const end = parsed[1] && parsed[2] ? Math.min(size - 1, last) : size - 1;
  return start <= end ? { start, end } : null;
}

// Keep a shared host responsive during rollout. Stream in bounded blocks and
// divide the download budget between concurrent transfers as they come and go.
let activeDownloads = 0;
const aggregateBytesPerSecond = 8 * 1024 * 1024;
const maxDownloads = 24;

async function* paceUpdates(source: AsyncIterable<Buffer>) {
  let deadline = performance.now();
  for await (const chunk of source) {
    const now = performance.now();
    if (deadline > now) await wait(deadline - now);
    deadline = Math.max(now, deadline) +
      chunk.length * Math.max(2, activeDownloads) * 1000 / aggregateBytesPerSecond;
    yield chunk;
  }
}

export async function handleUpdatesDownload(
  updatesDir: string,
  rawChannel: string,
  rawFilename: string,
  method: string,
  res: http.ServerResponse,
): Promise<void> {
  const channel = validateChannel(rawChannel);
  const filename = validateDownloadFilename(rawFilename);
  const filePath = resolveSafeChildPath(updatesDir, channel, filename);

  let stat: fs.Stats;
  try {
    stat = await fsp.stat(filePath);
  } catch (err) {
    if (isEnoent(err)) {
      throw Errors.updateFileNotFound();
    }
    throw err;
  }

  if (!stat.isFile()) {
    throw Errors.updateFileNotFound();
  }

  const modified = stat.mtime.toUTCString();
  const request = res.req.headers;
  const requested = method === 'GET' && (!request['if-range'] || request['if-range'] === modified)
    ? request.range : undefined;
  const range = requested ? installerRange(requested, stat.size) : null;
  if (requested && !range) {
    res.writeHead(416, { 'Content-Range': `bytes */${stat.size}`, 'Accept-Ranges': 'bytes' });
    res.end();
    return;
  }
  if (method !== 'HEAD' && activeDownloads >= maxDownloads) {
    res.writeHead(503, { 'Retry-After': '2', 'Cache-Control': 'no-store' });
    res.end();
    return;
  }
  res.writeHead(range ? 206 : 200, {
    'Content-Type': 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    'Last-Modified': modified,
    'Content-Length': String(range ? range.end - range.start + 1 : stat.size),
    ...(range ? { 'Content-Range': `bytes ${range.start}-${range.end}/${stat.size}` } : {}),
    'Content-Disposition': `attachment; filename="${filename}"`,
    'Cache-Control': 'public, max-age=300',
    'X-Content-Type-Options': 'nosniff',
  });

  if (method === 'HEAD') {
    res.end();
    return;
  }

  activeDownloads++;
  try {
    await pipeline(fs.createReadStream(filePath, range ?? {}), paceUpdates, res);
  } catch (error) {
    if (!res.destroyed) throw error;
  } finally {
    activeDownloads--;
  }
}
