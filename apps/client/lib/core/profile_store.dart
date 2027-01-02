import 'diagnostics.dart';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../platform/platform_bridge.dart';
import 'models.dart';

/// 按 `--profile=<name>` 隔离的本地配置模型。
///
/// 严禁硬编码任何私人服务器地址或密钥；默认 `serverUrl` 为空。
class UserProfileSettings {
  const UserProfileSettings({
    required this.clientId,
    this.serverUrl = '',
    this.nickname = '',
    this.lastRoomName = '托梦小队',
    this.inputMode = VoiceInputMode.vad,
    this.mobileUnmuteRequired = false,
    this.manualMuted = false,
    this.deafened = false,
    this.listeningLevels = const {},
    this.autoBalanceTeammates = true,
    this.shareWidth = 1280,
    this.shareHeight = 720,
    this.shareFps = 30,
    this.shareKbps = 2500,
    this.voiceQuality = VoiceQuality.standard,
    this.pttVirtualKeyCode = 0x56,
    this.pttModifiers = 0,
    this.voiceSensitivity = 50,
    this.gameHud = false,
    this.gameHudPassthrough = true,
    this.callHotkeys = false,
    this.pttReleaseDelayMs = 180,
    this.audioProcessing = const AudioProcessingSettings(),
    this.enhancedNoiseSuppression = false,
    this.legacyEcho = false,
    bool? playbackSuppressionEnabled,
    this.playbackMode = PlaybackMode.auto,
    this.speakerModes = const {},
    this.microphoneGainPercent = 100,
    this.selectedInputDeviceId,
    this.selectedOutputDeviceId,
    this.preferredOutputRoute = AudioOutputRoute.unknown,
    this.channelSoundsEnabled = true,
    this.autoCheckUpdates = true,
    this.autoUpdateWhenIdle = false,
    this.dismissedUpdateBuild = 0,
  }) : _playbackSuppressionEnabled = playbackSuppressionEnabled;

  final String clientId;
  static int _qualityValue(Object? value, int min, int max, int fallback) =>
      value is int && value >= min && value <= max ? value : fallback;
  final String serverUrl;
  final String nickname;
  final String lastRoomName;
  final VoiceInputMode inputMode;

  /// Migrated mobile profiles stay muted across restarts until the user
  /// explicitly opens the microphone in a call.
  final bool mobileUnmuteRequired;
  final bool manualMuted;
  final bool deafened;
  final Map<String, double> listeningLevels;
  final bool autoBalanceTeammates;
  // Remember quality only. A previous source or permission is never consent.
  final int shareWidth, shareHeight, shareFps, shareKbps;
  final VoiceQuality voiceQuality;
  final int pttVirtualKeyCode;
  final int pttModifiers;
  final int voiceSensitivity;
  final bool gameHud, gameHudPassthrough, callHotkeys;
  final int pttReleaseDelayMs;
  final AudioProcessingSettings audioProcessing;
  final bool enhancedNoiseSuppression;
  final bool legacyEcho;
  final bool? _playbackSuppressionEnabled;
  bool get playbackSuppressionEnabled =>
      _playbackSuppressionEnabled ?? audioProcessing.echoCancellation;
  final PlaybackMode playbackMode;
  final Map<String, PlaybackMode> speakerModes;
  final int microphoneGainPercent;
  final String? selectedInputDeviceId;
  final String? selectedOutputDeviceId;
  final AudioOutputRoute preferredOutputRoute;
  final bool channelSoundsEnabled;
  final bool autoCheckUpdates;
  final bool autoUpdateWhenIdle;
  final int dismissedUpdateBuild;

  PttKeyBinding get pttKeyBinding => PttKeyBinding.fromVirtualKeyCode(
    pttVirtualKeyCode,
    modifiers: pttModifiers,
  );

  UserProfileSettings copyWith({
    String? clientId,
    String? serverUrl,
    String? nickname,
    String? lastRoomName,
    VoiceInputMode? inputMode,
    bool? mobileUnmuteRequired,
    bool? manualMuted,
    bool? deafened,
    Map<String, double>? listeningLevels,
    bool? autoBalanceTeammates,
    int? shareWidth,
    int? shareHeight,
    int? shareFps,
    int? shareKbps,
    VoiceQuality? voiceQuality,
    int? pttVirtualKeyCode,
    int? pttModifiers,
    int? voiceSensitivity,
    bool? gameHud,
    bool? gameHudPassthrough,
    bool? callHotkeys,
    int? pttReleaseDelayMs,
    AudioProcessingSettings? audioProcessing,
    bool? enhancedNoiseSuppression,
    bool? legacyEcho,
    bool? playbackSuppressionEnabled,
    PlaybackMode? playbackMode,
    Map<String, PlaybackMode>? speakerModes,
    int? microphoneGainPercent,
    String? selectedInputDeviceId,
    bool clearSelectedInputDevice = false,
    String? selectedOutputDeviceId,
    bool clearSelectedOutputDevice = false,
    AudioOutputRoute? preferredOutputRoute,
    bool? channelSoundsEnabled,
    bool? autoCheckUpdates,
    bool? autoUpdateWhenIdle,
    int? dismissedUpdateBuild,
  }) {
    return UserProfileSettings(
      clientId: clientId ?? this.clientId,
      serverUrl: serverUrl ?? this.serverUrl,
      nickname: nickname ?? this.nickname,
      lastRoomName: lastRoomName ?? this.lastRoomName,
      inputMode: inputMode ?? this.inputMode,
      mobileUnmuteRequired: mobileUnmuteRequired ?? this.mobileUnmuteRequired,
      manualMuted: manualMuted ?? this.manualMuted,
      deafened: deafened ?? this.deafened,
      listeningLevels: listeningLevels ?? this.listeningLevels,
      autoBalanceTeammates: autoBalanceTeammates ?? this.autoBalanceTeammates,
      shareWidth: shareWidth ?? this.shareWidth,
      shareHeight: shareHeight ?? this.shareHeight,
      shareFps: shareFps ?? this.shareFps,
      shareKbps: shareKbps ?? this.shareKbps,
      voiceQuality: voiceQuality ?? this.voiceQuality,
      pttVirtualKeyCode: pttVirtualKeyCode ?? this.pttVirtualKeyCode,
      pttModifiers: pttModifiers ?? this.pttModifiers,
      voiceSensitivity: (voiceSensitivity ?? this.voiceSensitivity).clamp(
        0,
        100,
      ),
      gameHud: gameHud ?? this.gameHud,
      gameHudPassthrough: gameHudPassthrough ?? this.gameHudPassthrough,
      callHotkeys: callHotkeys ?? this.callHotkeys,
      pttReleaseDelayMs: pttReleaseDelayMs ?? this.pttReleaseDelayMs,
      audioProcessing: audioProcessing ?? this.audioProcessing,
      enhancedNoiseSuppression:
          enhancedNoiseSuppression ?? this.enhancedNoiseSuppression,
      legacyEcho: legacyEcho ?? this.legacyEcho,
      playbackSuppressionEnabled:
          playbackSuppressionEnabled ?? this.playbackSuppressionEnabled,
      playbackMode: playbackMode ?? this.playbackMode,
      speakerModes: speakerModes ?? this.speakerModes,
      microphoneGainPercent:
          (microphoneGainPercent ?? this.microphoneGainPercent).clamp(0, 200),
      selectedInputDeviceId: clearSelectedInputDevice
          ? null
          : (selectedInputDeviceId ?? this.selectedInputDeviceId),
      selectedOutputDeviceId: clearSelectedOutputDevice
          ? null
          : (selectedOutputDeviceId ?? this.selectedOutputDeviceId),
      preferredOutputRoute: preferredOutputRoute ?? this.preferredOutputRoute,
      channelSoundsEnabled: channelSoundsEnabled ?? this.channelSoundsEnabled,
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
      autoUpdateWhenIdle: autoUpdateWhenIdle ?? this.autoUpdateWhenIdle,
      dismissedUpdateBuild: dismissedUpdateBuild ?? this.dismissedUpdateBuild,
    );
  }

  Map<String, Object?> toJson() => {
    'clientId': clientId,
    'serverUrl': serverUrl,
    'nickname': nickname,
    'lastRoomName': lastRoomName,
    'inputMode': inputMode.name,
    if (mobileUnmuteRequired) 'mobileUnmuteRequired': true,
    'manualMuted': manualMuted,
    'deafened': deafened,
    'listeningLevels': listeningLevels,
    'autoBalanceTeammates': autoBalanceTeammates,
    'shareWidth': shareWidth,
    'shareHeight': shareHeight,
    'shareFps': shareFps,
    'shareKbps': shareKbps,
    'voiceQuality': voiceQuality.name,
    'pttVirtualKeyCode': pttVirtualKeyCode,
    'pttModifiers': pttModifiers,
    'voiceSensitivity': voiceSensitivity,
    'gameHud': gameHud,
    'gameHudPassthrough': gameHudPassthrough,
    'callHotkeys': callHotkeys,
    'pttReleaseDelayMs': pttReleaseDelayMs,
    'audioProcessing': audioProcessing.toJson(),
    'enhancedNoiseSuppression': enhancedNoiseSuppression,
    'legacyEcho': legacyEcho,
    'playbackSuppressionEnabled': playbackSuppressionEnabled,
    'playbackMode': playbackMode.name,
    'speakerModes': speakerModes.map((id, v) => MapEntry(id, v.name)),
    'microphoneGainPercent': microphoneGainPercent,
    'selectedInputDeviceId': selectedInputDeviceId,
    'selectedOutputDeviceId': selectedOutputDeviceId,
    'preferredOutputRoute': preferredOutputRoute.name,
    'channelSoundsEnabled': channelSoundsEnabled,
    'autoCheckUpdates': autoCheckUpdates,
    'autoUpdateWhenIdle': autoUpdateWhenIdle,
    'dismissedUpdateBuild': dismissedUpdateBuild,
  };

  static UserProfileSettings fromJson(
    Map<String, dynamic> json, {
    required String fallbackClientId,
  }) {
    final modeRaw = (json['inputMode'] ?? 'vad').toString();
    final routeRaw = (json['preferredOutputRoute'] ?? 'unknown').toString();
    final rawClientId = (json['clientId'] ?? '').toString().trim();
    return UserProfileSettings(
      clientId: rawClientId.isNotEmpty ? rawClientId : fallbackClientId,
      serverUrl: (json['serverUrl'] ?? '').toString(),
      nickname: (json['nickname'] ?? '').toString(),
      lastRoomName: (json['lastRoomName'] ?? '托梦小队').toString(),
      inputMode: modeRaw == 'ptt' ? VoiceInputMode.ptt : VoiceInputMode.vad,
      mobileUnmuteRequired: json['mobileUnmuteRequired'] == true,
      // Previous releases did not record the last mute choice. Only an
      // explicit, well-typed 'false' allows a microphone on migration.
      manualMuted: json['manualMuted'] != false,
      deafened: json['deafened'] == true,
      autoBalanceTeammates: json['autoBalanceTeammates'] != false,
      shareWidth: _qualityValue(json['shareWidth'], 320, 1920, 1280),
      shareHeight: _qualityValue(json['shareHeight'], 180, 1080, 720),
      shareFps: _qualityValue(json['shareFps'], 5, 60, 30),
      shareKbps: _qualityValue(json['shareKbps'], 150, 16000, 2500),
      listeningLevels: {
        if (json['listeningLevels'] is Map)
          for (final e in (json['listeningLevels'] as Map).entries)
            if (e.key is String && e.value is num)
              e.key as String: (e.value as num).clamp(0.0, 2.0).toDouble(),
      },
      voiceQuality: VoiceQuality.values.firstWhere(
        (q) => q.name == json['voiceQuality'],
        orElse: () => VoiceQuality.standard,
      ),
      voiceSensitivity: json['voiceSensitivity'] is int
          ? (json['voiceSensitivity'] as int).clamp(0, 100)
          : 50,
      gameHud: json['gameHud'] == true,
      gameHudPassthrough: json['gameHudPassthrough'] != false,
      callHotkeys: json['callHotkeys'] == true,
      pttModifiers: json['pttModifiers'] is int
          ? (json['pttModifiers'] as int).clamp(0, 7)
          : 0,
      pttVirtualKeyCode:
          (json['pttVirtualKeyCode'] as num?)?.toInt() ??
          PttKeyBinding.defaultBinding.virtualKeyCode,
      pttReleaseDelayMs: ((json['pttReleaseDelayMs'] as num?)?.toInt() ?? 180)
          .clamp(0, 1000),
      audioProcessing: AudioProcessingSettings.fromJson(
        json['audioProcessing'] is Map<String, dynamic>
            ? json['audioProcessing'] as Map<String, dynamic>
            : null,
      ),
      enhancedNoiseSuppression: json['enhancedNoiseSuppression'] == true,
      legacyEcho: json['legacyEcho'] == true,
      playbackSuppressionEnabled: json['playbackSuppressionEnabled'] is bool
          ? json['playbackSuppressionEnabled'] as bool
          : null,
      speakerModes: {
        if (json['speakerModes'] is Map)
          for (final item in (json['speakerModes'] as Map).entries)
            if (item.key is String)
              item.key as String: PlaybackMode.values.firstWhere(
                (v) => v.name == item.value,
                orElse: () => PlaybackMode.auto,
              ),
      },
      playbackMode: PlaybackMode.values.firstWhere(
        (mode) => mode.name == json['playbackMode'],
        orElse: () => PlaybackMode.auto,
      ),
      microphoneGainPercent: json['microphoneGainPercent'] is int
          ? (json['microphoneGainPercent'] as int).clamp(0, 200)
          : 100,
      selectedInputDeviceId: json['selectedInputDeviceId']?.toString(),
      selectedOutputDeviceId: json['selectedOutputDeviceId']?.toString(),
      preferredOutputRoute: AudioOutputRoute.values.firstWhere(
        (e) => e.name == routeRaw,
        orElse: () => AudioOutputRoute.unknown,
      ),
      channelSoundsEnabled: json['channelSoundsEnabled'] != false,
      autoCheckUpdates: json['autoCheckUpdates'] != false,
      autoUpdateWhenIdle: json['autoUpdateWhenIdle'] == true,
      dismissedUpdateBuild:
          (json['dismissedUpdateBuild'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 配置文件存取接口（便于单测与双开隔离）。
abstract class ProfileStore {
  Future<UserProfileSettings> load();
  Future<void> save(UserProfileSettings settings);
}

/// 优先按 `--profile=<name>` 独立目录落盘 JSON（避免 Windows 双开抢写同一个 SharedPreferences 文件），
/// 若目录不可用则自动降级到带 profile 前缀的 SharedPreferences。
class FileBackedProfileStore implements ProfileStore {
  FileBackedProfileStore({required PlatformBridge bridge, Uuid? uuid})
    : _bridge = bridge,
      _uuid = uuid ?? const Uuid();

  final PlatformBridge _bridge;
  final Uuid _uuid;

  String get _prefsKey => '${_bridge.preferencesKeyPrefix}tuomeng_profile_v1';
  bool _fallback = false;

  Future<File?> _resolveProfileFile() async {
    try {
      final dirPath = await _bridge.getProfileStorageDirectory();
      if (dirPath.trim().isEmpty) {
        return null;
      }
      final dir = Directory(dirPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return File(p.join(dir.path, 'profile_settings.json'));
    } catch (error) {
      Diagnostics.issue('settingsRead', error);
      return null;
    }
  }

  @override
  Future<UserProfileSettings> load() async {
    final fallbackId = _uuid.v4();
    final file = await _resolveProfileFile();
    if (file != null && await file.exists()) {
      try {
        final raw = await file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final settings = UserProfileSettings.fromJson(
            decoded,
            fallbackClientId: fallbackId,
          );
          // A crash mid-rename or a previous fallback write can leave a
          // valid but stale file. Never use that file to open the mic.
          final interrupted = await File('${file.path}.tmp').exists();
          try {
            _fallback = (await SharedPreferences.getInstance()).containsKey(
              _prefsKey,
            );
          } catch (error) {
            // A fully written profile remains authoritative when the secondary
            // preferences provider is unavailable (including desktop tests).
            Diagnostics.issue('settingsRead', error);
          }
          return interrupted || _fallback
              ? settings.copyWith(manualMuted: true)
              : settings;
        }
      } catch (error) {
        Diagnostics.issue('settingsRead', error);
        // 文件损坏时继续尝试 SharedPreferences 或初始化默认配置。
      }
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final loaded = UserProfileSettings.fromJson(
            decoded,
            fallbackClientId: fallbackId,
          );
          _fallback = true;
          final safe = loaded.copyWith(manualMuted: true);
          await save(safe);
          return safe;
        }
      }
    } catch (error) {
      Diagnostics.issue('settingsRead', error);
      // 无关紧要，返回新生成的隔离身份配置。
    }

    final initial = UserProfileSettings(
      clientId: fallbackId,
      manualMuted: true,
    );
    await save(initial);
    return initial;
  }

  // Device changes and the gain slider may save together. Only one writer
  // can own profile_settings.json.tmp at a time.
  Future<void>? _writes;

  @override
  Future<void> save(UserProfileSettings settings) =>
      _writes = (_writes ?? Future<void>.value()).then((_) => _write(settings));

  Future<void> _write(UserProfileSettings settings) async {
    final encoded = jsonEncode(settings.toJson());
    final file = await _resolveProfileFile();
    if (file != null) {
      try {
        final tmpFile = File('${file.path}.tmp');
        await tmpFile.writeAsString(encoded, flush: true);
        // Replace in one rename. Never leave a delete/rename gap in which
        // a restart could recover an old, unmuted preference.
        await tmpFile.rename(file.path);
        if (_fallback) {
          final prefs = await SharedPreferences.getInstance();
          _fallback = !await prefs.remove(_prefsKey);
        }
        return;
      } catch (error) {
        Diagnostics.issue('settingsWrite', error);
        // 退回到 SharedPreferences。
      }
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      _fallback = await prefs.setString(_prefsKey, encoded);
      if (!_fallback) {
        Diagnostics.issue(
          'settingsWrite',
          StateError('Preferences unavailable'),
        );
      }
    } catch (error) {
      Diagnostics.issue('settingsWrite', error);
      // Keep the pending in-memory choice even when neither store is writable.
    }
  }
}

/// 内存态配置存储（用于自动化单测与 Widget 测试）。
class InMemoryProfileStore implements ProfileStore {
  InMemoryProfileStore([UserProfileSettings? initial])
    : _current =
          initial ?? const UserProfileSettings(clientId: 'test-client-1');

  UserProfileSettings _current;

  @override
  Future<UserProfileSettings> load() async => _current;

  @override
  Future<void> save(UserProfileSettings settings) async {
    _current = settings;
  }
}
