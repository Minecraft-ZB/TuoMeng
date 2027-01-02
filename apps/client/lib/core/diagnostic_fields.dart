part of 'diagnostics.dart';

// Redaction by construction. Never copy an exception, user input, token,
// nickname, file/device name, URL, ID, or arbitrary string into the journal.
const _kinds = {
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
};
const _numbers = {
  'videoWidth',
  'videoHeight',
  'videoFps',
  'videoDrops',
  'videoLimitKbps',
  'viewers',
  'videoSendKbps',
  'videoRecvKbps',
  'maxBitrate',
  'attempt',
  'durationMs',
  'delayMs',
  'rttMs',
  'p50Ms',
  'p95Ms',
  'captureFrames',
  'captureSession',
  'inputDbfs',
  'referenceDbfs',
  'apmDbfs',
  'filteredDbfs',
  'outputDbfs',
  'matchedFrames',
  'voicedFrames',
  'mutedFrames',
  'discontinuities',
  'reopens',
  'recoveries',
  'recoveryReason',
  'gainPercent',
  'referenceFrames',
  'echoDelayMs',
  'lossPct',
  'jitterMs',
  'sendKbps',
  'recvKbps',
  'status',
  'count',
  'bytes',
  'quality',
  'deviceCount',
  'missing',
  'packetLoss',
  'sampleMs',
  'call',
  'seq',
  'elapsedMs',
  'uptimeMs',
  'skipped',
};
const _flags = {
  'sharing',
  'watching',
  'shareAudio',
  'autoGain',
  'echoCancellation',
  'noiseSuppression',
  'enhancedNoise',
  'legacyEcho',
  'suppressPlayback',
  'balance',
  'red',
  'muted',
  'deafened',
  'hostMuted',
  'interrupted',
  'publishing',
  'direct',
  'background',
  'connected',
  'missing',
  'stalled',
};
const _routes = {
  'unknown',
  'checking',
  'physical',
  'system',
  'fallback',
  'udp',
  'websocket',
};
const _operations = {
  'auth.start',
  'auth.options',
  'auth.device',
  'auth.poll',
  'auth.local',
  'auth.renew',
  'auth.recovery',
  'auth.logout',
  'auth.recover',
  'auth.profile',
  'sessions.renew',
  'rooms.list',
  'rooms.join',
  'rooms.state',
  'rooms.leave',
  'rooms.lock',
  'rooms.invite',
  'rooms.kick',
  'rooms.mute',
  'rooms.create',
  'spaces.list',
  'spaces.join',
  'spaces.voice',
  'spaces.detail',
  'spaces.settings',
  'spaces.channels',
  'spaces.delete',
  'spaces.rotate',
  'spaces.leave',
  'spaces.members',
  'spaces.messages',
  'spaces.transfers',
  'spaces.files',
  'upload',
  'download',
  'text',
  'other',
};
final _enums = <String, Set<String>>{
  'point': {'before', 'after', 'periodic', 'start', 'recovery'},
  'method': {'GET', 'POST'},
  'route': _routes,
  'transport': {'udp','tcp','tls','other'},
  'candidate': {'host','relay','srflx','prflx','unknown'},
  'operation': _operations,
  'phase': {
    'start',
    'attempt',
    'renewed',
    'retry',
    'restored',
    'expired',
    'cancelled',
    'missing',
    'failed',
    'stalled',
    'verify',
    'signedIn',
    'signedOut',
    'resumed',
    'inactive',
    'paused',
    'hidden',
    'detached',
    'idle',
    'connecting',
    'connected',
    'reconnecting',
    'disconnected',
    'checking',
    'upToDate',
    'available',
    'downloading',
    'verifying',
    'installing',
    'readyToInstall',
    'prefetched',
    'blockedInCall',
    'error',
    'success',
    'changed',
    'interrupted',
    'permission',
    'closed',
    'timeout',
    'resuming',
    'stopped',
    'complete',
  },
  'code': {
    'TLS',
    'TIMEOUT',
    'DNS',
    'OFFLINE',
    'REFUSED',
    'RESET',
    'SOCKET',
    'HTTP',
    'FORMAT',
    'PLATFORM',
    'PERMISSION',
    'STATE',
    'UNSUPPORTED',
    'UNKNOWN',
    'FILE',
    'WEBSOCKET',
    for (final c in ApiErrorCode.values) c.wireCode,
  },
  'reason': {
    'cacheRead', 'cacheWrite', 'cacheCleanup', 'fileCleanup', 'settingsRead', 'settingsWrite', 'deviceStop', 'mediaRelease', 'memberState', 'tray', 'window',
    'signal',
    'media_absent',
    'capture',
    'processing',
    'sender',
    'noPackets',
    'mic_stalled',
    'sdk_timeout',
    'sdk_recover',
    'sdk_disconnect',
    'renew',
    'connect',
    'verify',
    'participant_removed',
    'room_deleted',
    'duplicate_identity',
    'server_restart',
    'offline',
    'probe',
    'timeout',
    'leave',
    'unknown',
    'unavailable',
    'silence',
    'stats',
    'route',
    'notification',
    'device',
    'microphone',
    'gain',
    'quality',
    'interruption',
    'server_shutdown',
    'network',
    'clientInitiated',
    'duplicateIdentity',
    'serverShutdown',
    'participantRemoved',
    'roomDeleted',
    'stateMismatch',
    'joinFailure',
    'disconnected',
    'signalClose',
    'roomClosed',
    'migration',
    'serverRestart',
    'userUnavailable',
    'userRejected',
    'sipTrunkFailure',
    'connectionTimeout',
    'mediaFailure',
    'signalLoss',
    'connectionClosed',
    'user',
    'replaced',
    'renewed',
    'reconnect',
  },
  'permission': {
    'granted',
    'denied',
    'permanentlyDenied',
    'restricted',
    'unsupported',
    'unknown',
  },
  'input': {'system', 'manual'},
  'output': {'system', 'manual'},
  'outputRoute': {
    'earpiece',
    'speaker',
    'bluetooth',
    'wiredHeadset',
    'desktopDefault',
    'unknown',
  },
  'voiceMode': {'vad', 'ptt'},
  'category': {
    'flutter',
    'platform',
    'lobby',
    'voice',
    'transport',
    'application',
    'stats',
    'device',
    'microphone',
    'update',
  },
  'endpoint': {'default', 'custom'},
};
final _trace = RegExp(r'^[a-f0-9]{16}$');
final _eventId = RegExp(r'^[a-f0-9]{16}_[0-9]{1,16}$');
bool _validVersion(Object? v) =>
    v is String &&
    RegExp(r'^\d{1,5}\.\d{1,5}\.\d{1,5}(?:\+\d{1,9})?$').hasMatch(v);

Map<String, Object?> _filter(Map<String, Object?> raw) {
  final data = <String, Object?>{};
  for (final e in raw.entries) {
    final k = e.key, v = e.value;
    if ((v is bool && _flags.contains(k)) ||
        (v is num && v.isFinite && v.abs() < 1e12 && _numbers.contains(k)) ||
        (v is String &&
            (k == 'trace'
                ? _trace.hasMatch(v)
                : _enums[k]?.contains(v) == true))) {
      data[k] = v;
    }
    if (data.length >= 32) break;
  }
  return data;
}

Map<String, dynamic>? _restore(Map<String, dynamic> row, int cutoff) {
  if (row['id'] is! String ||
      !_eventId.hasMatch(row['id']) ||
      row['at'] is! int ||
      row['at'] < cutoff ||
      row['at'] >= 9007199254740991 ||
      !_kinds.contains(row['kind']) ||
      !_validVersion(row['version']) ||
      !const {'info', 'warn', 'error'}.contains(row['level']) ||
      row['data'] is! Map<String, dynamic>) {
    return null;
  }
  return {
    'id': row['id'],
    'at': row['at'],
    'version': row['version'],
    'level': row['level'],
    'kind': row['kind'],
    'data': _filter(row['data']),
  };
}

String _operation(List<String> path) {
  final offset = path.indexOf('v1');
  if (offset < 0 || path.length < offset + 2) return 'other';
  final p = path.sublist(offset + 1);
  final area = p.first;
  if (p.length == 1) {
    if (area == 'spaces') return 'spaces.list';
    if (area == 'rooms') return 'rooms.create';
  }
  if (area == 'spaces' && p.length == 2 && p.last != 'join') {
    return 'spaces.detail';
  }
  final verb = p.length >= 5 && p[2] == 'channels'
      ? p[4]
      : (p.length > 2 ? p[2] : p.last);
  final op = '$area.$verb';
  return _operations.contains(op) ? op : 'other';
}

String _errorCode(Object? e) {
  if (e is ApiException) return e.code.wireCode;
  if (e is TimeoutException) return 'TIMEOUT';
  if (e is TlsException) return 'TLS';
  if (e is WebSocketException) return 'WEBSOCKET';
  if (e is SocketException ||
      e is http.ClientException ||
      e is PlatformException) {
    final msg = switch (e) {
      SocketException s => s.message,
      http.ClientException h => h.message,
      PlatformException p => '${p.code} ${p.message ?? ''}',
      _ => '',
    };
    final errno = e is SocketException ? e.osError?.errorCode : null;
    if (RegExp(
      'tls|ssl|handshake|certificate',
      caseSensitive: false,
    ).hasMatch(msg)) {
      return 'TLS';
    }
    if (RegExp('timeout|timed out', caseSensitive: false).hasMatch(msg) ||
        const {110, 10060}.contains(errno)) {
      return 'TIMEOUT';
    }
    if (RegExp(
          'failed host lookup|resolve host|unknownhost|dns',
          caseSensitive: false,
        ).hasMatch(msg) ||
        const {-2, 11001}.contains(errno)) {
      return 'DNS';
    }
    if (RegExp(
          'offline|unreachable|no network',
          caseSensitive: false,
        ).hasMatch(msg) ||
        const {101, 113, 10051, 10065}.contains(errno)) {
      return 'OFFLINE';
    }
    if (RegExp('refused', caseSensitive: false).hasMatch(msg) ||
        const {111, 10061}.contains(errno)) {
      return 'REFUSED';
    }
    if (RegExp(
          'reset|closed before|aborted',
          caseSensitive: false,
        ).hasMatch(msg) ||
        const {104, 10054, 10053}.contains(errno)) {
      return 'RESET';
    }
    if (RegExp('permission|denied', caseSensitive: false).hasMatch(msg)) {
      return 'PERMISSION';
    }
    if (e is PlatformException) return 'PLATFORM';
    if (e is SocketException) return 'SOCKET';
    return 'HTTP';
  }
  if (e is HttpException) return 'HTTP';
  if (e is FileSystemException) return 'FILE';
  if (e is FormatException) return 'FORMAT';
  if (e is StateError) return 'STATE';
  if (e is UnsupportedError) return 'UNSUPPORTED';
  return 'UNKNOWN';
}
