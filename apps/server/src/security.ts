import crypto from 'node:crypto';
import { Errors } from './errors.js';

export type RoomRole = 'host' | 'member';

export interface SessionTokenPayload {
  sub: string;
  roomId: string;
  clientId: string;
  role: RoomRole;
  iat: number;
  exp: number;
}

// 32-character unambiguous alphabet (omits 0, O, 1, I) -> exact 5 bits/char, zero modulo bias.
const INVITE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

export function generateRoomId(): string {
  return `rm_${crypto.randomBytes(8).toString('hex')}`;
}

export function generateParticipantId(): string {
  return `p_${crypto.randomBytes(8).toString('hex')}`;
}

export function generateInviteCode(): string {
  const bytes = crypto.randomBytes(8);
  let chars = '';
  for (let i = 0; i < 8; i += 1) {
    const byte = bytes[i] ?? 0;
    chars += INVITE_ALPHABET[byte & 31];
  }
  return `TM-${chars.slice(0, 4)}-${chars.slice(4, 8)}`;
}

export function timingSafeStringEqual(a: string, b: string): boolean {
  const bufA = Buffer.from(a, 'utf8');
  const bufB = Buffer.from(b, 'utf8');
  if (bufA.length !== bufB.length) {
    // Perform dummy comparison to keep timing consistent
    crypto.timingSafeEqual(bufA, bufA);
    return false;
  }
  return crypto.timingSafeEqual(bufA, bufB);
}

function base64UrlEncode(input: Buffer | string): string {
  const buf = typeof input === 'string' ? Buffer.from(input, 'utf8') : input;
  return buf.toString('base64url');
}

function base64UrlDecodeToBuffer(input: string): Buffer {
  if (!/^[A-Za-z0-9_-]+$/.test(input)) {
    throw Errors.unauthorized();
  }
  return Buffer.from(input, 'base64url');
}

export function signSessionToken(
  claims: Omit<SessionTokenPayload, 'iat' | 'exp'>,
  secret: string,
  ttlSeconds: number,
  nowMs = Date.now(),
): { token: string; expiresAt: string; exp: number } {
  const iat = Math.floor(nowMs / 1000);
  const exp = iat + ttlSeconds;
  const header = base64UrlEncode(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = base64UrlEncode(
    JSON.stringify({
      sub: claims.sub,
      roomId: claims.roomId,
      clientId: claims.clientId,
      role: claims.role,
      iat,
      exp,
    }),
  );
  const signingInput = `${header}.${payload}`;
  const signature = crypto
    .createHmac('sha256', secret)
    .update(signingInput)
    .digest('base64url');
  return {
    token: `${signingInput}.${signature}`,
    expiresAt: new Date(exp * 1000).toISOString(),
    exp,
  };
}

export function verifySessionToken(
  token: string,
  secret: string,
  options: { nowMs?: number; graceSeconds?: number } = {},
): SessionTokenPayload {
  const parts = token.split('.');
  if (parts.length !== 3) {
    throw Errors.unauthorized();
  }
  const [encodedHeader, encodedPayload, encodedSig] = parts;
  if (!encodedHeader || !encodedPayload || !encodedSig) {
    throw Errors.unauthorized();
  }

  let parsedHeader: unknown;
  try {
    parsedHeader = JSON.parse(base64UrlDecodeToBuffer(encodedHeader).toString('utf8'));
  } catch {
    throw Errors.unauthorized();
  }

  if (
    typeof parsedHeader !== 'object' ||
    parsedHeader === null ||
    (parsedHeader as Record<string, unknown>).alg !== 'HS256' ||
    (parsedHeader as Record<string, unknown>).typ !== 'JWT'
  ) {
    throw Errors.unauthorized();
  }

  const signingInput = `${encodedHeader}.${encodedPayload}`;
  const expectedSig = crypto
    .createHmac('sha256', secret)
    .update(signingInput)
    .digest();
  const actualSig = base64UrlDecodeToBuffer(encodedSig);

  if (expectedSig.length !== actualSig.length || !crypto.timingSafeEqual(expectedSig, actualSig)) {
    throw Errors.unauthorized();
  }

  let parsedPayload: unknown;
  try {
    parsedPayload = JSON.parse(base64UrlDecodeToBuffer(encodedPayload).toString('utf8'));
  } catch {
    throw Errors.unauthorized();
  }

  if (typeof parsedPayload !== 'object' || parsedPayload === null) {
    throw Errors.unauthorized();
  }

  const record = parsedPayload as Record<string, unknown>;
  const sub = record.sub;
  const roomId = record.roomId;
  const clientId = record.clientId;
  const role = record.role;
  const iat = record.iat;
  const exp = record.exp;

  if (
    typeof sub !== 'string' ||
    typeof roomId !== 'string' ||
    typeof clientId !== 'string' ||
    (role !== 'host' && role !== 'member') ||
    typeof iat !== 'number' ||
    typeof exp !== 'number'
  ) {
    throw Errors.unauthorized();
  }

  const nowSec = Math.floor((options.nowMs ?? Date.now()) / 1000);
  const graceSeconds = options.graceSeconds ?? 0;
  if (nowSec > exp + graceSeconds) {
    throw Errors.unauthorized('会话凭证已过期，请重新加入房间');
  }

  return { sub, roomId, clientId, role, iat, exp };
}

export class SlidingWindowRateLimiter {
  private readonly windowMs: number;
  private readonly maxAttempts: number;
  private readonly maxBuckets: number;
  private readonly buckets = new Map<string, number[]>();

  constructor(windowMs: number, maxAttempts: number, maxBuckets = 5000) {
    this.windowMs = windowMs;
    this.maxAttempts = maxAttempts;
    this.maxBuckets = maxBuckets;
  }

  public checkAndConsume(key: string, nowMs = Date.now(), consume = true): { allowed: boolean; retryAfterSeconds: number } {
    const cutoff = nowMs - this.windowMs;
    let timestamps = this.buckets.get(key);
    if (timestamps) {
      let firstValid = 0;
      while (firstValid < timestamps.length && (timestamps[firstValid] ?? 0) <= cutoff) {
        firstValid += 1;
      }
      if (firstValid > 0) {
        timestamps = timestamps.slice(firstValid);
      }
    } else {
      timestamps = [];
    }

    if (timestamps.length >= this.maxAttempts) {
      this.buckets.set(key, timestamps);
      const oldest = timestamps[0] ?? nowMs;
      const retryAfterMs = Math.max(1000, oldest + this.windowMs - nowMs);
      return {
        allowed: false,
        retryAfterSeconds: Math.ceil(retryAfterMs / 1000),
      };
    }

    if (!consume) return { allowed: true, retryAfterSeconds: 0 };
    timestamps.push(nowMs);
    this.buckets.set(key, timestamps);

    if (this.buckets.size > this.maxBuckets) {
      this.prune(nowMs);
    }

    return { allowed: true, retryAfterSeconds: 0 };
  }

  public prune(nowMs = Date.now()): void {
    const cutoff = nowMs - this.windowMs;
    for (const [key, timestamps] of this.buckets.entries()) {
      const latest = timestamps[timestamps.length - 1] ?? 0;
      if (latest <= cutoff) {
        this.buckets.delete(key);
      }
    }
    // Hard cap oldest buckets if still over limit under flood
    if (this.buckets.size > this.maxBuckets) {
      const overflow = this.buckets.size - this.maxBuckets;
      let removed = 0;
      for (const key of this.buckets.keys()) {
        this.buckets.delete(key);
        removed += 1;
        if (removed >= overflow) {
          break;
        }
      }
    }
  }
}
