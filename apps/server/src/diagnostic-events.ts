import { Errors } from './errors.js';
import { alias, digest } from './monitor-access.js';

export const day = 86_400_000;
export type Values = Record<string, string | number | boolean>;
export interface DiagnosticEvent {
  at: number;
  kind: string;
  source: 'client' | 'server' | 'media';
  level: 'info' | 'warn' | 'error';
  data: Values;
  device?: string;
  user?: string;
  platform?: string;
  version?: string;
  unique?: string;
}

const allowed = new Set([
  'app.start',
  'app.lifecycle',
  'app.error',
  'account.session',
  'api.request',
  'voice.join',
  'voice.state',
  'voice.reconnect',
  'voice.transport',
  'voice.quality',
  'voice.gap',
  'voice.leave',
  'voice.disconnect',
  'audio.state',
  'audio.issue',
  'network.route',
  'chat.transfer',
  'app.update',
]);
const keys = new Set(
  (
    'phase attempt code reason durationMs delayMs route rttMs lossPct jitterMs sendKbps recvKbps operation ' +
    'status method count bytes muted deafened hostMuted interrupted publishing permission input output outputRoute ' +
    'quality voiceMode deviceCount direct background connected missing packetLoss sampleMs call seq elapsedMs ' +
    'category stalled endpoint uptimeMs skipped trace'
  ).split(' '),
);
const enums = new Set(
  (
    'phase code reason route operation status method permission input output outputRoute ' +
    'quality voiceMode category endpoint trace'
  ).split(' '),
);

function record(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}
function invalid(): never {
  throw Errors.invalidInput('诊断批次格式不正确');
}

export function cleanData(raw: unknown): Values {
  if (!record(raw)) return {};
  const data: Values = {};
  for (const [key, v] of Object.entries(raw)) {
    if (!keys.has(key)) continue;
    if (typeof v === 'boolean' || (typeof v === 'number' && Number.isFinite(v) && Math.abs(v) < 1e12))
      data[key] = v;
    else if (
      typeof v === 'string' &&
      enums.has(key) &&
      (key === 'trace'
        ? /^[a-f0-9]{16}$/.test(v)
        : /^[a-zA-Z0-9_.-]{1,60}$/.test(v) && !/(?:\d+\.){3}\d+|[a-z0-9]{36,}/i.test(v))
    )
      data[key] = v;
  }
  return data;
}

// Only structured values enter the store. Body, nickname, invite, exception
// text, file names and transport credentials are not diagnostic fields.
export function readEvents(
  body: Record<string, unknown>,
  account: string,
  now = Date.now(),
): DiagnosticEvent[] {
  const { device, platform, version, events } = body;
  if (
    typeof device !== 'string' ||
    !/^[a-f0-9]{8}[a-f0-9-]{8,28}$/i.test(device) ||
    typeof platform !== 'string' ||
    !['windows', 'android', 'ios', 'linux', 'macos'].includes(platform) ||
    typeof version !== 'string' ||
    !/^\d{1,5}\.\d{1,5}\.\d{1,5}(?:\+\d{1,9})?$/.test(version) ||
    !Array.isArray(events) ||
    !events.length ||
    events.length > 80
  )
    invalid();
  const user = alias(account);
  return events.map((raw): DiagnosticEvent => {
    if (!record(raw)) invalid();
    const { id, at, kind, level } = raw;
    if (
      typeof id !== 'string' ||
      !/^[A-Za-z0-9_-]{8,64}$/.test(id) ||
      typeof at !== 'number' ||
      !Number.isSafeInteger(at) ||
      typeof kind !== 'string' ||
      !allowed.has(kind) ||
      (level !== 'info' && level !== 'warn' && level !== 'error')
    )
      invalid();
    const data = cleanData(raw.data);
    const time = at > now + 120_000 || at < now - day * 30 ? now : at;
    if (time !== at) data.clockSkew = true;
    return {
      at: time,
      kind,
      level,
      source: 'client',
      user,
      device: device.slice(0, 8),
      platform,
      version,
      unique: digest([user, device, id].join('/')).slice(0, 32),
      data,
    };
  });
}

export function critical(e: DiagnosticEvent) {
  return (
    e.level === 'error' ||
    e.kind === 'voice.gap' ||
    e.kind === 'media.gap' ||
    e.kind === 'voice.disconnect' ||
    e.kind === 'media.disconnect' ||
    (e.kind === 'voice.reconnect' && (e.data.phase === 'start' || Number(e.data.attempt) === 1)) ||
    (e.kind === 'voice.quality' && (Number(e.data.lossPct) >= 10 || Number(e.data.rttMs) >= 500))
  );
}
