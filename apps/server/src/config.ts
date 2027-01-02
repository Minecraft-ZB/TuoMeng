import path from 'node:path';
import { configuredProviders, type SocialProvider } from './social-provider.js';

export const DEV_LIVEKIT_API_KEY = 'devkey';
export const DEV_LIVEKIT_API_SECRET = 'secret';
export const DEV_SESSION_SIGNING_SECRET = 'local-dev-tuomeng-session-secret-not-for-prod';

const FORBIDDEN_PROD_SECRETS = new Set([
  'devkey',
  'secret',
  'devsecret',
  'change-me',
  'replace-me',
  'tuomeng-dev-key',
  DEV_SESSION_SIGNING_SECRET,
]);

export class ConfigError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'ConfigError';
  }
}

export interface ServerConfig {
  identityDb: string;
  providers: SocialProvider[];
  betaPasscode?: string;
  host: string;
  port: number;
  serverVersion: string;
  allowDevDefaults: boolean;
  devMode: boolean;
  livekitInternalUrl: string;
  livekitPublicUrl: string; // 'auto' or explicit ws:// / wss:// URL
  livekitPublicPort: number;
  livekitApiKey: string;
  livekitApiSecret: string;
  sessionSigningSecret: string;
  publicBaseUrl: string; // optional explicit server base URL for inviteLink
  roomCreateSecret: string; // optional X-Create-Secret
  maxMembersPerRoom: number;
  maxActiveRooms: number;
  sessionTtlSeconds: number;
  sessionRenewGraceSeconds: number;
  livekitTokenTtlSeconds: number;
  joinRateLimitWindowMs: number;
  joinRateLimitMaxAttempts: number;
  trustProxy: boolean;
  trustProxyHops?: number;
  updatesDir: string;
  logRequests: boolean;
}

function parsePositiveInt(
  raw: string | undefined,
  fallback: number,
  name: string,
  min = 1,
  max = 1_000_000,
): number {
  if (raw === undefined || raw.trim() === '') {
    return fallback;
  }
  const value = /^\d+$/.test(raw.trim()) ? Number(raw) : NaN;
  if (!Number.isFinite(value) || value < min || value > max) {
    throw new ConfigError(`环境变量 ${name} 必须是 ${min}~${max} 之间的整数`);
  }
  return value;
}

function parseBool(raw: string | undefined, fallback: boolean): boolean {
  if (raw === undefined || raw.trim() === '') {
    return fallback;
  }
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1' || normalized === 'yes') {
    return true;
  }
  if (normalized === 'false' || normalized === '0' || normalized === 'no') {
    return false;
  }
  return fallback;
}

function normalizeLivekitInternalUrl(raw: string): string {
  const trimmed = raw.trim().replace(/\/+$/, '');
  if (trimmed.startsWith('ws://')) {
    return `http://${trimmed.slice('ws://'.length)}`;
  }
  if (trimmed.startsWith('wss://')) {
    return `https://${trimmed.slice('wss://'.length)}`;
  }
  if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
    throw new ConfigError('LIVEKIT_URL 必须以 http://、https://、ws:// 或 wss:// 开头');
  }
  return trimmed;
}

function isInsecureProdSecret(value: string): boolean {
  const lower = value.trim().toLowerCase();
  if (!lower) {
    return true;
  }
  if (FORBIDDEN_PROD_SECRETS.has(lower)) {
    return true;
  }
  if (
    lower.startsWith('local-dev') ||
    lower.startsWith('tuomeng-local-dev') ||
    lower.includes('change-me') ||
    lower.includes('replace-with') ||
    lower.includes('do-not-use') ||
    lower.includes('not-for-prod')
  ) {
    return true;
  }
  return false;
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): ServerConfig {
  for (const [oldName, preferred] of Object.entries({
    ACCOUNT_DATA_DIR:'TUOMENG_IDENTITY_DB', BETA_INVITE_CODES:'TUOMENG_BETA_PASSCODE',
    TUOMENG_PUBLIC_BASE_URL:'PUBLIC_BASE_URL',TUOMENG_SESSION_TTL:'SESSION_TTL_SECONDS'
  })){
    if(env[oldName]?.trim() && !env[preferred]?.trim())throw new ConfigError(oldName+' is unsupported. Configure '+preferred+' explicitly.');
  }
  const allowDevDefaults = env.TUOMENG_ALLOW_DEV_DEFAULTS?.trim().toLowerCase() === 'true';

  const rawLivekitKey = env.LIVEKIT_API_KEY?.trim() ?? '';
  const rawLivekitSecret = env.LIVEKIT_API_SECRET?.trim() ?? '';
  const rawSessionSecret = env.SESSION_SIGNING_SECRET?.trim() ?? '';

  let livekitApiKey = rawLivekitKey;
  let livekitApiSecret = rawLivekitSecret;
  let sessionSigningSecret = rawSessionSecret;

  if (allowDevDefaults) {
    if (!livekitApiKey) {
      livekitApiKey = DEV_LIVEKIT_API_KEY;
    }
    if (!livekitApiSecret) {
      livekitApiSecret = DEV_LIVEKIT_API_SECRET;
    }
    if (!sessionSigningSecret) {
      sessionSigningSecret = DEV_SESSION_SIGNING_SECRET;
    }
  } else {
    if (!livekitApiKey || isInsecureProdSecret(livekitApiKey)) {
      throw new ConfigError(
        '生产模式（TUOMENG_ALLOW_DEV_DEFAULTS!=true）禁止使用空值或默认 LIVEKIT_API_KEY，请配置独立随机密钥',
      );
    }
    if (!livekitApiSecret || livekitApiSecret.length < 32 || isInsecureProdSecret(livekitApiSecret)) {
      throw new ConfigError(
        '生产模式（TUOMENG_ALLOW_DEV_DEFAULTS!=true）要求 LIVEKIT_API_SECRET 至少 32 字符且不得使用开发默认值',
      );
    }
    if (!sessionSigningSecret || sessionSigningSecret.length < 32 || isInsecureProdSecret(sessionSigningSecret)) {
      throw new ConfigError(
        '生产模式（TUOMENG_ALLOW_DEV_DEFAULTS!=true）要求 SESSION_SIGNING_SECRET 至少 32 字符且不得使用开发默认值',
      );
    }
  }

  const host = (env.HOST?.trim() || '0.0.0.0');
  const port = parsePositiveInt(env.PORT, 8780, 'PORT', 1, 65535);
  const livekitInternalUrl = normalizeLivekitInternalUrl(
    env.LIVEKIT_URL?.trim() || 'http://127.0.0.1:7880',
  );

  const rawPublicUrl = env.LIVEKIT_PUBLIC_URL?.trim() ?? '';
  const livekitPublicUrl =
    !rawPublicUrl || rawPublicUrl.toLowerCase() === 'auto'
      ? 'auto'
      : rawPublicUrl.replace(/\/+$/, '');

  if (
    livekitPublicUrl !== 'auto' &&
    !livekitPublicUrl.startsWith('ws://') &&
    !livekitPublicUrl.startsWith('wss://')
  ) {
    throw new ConfigError('LIVEKIT_PUBLIC_URL 必须为 auto、ws://... 或 wss://...');
  }

  const livekitPublicPort = parsePositiveInt(
    env.LIVEKIT_PUBLIC_PORT,
    7880,
    'LIVEKIT_PUBLIC_PORT',
    1,
    65535,
  );

  const publicBaseUrl = (env.PUBLIC_BASE_URL?.trim() ?? '').replace(/\/+$/, '');
  const roomCreateSecret = env.ROOM_CREATE_SECRET?.trim() ?? '';
  // Omitting this variable keeps the legacy deployment mode. An explicitly
  // configured but invalid value must not silently enable anonymous rooms.
  const betaPasscode = env.TUOMENG_BETA_PASSCODE?.trim();
  if (betaPasscode !== undefined && ([...betaPasscode].length < 12 ||
      /\s/.test(betaPasscode) || isInsecureProdSecret(betaPasscode))) {
    throw new ConfigError('TUOMENG_BETA_PASSCODE 需要至少 12 个字符的随机邀请码，不能含空白或占位值');
  }
  const maxMembersPerRoom = parsePositiveInt(
    env.MAX_MEMBERS_PER_ROOM,
    20,
    'MAX_MEMBERS_PER_ROOM',
    2,
    500,
  );
  const maxActiveRooms = parsePositiveInt(
    env.MAX_ACTIVE_ROOMS,
    500,
    'MAX_ACTIVE_ROOMS',
    1,
    10_000,
  );
  const sessionTtlSeconds = parsePositiveInt(
    env.SESSION_TTL_SECONDS,
    900,
    'SESSION_TTL_SECONDS',
    30,
    86400,
  );
  const sessionRenewGraceSeconds = parsePositiveInt(
    env.SESSION_RENEW_GRACE_SECONDS,
    300,
    'SESSION_RENEW_GRACE_SECONDS',
    0,
    3600,
  );
  const livekitTokenTtlSeconds = parsePositiveInt(
    env.LIVEKIT_TOKEN_TTL_SECONDS,
    900,
    'LIVEKIT_TOKEN_TTL_SECONDS',
    30,
    86400,
  );
  const joinRateLimitWindowMs = parsePositiveInt(
    env.JOIN_RATE_LIMIT_WINDOW_MS,
    60_000,
    'JOIN_RATE_LIMIT_WINDOW_MS',
    1000,
    3_600_000,
  );
  const joinRateLimitMaxAttempts = parsePositiveInt(
    env.JOIN_RATE_LIMIT_MAX_ATTEMPTS,
    20,
    'JOIN_RATE_LIMIT_MAX_ATTEMPTS',
    1,
    10_000,
  );
  const trustProxy = parseBool(env.TRUST_PROXY, false);
  const trustProxyHops = parsePositiveInt(env.TRUST_PROXY_HOPS, 1, 'TRUST_PROXY_HOPS', 1, 10);
  if (trustProxy && !allowDevDefaults && !publicBaseUrl) {
    throw new ConfigError('生产环境开启 TRUST_PROXY 时必须配置 PUBLIC_BASE_URL');
  }
  const updatesDir = path.resolve(env.UPDATES_DIR?.trim() || 'updates-data');
  const logRequests = parseBool(env.LOG_REQUESTS, true);

  const devMode =
    allowDevDefaults ||
    livekitApiKey === DEV_LIVEKIT_API_KEY ||
    livekitApiSecret === DEV_LIVEKIT_API_SECRET ||
    sessionSigningSecret === DEV_SESSION_SIGNING_SECRET;

  return {
    host,
    port,
    serverVersion: env.SERVER_VERSION?.trim() || '0.4.2',
    identityDb: env.TUOMENG_IDENTITY_DB?.trim() || path.resolve('data/identity.sqlite'),
    providers: configuredProviders(env, publicBaseUrl),
    betaPasscode,
    allowDevDefaults,
    devMode,
    livekitInternalUrl,
    livekitPublicUrl,
    livekitPublicPort,
    livekitApiKey,
    livekitApiSecret,
    sessionSigningSecret,
    publicBaseUrl,
    roomCreateSecret,
    maxMembersPerRoom,
    maxActiveRooms,
    sessionTtlSeconds,
    sessionRenewGraceSeconds,
    livekitTokenTtlSeconds,
    joinRateLimitWindowMs,
    joinRateLimitMaxAttempts,
    trustProxy,
    trustProxyHops,
    updatesDir,
    logRequests,
  };
}
