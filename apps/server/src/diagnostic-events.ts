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
  'share.state',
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
    'quality voiceMode deviceCount direct background connected missing maxBitrate red packetLoss sampleMs call seq elapsedMs ' +
    'category stalled endpoint uptimeMs skipped trace p50Ms p95Ms transport candidate captureFrames referenceFrames echoDelayMs ' +
    'captureSession inputDbfs referenceDbfs apmDbfs filteredDbfs outputDbfs matchedFrames voicedFrames mutedFrames discontinuities reopens recoveries recoveryReason gainPercent ' +
    'sharing watching shareAudio videoWidth videoHeight videoFps videoDrops videoLimitKbps viewers videoSendKbps videoRecvKbps ' +
    'point autoGain echoCancellation noiseSuppression enhancedNoise legacyEcho suppressPlayback balance'
  ).split(' '),
);
// Only known protocol labels are retained. Arbitrary text must never be logged.
const labels: Record<string, Set<string>> = {
  point: new Set('before after periodic start recovery'.split(' ')),
  method: new Set('GET POST'.split(' ')),
  route: new Set('unknown checking physical system fallback udp websocket'.split(' ')),
  operation: new Set('auth.start auth.options auth.device auth.poll auth.local auth.renew auth.recovery auth.logout auth.recover auth.profile sessions.renew rooms.list rooms.join rooms.state rooms.leave rooms.lock rooms.invite rooms.kick rooms.mute rooms.create spaces.list spaces.join spaces.voice spaces.detail spaces.settings spaces.channels spaces.delete spaces.rotate spaces.leave spaces.members spaces.messages spaces.transfers spaces.files upload download text other'.split(' ')),
  phase: new Set('start attempt renewed retry restored expired cancelled missing failed stalled verify signedIn signedOut resumed inactive paused hidden detached idle connecting connected reconnecting disconnected checking upToDate available downloading verifying installing readyToInstall prefetched blockedInCall error success changed interrupted permission closed timeout resuming stopped complete'.split(' ')),
  code: new Set('TLS TIMEOUT DNS OFFLINE REFUSED RESET SOCKET HTTP FORMAT PLATFORM PERMISSION STATE UNSUPPORTED UNKNOWN FILE WEBSOCKET'.split(' ')),
  reason: new Set('cacheRead cacheWrite cacheCleanup fileCleanup settingsRead settingsWrite deviceStop mediaRelease memberState tray window signal media_absent capture sender noPackets mic_stalled sdk_timeout sdk_recover sdk_disconnect renew connect verify participant_removed room_deleted duplicate_identity server_restart offline probe timeout leave unknown unavailable silence stats route notification device microphone gain quality interruption server_shutdown network clientInitiated duplicateIdentity serverShutdown participantRemoved roomDeleted stateMismatch joinFailure disconnected signalClose roomClosed migration serverRestart userUnavailable userRejected sipTrunkFailure connectionTimeout mediaFailure signalLoss connectionClosed user replaced renewed reconnect playback processing signal_loss'.split(' ')),
  permission: new Set('granted denied permanentlyDenied restricted unsupported unknown'.split(' ')),
  input: new Set('system manual'.split(' ')),
  output: new Set('system manual'.split(' ')),
  outputRoute: new Set('earpiece speaker bluetooth wiredHeadset desktopDefault unknown'.split(' ')),
  voiceMode: new Set('vad ptt'.split(' ')),
  category: new Set('flutter platform lobby voice transport application stats device microphone update'.split(' ')),
  endpoint: new Set('default custom'.split(' ')),
  transport: new Set('udp tcp tls other'.split(' ')),
  candidate: new Set('host relay srflx prflx unknown'.split(' ')),
};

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
      (key === 'trace'
        ? /^[a-f0-9]{16}$/.test(v)
        : Object.hasOwn(labels, key) && labels[key]!.has(v))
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
