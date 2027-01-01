import 'diagnostics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../platform/platform_bridge.dart';
import '../platform/update_preflight.dart';
import 'installer_transfer.dart';
import 'models.dart';

/// 编译期可注入的更新签名公钥（32 字节原始 Ed25519 公钥标准 Base64）与更新渠道。
const String kCompileTimeUpdatePubKey = String.fromEnvironment(
  'TUOMENG_UPDATE_PUBKEY',
  defaultValue: '',
);
const String kCompileTimeUpdateChannel = String.fromEnvironment(
  'TUOMENG_UPDATE_CHANNEL',
  defaultValue: 'stable',
);

/// 更新流程状态。
enum UpdateCheckPhase {
  idle,
  checking,
  upToDate,
  available,
  prefetched,
  downloading,
  verifying,
  installing,
  readyToInstall,
  blockedInCall,
  error,
}

/// 客户端更新状态快照。
class UpdateStateSnapshot {
  const UpdateStateSnapshot({
    required this.phase,
    required this.currentVersion,
    required this.currentBuildNumber,
    required this.channel,
    this.availableRelease,
    this.message,
    this.downloadProgress,
    this.verifiedInstallerPath,
    this.requiresAppExit = false,
  });

  final UpdateCheckPhase phase;
  final String currentVersion;
  final int currentBuildNumber;
  final String channel;
  final UpdatePlatformArtifact? availableRelease;
  final String? message;
  final double? downloadProgress;
  final String? verifiedInstallerPath;
  final bool requiresAppExit;

  bool get isPrepared =>
      phase == UpdateCheckPhase.prefetched && verifiedInstallerPath != null;

  bool get hasAvailableUpdate =>
      availableRelease != null &&
      availableRelease!.buildNumber > currentBuildNumber;

  bool get requiresUpdate => hasAvailableUpdate &&
      (availableRelease!.mandatory || currentBuildNumber < availableRelease!.minSupportedBuild);

  bool shouldPrompt(int dismissedBuild) =>
      hasAvailableUpdate && (requiresUpdate || availableRelease!.buildNumber > dismissedBuild);

  UpdateStateSnapshot copyWith({
    UpdateCheckPhase? phase,
    String? currentVersion,
    int? currentBuildNumber,
    String? channel,
    UpdatePlatformArtifact? availableRelease,
    bool clearAvailableRelease = false,
    String? message,
    double? downloadProgress,
    bool clearProgress = false,
    String? verifiedInstallerPath,
    bool? requiresAppExit,
  }) {
    return UpdateStateSnapshot(
      phase: phase ?? this.phase,
      currentVersion: currentVersion ?? this.currentVersion,
      currentBuildNumber: currentBuildNumber ?? this.currentBuildNumber,
      channel: channel ?? this.channel,
      availableRelease: clearAvailableRelease
          ? null
          : (availableRelease ?? this.availableRelease),
      message: message ?? this.message,
      downloadProgress: clearProgress
          ? null
          : (downloadProgress ?? this.downloadProgress),
      verifiedInstallerPath:
          verifiedInstallerPath ?? this.verifiedInstallerPath,
      requiresAppExit: requiresAppExit ?? this.requiresAppExit,
    );
  }
}

/// 自托管版本清单拉取、Ed25519 + SHA-256 双重校验与安全安装控制器。
///
/// 安全铁律（`docs/protocol-v1.md` 第 4 节）：
/// 1. 清单必须以原始 HTTP 响应体字节通过 `X-TuoMeng-Manifest-Signature` 的 Ed25519 验签；
/// 2. 安装包必须同时通过 SHA-256 与 `fileSignatureEd25519` 双重校验，任一失败立刻删临时文件并拒绝安装；
/// 3. 任何断网、超时、服务端异常或校验失败都绝不阻碍启动、进房和通话；
/// 4. 自动更新不打断通话。手动授权也必须先完成校验和退房，再启动安装器。
class TuoMengUpdateService extends ChangeNotifier {
  TuoMengUpdateService({
    required PlatformBridge bridge,
    required bool Function() isInActiveCall,
    VoidCallback? onExitForUpdate,
    http.Client? httpClient,
    String? publicKeyBase64,
    String? channel,
    String? currentVersionOverride,
    int? currentBuildNumberOverride,
    Duration timeout = const Duration(seconds: 15),
  }) : _bridge = bridge,
       _isInActiveCall = isInActiveCall,
       _onExitForUpdate = onExitForUpdate,
       _hasBuildOverride = currentBuildNumberOverride != null,
       _http = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _publicKeyBase64 = (publicKeyBase64 ?? kCompileTimeUpdatePubKey).trim(),
       _timeout = timeout,
       _state = UpdateStateSnapshot(
         phase: UpdateCheckPhase.idle,
         currentVersion: currentVersionOverride ?? '—',
         currentBuildNumber: currentBuildNumberOverride ?? 0,
         channel: (channel ?? kCompileTimeUpdateChannel).trim().isEmpty
             ? 'stable'
             : (channel ?? kCompileTimeUpdateChannel).trim(),
       );

  /// RFC 8410 Ed25519 SubjectPublicKeyInfo (SPKI) 12 字节 ASN.1 固定头部。
  static const List<int> _ed25519SpkiHeader = <int>[
    0x30,
    0x2A,
    0x30,
    0x05,
    0x06,
    0x03,
    0x2B,
    0x65,
    0x70,
    0x03,
    0x21,
    0x00,
  ];
  static final RegExp _safeFilenameRegex = RegExp(r'^[A-Za-z0-9._-]+$');

  final PlatformBridge _bridge;
  final bool Function() _isInActiveCall;
  final VoidCallback? _onExitForUpdate;
  final bool _hasBuildOverride;
  final http.Client _http;
  final bool _ownsHttpClient;
  final String _publicKeyBase64;
  final Duration _timeout;

  UpdateStateSnapshot _state;
  bool _disposed = false;
  Future<void>? _versionLoad;
  Future<UpdateStateSnapshot>? _operation;
  String? _checkedServer;
  bool _prefetching = false;
  bool _waitingToInstall = false;

  bool get busy => _operation != null;
  bool get isPrefetching =>
      _prefetching &&
      !_waitingToInstall &&
      (_state.phase == UpdateCheckPhase.downloading ||
          _state.phase == UpdateCheckPhase.verifying);

  UpdateStateSnapshot get state => _state;
  bool get hasConfiguredPublicKey =>
      tryParseEd25519PublicKey(_publicKeyBase64) != null;
  bool get supportsAutoInstall =>
      _bridge.supportedUpdateKind == PlatformUpdateKind.windowsInnoInstaller;
  bool get supportsInCallDownload =>
      supportsAutoInstall ||
      _bridge.supportedUpdateKind == PlatformUpdateKind.androidApk;

  // 启动、设置和横幅共享同一份下载和安装，避免重复点击启动第二个安装器。
  Future<UpdateStateSnapshot> _runOnce(
    Future<UpdateStateSnapshot> Function() run,
  ) {
    if (_disposed || _state.requiresAppExit) return Future.value(_state);
    return _operation ??= Future.microtask(run).whenComplete(() {
      _operation = null;
    });
  }

  /// 解析 Ed25519 公钥（优先支持 32 字节 raw Base64，同时兼容 44 字节 SPKI DER Base64）。
  static SimplePublicKey? tryParseEd25519PublicKey(String base64Key) {
    final trimmed = base64Key.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    try {
      final raw = base64Decode(trimmed);
      if (raw.length == 32) {
        return SimplePublicKey(raw, type: KeyPairType.ed25519);
      }
      if (raw.length == 44) {
        var headerMatches = true;
        for (var i = 0; i < _ed25519SpkiHeader.length; i++) {
          if (raw[i] != _ed25519SpkiHeader[i]) {
            headerMatches = false;
            break;
          }
        }
        if (headerMatches) {
          return SimplePublicKey(raw.sublist(12), type: KeyPairType.ed25519);
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 对原始字节执行 Ed25519 验签。
  static Future<bool> verifyEd25519Bytes({
    required List<int> data,
    required String signatureBase64,
    required String publicKeyBase64,
  }) async {
    final publicKey = tryParseEd25519PublicKey(publicKeyBase64);
    if (publicKey == null) {
      return false;
    }
    try {
      final sigBytes = base64Decode(signatureBase64.trim());
      if (sigBytes.length != 64) {
        return false;
      }
      final algorithm = Ed25519();
      return await algorithm.verify(
        data,
        signature: Signature(sigBytes, publicKey: publicKey),
      );
    } catch (_) {
      return false;
    }
  }

  /// 计算字节数组的 SHA-256 小写 64 位十六进制摘要。
  static String computeSha256Hex(List<int> bytes) {
    return crypto.sha256.convert(bytes).toString().toLowerCase();
  }

  /// 对已下载安装包文件执行 SHA-256 + Ed25519 双重校验；任一失败立刻删除文件。
  static Future<({bool ok, String? error})> verifyInstallerFileOrDelete({
    required File file,
    required String expectedSha256Hex,
    required String expectedSignatureBase64,
    required String publicKeyBase64,
  }) async {
    try {
      if (!await file.exists()) {
        return (ok: false, error: '安装包临时文件不存在');
      }
      final actualSha = (await crypto.sha256.bind(file.openRead()).first).toString();
      final normalizedExpectedSha = expectedSha256Hex.trim().toLowerCase();
      if (normalizedExpectedSha.length != 64 ||
          actualSha != normalizedExpectedSha) {
        await _safeDeleteFile(file);
        return (ok: false, error: '安装包 SHA-256 校验不匹配，已自动删除并中止安装');
      }

      // The v1 signature is over the original bytes. Preserve that contract
      // for old packages. Never substitute a checksum for a file signature.
      final sigOk = await verifyEd25519Bytes(
        data: await file.readAsBytes(),
        signatureBase64: expectedSignatureBase64,
        publicKeyBase64: publicKeyBase64,
      );
      if (!sigOk) {
        await _safeDeleteFile(file);
        return (ok: false, error: '安装包 Ed25519 签名验证失败，已自动删除并中止安装');
      }
      return (ok: true, error: null);
    } catch (_) {
      await _safeDeleteFile(file);
      return (ok: false, error: '无法确认安装包是否完整，已暂停安装。');
    }
  }

  // Only reclaim older, strictly named packages of this platform in our own
  // update directory. Leave unrelated files, newer releases and links alone.
  static Future<void> _reclaimOlderPackages(Directory dir, String filename) async {
    final package = RegExp(
      r'^TuoMeng-(\d+)\.(\d+)\.(\d+)-(windows-x64-setup\.exe|android-universal\.apk)(?:\.[0-9a-fA-F]{64}\.part)?$',
    );
    final current = package.firstMatch(filename);
    if (current == null) return;
    try {
      await for (final file in dir.list(followLinks: false)) {
        if (file is! File) continue;
        final other = package.firstMatch(p.basename(file.path));
        if (other == null || other[4] != current[4]) continue;
        for (var i = 1; i <= 3; ++i) {
          final order = int.parse(other[i]!).compareTo(int.parse(current[i]!));
          if (order < 0) await _safeDeleteFile(file);
          if (order != 0) break;
        }
      }
    } catch (error) {
      Diagnostics.issue('fileCleanup', error);
    }
  }

  static Future<String> _digestInstaller(String path) async =>
      (await crypto.sha256.bind(File(path).openRead()).first).toString();

  static Future<void> _safeDeleteFile(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (error) { Diagnostics.issue('fileCleanup',error); }
  }

  // 在独立线程读取并核对整个包，避免大文件校验卡住登录或进房。
  static Future<({bool ok, String? error})> _verifyInBackground(
    ({String path, String sha, String signature, String key}) input,
  ) => verifyInstallerFileOrDelete(
    file: File(input.path),
    expectedSha256Hex: input.sha,
    expectedSignatureBase64: input.signature,
    publicKeyBase64: input.key,
  );

  /// 从运行包元数据加载当前版本号与构建号。
  Future<void> ensurePackageInfoLoaded() => _versionLoad ??= _loadVersion();

  Future<void> _loadVersion() async {
    if (_hasBuildOverride) return;
    try {
      final info = await PackageInfo.fromPlatform().timeout(_timeout);
      final parsedBuild = int.tryParse(info.buildNumber) ?? 0;
      _state = _state.copyWith(
        currentVersion: info.version.isNotEmpty
            ? info.version
            : _state.currentVersion,
        currentBuildNumber: parsedBuild,
      );
      _safeNotify();
      // 只在新版本已经启动后回收本版本的安装缓存。保留下载中的 .part 和其他所有文件。
      final android =
          _bridge.supportedUpdateKind == PlatformUpdateKind.androidApk;
      if ((supportsAutoInstall || android) &&
          parsedBuild > 0 &&
          !_disposed &&
          _safeFilenameRegex.hasMatch(info.version) &&
          !info.version.contains('..')) {
        final profile = await _bridge.getProfileStorageDirectory();
        final name = android
            ? 'TuoMeng-${info.version}-android-universal.apk'
            : 'TuoMeng-${info.version}-windows-x64-setup.exe';
        await _safeDeleteFile(File(p.join(profile, 'updates', name)));
      }
    } catch (_) {
      // 无法识别当前构建号时不降级、不重复安装。
    }
  }

  /// 检查服务端是否有新版本（任何异常均静默安全降级，绝不抛错阻塞启动或进房）。
  Future<UpdateStateSnapshot> checkForUpdates({
    required String serverUrl,
    bool autoInstallIfIdle = false,
    bool Function()? canAutoInstall,
  }) => _runOnce(() => _check(serverUrl, autoInstallIfIdle, canAutoInstall));

  Future<UpdateStateSnapshot> _check(
    String serverUrl,
    bool autoInstallIfIdle,
    bool Function()? canAutoInstall,
  ) async {
    await ensurePackageInfoLoaded();
    if (_disposed) return _state;
    final previous = _state;
    final previousServer = _checkedServer;
    _checkedServer = null;
    _state = UpdateStateSnapshot(
      phase: UpdateCheckPhase.idle,
      currentVersion: _state.currentVersion,
      currentBuildNumber: _state.currentBuildNumber,
      channel: _state.channel,
    );
    if (_state.currentBuildNumber <= 0) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '无法确认当前版本，已暂停更新。可以继续使用托梦。',
      );
      _safeNotify();
      return _state;
    }

    if (serverUrl.trim().isEmpty) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.idle,
        message: '未配置服务器地址，已跳过更新检查',
      );
      _safeNotify();
      return _state;
    }

    final checkedServer = InviteLinkParser.validateServerUrl(serverUrl);
    if (checkedServer.url == null) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        clearAvailableRelease: true,
        message:
            checkedServer.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final normalizedServer = checkedServer.url!;
    final reuse = previous.isPrepared && normalizedServer == previousServer;
    UpdateStateSnapshot retainOnOutage() {
      _checkedServer = normalizedServer;
      _state = previous;
      _safeNotify();
      return _state;
    }

    if (!hasConfiguredPublicKey) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '这个安装包尚未开通应用内更新，请向服主获取新版安装包。',
      );
      _safeNotify();
      return _state;
    }

    _state = _state.copyWith(
      phase: UpdateCheckPhase.checking,
      message: '正在检查更新（渠道：${_state.channel}）...',
      clearProgress: true,
    );
    _safeNotify();

    try {
      final platformKey = _bridge.updatePlatformKey;
      final parts = platformKey.split('-');
      final platformParam = parts.first;
      final archParam = parts.length > 1 ? parts.sublist(1).join('-') : '';
      final uri = Uri.parse('$normalizedServer/api/v1/updates/manifest')
          .replace(
            queryParameters: <String, String>{
              'channel': _state.channel,
              'platform': platformParam,
              if (archParam.isNotEmpty) 'arch': archParam,
            },
          );

      final response = await _http.get(uri).timeout(_timeout);
      if (response.statusCode == 404) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.upToDate,
          clearAvailableRelease: true,
          message: '当前渠道暂无已发布的更新清单',
        );
        _safeNotify();
        return _state;
      }
      if (response.statusCode != 200) {
        if (reuse && response.statusCode >= 500) return retainOnOutage();
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          message: '更新服务暂不可用（HTTP ${response.statusCode}），不影响正常通话',
        );
        _safeNotify();
        return _state;
      }

      // 关键安全校验：对原始 HTTP 响应体字节执行 Ed25519 验签！
      final manifestSig =
          response.headers['x-tuomeng-manifest-signature'] ?? '';
      if (manifestSig.trim().isEmpty) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearAvailableRelease: true,
          message: '更新清单缺少 Ed25519 签名头，已拒绝采用',
        );
        _safeNotify();
        return _state;
      }

      final sigValid = await verifyEd25519Bytes(
        data: response.bodyBytes,
        signatureBase64: manifestSig,
        publicKeyBase64: _publicKeyBase64,
      );
      if (!sigValid) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearAvailableRelease: true,
          message: '更新清单 Ed25519 签名校验失败，已安全拦截（不影响正常使用）',
        );
        _safeNotify();
        return _state;
      }

      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('清单 JSON 结构异常');
      }
      final manifest = UpdateManifest.fromJson(decoded);
      if (decoded['schemaVersion'] != 1 ||
          decoded['channel'] != _state.channel) {
        throw const FormatException('更新渠道或格式不匹配');
      }
      final target = manifest.platformFor(platformKey);
      if (target == null || target.buildNumber <= _state.currentBuildNumber) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.upToDate,
          clearAvailableRelease: true,
          message:
              '已是最新版本（v${_state.currentVersion}+${_state.currentBuildNumber}）',
        );
        _safeNotify();
        return _state;
      }

      if (supportsAutoInstall &&
          (target.installerType != 'inno-setup' ||
              Uri.tryParse(target.url ?? '')?.pathSegments.lastOrNull !=
                  'TuoMeng-${target.version}-windows-x64-setup.exe')) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          message: '此版本缺少匹配的 Windows 安装程序，请联系服主。',
        );
        _safeNotify();
        return _state;
      }
      _checkedServer = normalizedServer;
      // Periodic checks still validate the fresh manifest. Don't repeatedly
      // read a large APK in a call when it describes the same verified file.
      // Restart and explicit install always re-verify the bytes from disk.
      final old = previous.availableRelease;
      final sameFile =
          reuse &&
          old != null &&
          old.version == target.version &&
          old.buildNumber == target.buildNumber &&
          old.url == target.url &&
          old.sha256 == target.sha256 &&
          old.sizeBytes == target.sizeBytes &&
          old.fileSignatureEd25519 == target.fileSignatureEd25519 &&
          (await File(previous.verifiedInstallerPath!).stat()).size == target.sizeBytes;
      _state = _state.copyWith(
        phase: sameFile ? UpdateCheckPhase.prefetched : UpdateCheckPhase.available,
        verifiedInstallerPath: sameFile ? previous.verifiedInstallerPath : null,
        availableRelease: target,
        message: sameFile
            ? '新版 ${target.version} 已下载并校验，可直接安装。'
            : '发现新版本 v${target.version}+${target.buildNumber}',
      );
      _safeNotify();

      if (autoInstallIfIdle &&
          supportsAutoInstall &&
          !_disposed &&
          !_isInActiveCall() &&
          (canAutoInstall?.call() ?? true)) {
        return await _download(
          serverUrl: normalizedServer,
          silent: true,
          canContinue: canAutoInstall,
        );
      }
      return _state;
    } catch (error) {
      if (reuse &&
          (error is SocketException || error is TimeoutException ||
              error is http.ClientException || error is HttpException)) {
        return retainOnOutage();
      }
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '检查更新失败（网络不可达或响应异常），不影响启动与进房',
      );
      _safeNotify();
      return _state;
    }
  }

  /// Cache the signed release without entering the platform installer, asking
  /// for install permissions, or touching any ongoing call.
  Future<UpdateStateSnapshot> prefetchUpdate({
    required String serverUrl,
    required bool Function() canContinue,
  }) => _runOnce(() async {
    if (!supportsInCallDownload ||
        !_state.hasAvailableUpdate ||
        _state.isPrepared ||
        !canContinue()) {
      return _state;
    }
    _prefetching = true;
    try {
      return await _download(
        serverUrl: serverUrl,
        silent: false,
        canContinue: canContinue,
        prefetchOnly: true,
      );
    } finally {
      _prefetching = false;
    }
  });

  Future<bool> _onWifi() async {
    final bridge = _bridge;
    if (bridge is! UpdateNetworkPolicy) return false;
    try {
      return await (bridge as UpdateNetworkPolicy).isUpdateOnWifi().timeout(_timeout);
    } catch (_) {
      // Missing permissions, an unknown network or a failed bridge must not
      // spend mobile data. Manual downloads remain available.
      return false;
    }
  }

  /// 下载、双重验签并触发平台安装器。
  ///
  /// 仅用户在本次通话里确认更新时传入 [leaveCallAfterVerification]。
  /// 自动检查永远不传这个回调，不能借用以前的自动更新偏好中断语音。
  Future<UpdateStateSnapshot> downloadAndInstallUpdate({
    required String serverUrl,
    bool silent = false,
    bool Function()? canContinue,
    Future<void> Function()? leaveCallAfterVerification,
  }) async {
    // A click during silent download joins that same transfer. Recheck the
    // dialog, endpoint and exact call session before acting on the click.
    if (_prefetching) {
      final target = _state.availableRelease;
      if (_waitingToInstall) return _operation ?? Future.value(_state);
      _waitingToInstall = true;
      _safeNotify();
      try {
        await _operation;
      } finally {
        _waitingToInstall = false;
      }
      if (!_state.isPrepared ||
          target != _state.availableRelease ||
          !(canContinue?.call() ?? true)) {
        return _state;
      }
    }
    return _runOnce(
      () => _download(
        serverUrl: serverUrl,
        silent: silent,
        canContinue: canContinue,
        leaveCallAfterVerification: leaveCallAfterVerification,
      ),
    );
  }

  Future<UpdateStateSnapshot> _download({
    required String serverUrl,
    required bool silent,
    required bool Function()? canContinue,
    Future<void> Function()? leaveCallAfterVerification,
    bool prefetchOnly = false,
  }) async {
    final target = _state.availableRelease;
    if (target == null || _disposed || (silent && !supportsAutoInstall)) {
      return _state;
    }
    final canLeave =
        supportsInCallDownload &&
        leaveCallAfterVerification != null &&
        _isInActiveCall();
    bool cancelled() => _disposed || !(canContinue?.call() ?? true);
    bool busy() =>
        cancelled() || (!prefetchOnly && !canLeave && _isInActiveCall());
    UpdateStateSnapshot pause() {
      _state = _state.copyWith(
        phase: prefetchOnly
            ? UpdateCheckPhase.available
            : UpdateCheckPhase.blockedInCall,
        clearProgress: true,
        message: prefetchOnly && !cancelled()
            ? '连接 Wi-Fi 后会自动预下载。点「立即更新」可用当前网络下载，可能消耗流量。'
            : '更新已暂停。需要时可再次点击更新。',
      );
      _safeNotify();
      return _state;
    }

    if (busy()) return pause();
    if (InviteLinkParser.normalizeServerUrl(serverUrl) != _checkedServer) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        clearAvailableRelease: true,
        message: '服务入口已变化，请重新检查更新。',
      );
      _safeNotify();
      return _state;
    }

    // iOS 走 TestFlight 引导，无本地安装包下载流程。
    if (_bridge.supportedUpdateKind == PlatformUpdateKind.iosTestFlight) {
      final result = await _bridge.triggerPlatformUpdate(
        PlatformUpdateRequest(
          kind: PlatformUpdateKind.iosTestFlight,
          version: target.version,
          buildNumber: target.buildNumber,
          testFlightUrl: target.testflightUrl,
        ),
      );
      _state = _state.copyWith(
        phase: result.launched
            ? UpdateCheckPhase.readyToInstall
            : UpdateCheckPhase.error,
        message: result.message,
        requiresAppExit: result.requiresAppExit,
      );
      _safeNotify();
      return _state;
    }

    final checkedServer = InviteLinkParser.validateServerUrl(serverUrl);
    final rawUrl = target.url?.trim() ?? '';
    final expectedSha = target.sha256?.trim() ?? '';
    final expectedFileSig = target.fileSignatureEd25519?.trim() ?? '';
    if (checkedServer.url == null) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message:
            checkedServer.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final normalizedServer = checkedServer.url!;
    if (rawUrl.isEmpty || expectedSha.isEmpty || expectedFileSig.isEmpty) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '更新清单缺少安装包地址或校验签名，已中止安装',
      );
      _safeNotify();
      return _state;
    }

    final resolvedDownloadUrl =
        rawUrl.startsWith('http://') || rawUrl.startsWith('https://')
        ? rawUrl
        : '$normalizedServer${rawUrl.startsWith('/') ? rawUrl : '/$rawUrl'}';
    final checkedDownload = TransportSecurityPolicy.validateHttpUri(
      resolvedDownloadUrl,
    );
    if (checkedDownload.uri == null) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message:
            checkedDownload.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final downloadUri = checkedDownload.uri!;

    final filename = downloadUri.pathSegments.isNotEmpty
        ? downloadUri.pathSegments.last
        : 'tuomeng-update.bin';
    if (!_safeFilenameRegex.hasMatch(filename) ||
        filename.contains('..') ||
        (_bridge.supportedUpdateKind == PlatformUpdateKind.androidApk &&
            !filename.toLowerCase().endsWith('.apk'))) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '更新包文件名不合法，已安全拒绝下载',
      );
      _safeNotify();
      return _state;
    }

    File? downloadedFile;
    final prepared = _state.isPrepared;
    final wifiOnly =
        prefetchOnly && _bridge.supportedUpdateKind == PlatformUpdateKind.androidApk;
    try {
      final profileDir = await _bridge.getProfileStorageDirectory();
      final updatesDir = Directory(p.join(profileDir, 'updates'));
      if (!await updatesDir.exists()) {
        await updatesDir.create(recursive: true);
      }
      final finalPath = p.join(updatesDir.path, filename);
      final cached = File(finalPath);
      final preflight = _bridge is UpdatePreflight ? _bridge as UpdatePreflight : null;
      final size = target.sizeBytes;
      if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(expectedSha)) {
        throw const FormatException('清单缺少正确的文件校验信息');
      }
      if (prefetchOnly && (size == null || size <= 0)) {
        // Without a signed size, do not start an unbounded silent download.
        return _state;
      }
      final haveCache = await cached.exists() &&
          (size == null || size == await cached.length());
      if (prepared && !haveCache) {
        // A click on “install” must never silently start a new network transfer.
        await _safeDeleteFile(cached);
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearProgress: true,
          message: '安装包已丢失或发生变化，请重新下载。',
        );
        _safeNotify();
        return _state;
      }
      if (preflight != null && size != null && size > 0) {
        final free = await preflight.updateFreeBytes(updatesDir.path);
        if (free != null && free < (size * (haveCache ? 1.2 : 2.2)).ceil()) {
          _state = _state.copyWith(
            phase: UpdateCheckPhase.error, clearProgress: true,
            message: '存储空间不足，请先腾出安装空间。当前通话不会中断。',
          );
          _safeNotify();
          return _state;
        }
      }
      if (haveCache) {
        downloadedFile = cached;
      } else {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.downloading,
          downloadProgress: 0.0,
          message: prefetchOnly ? '正在后台预下载新版托梦…' : '正在下载新版托梦…',
        );
        _safeNotify();
        downloadedFile = File('$finalPath.$expectedSha.part');
        final complete = await fetchInstaller(
          client: _http, uri: downloadUri, timeout: _timeout, file: downloadedFile,
          size: size, cancelled: busy,
          networkAllowed: wifiOnly ? _onWifi : null,
          progress: (value) {
            _state = _state.copyWith(downloadProgress: value);
            _safeNotify();
          },
        );
        if (!complete) {
          if (!prefetchOnly) await _safeDeleteFile(downloadedFile);
          return pause();
        }
      }

      _state = _state.copyWith(
        phase: UpdateCheckPhase.verifying,
        downloadProgress: 1.0,
        message: '正在确认安装包来源和内容完整性…',
      );
      _safeNotify();

      final verifyResult = await compute(_verifyInBackground, (
        path: downloadedFile.path,
        sha: expectedSha,
        signature: expectedFileSig,
        key: _publicKeyBase64,
      ));
      if (!verifyResult.ok) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearProgress: true,
          message: verifyResult.error ?? '更新包安全校验失败，已删除文件',
        );
        _safeNotify();
        return _state;
      }

      if (downloadedFile.path != finalPath) {
        downloadedFile = await downloadedFile.rename(finalPath);
      }
      if (prefetchOnly) {
        if (cancelled()) return pause();
        await _reclaimOlderPackages(updatesDir, filename);
        if (cancelled()) return pause();
        _state = _state.copyWith(
          phase: UpdateCheckPhase.prefetched,
          clearProgress: true,
          verifiedInstallerPath: finalPath,
          message: '新版 ${target.version} 已下载并校验，可直接安装。',
        );
        _safeNotify();
        return _state;
      }
      if (preflight != null && !busy()) {
        final failure = await preflight.prepareVerifiedInstaller(finalPath);
        if (failure != null) {
          _state = _state.copyWith(
            phase: UpdateCheckPhase.error, clearProgress: true,
            verifiedInstallerPath: finalPath, message: failure,
          );
          _safeNotify();
          return _state;
        }
        // Going to Android settings can take an arbitrary time. Re-read the
        // digest of the signed bytes before disconnecting the original call.
        if (_bridge.supportedUpdateKind == PlatformUpdateKind.androidApk &&
            await compute(_digestInstaller, downloadedFile.path) !=
                expectedSha.toLowerCase()) {
          throw const FormatException('授权期间安装包已变化');
        }
      }
      // 异步下载、校验或切换页面时随时可能开始连接。启动前最后再看一次。
      if (busy()) {
        if (!haveCache) await _safeDeleteFile(downloadedFile);
        return pause();
      }

      // 只在文件已验签并成功落盘之后离开用户授权的这次通话。
      // 通话、服务入口或弹窗发生变化，都不能用旧授权结束另一场通话。
      if (canLeave && _isInActiveCall()) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.installing,
          clearProgress: true,
          message: '安装包校验通过，正在断开语音…',
        );
        _safeNotify();
        if (cancelled()) {
          if (!haveCache) await _safeDeleteFile(downloadedFile);
          return pause();
        }
        try {
          await leaveCallAfterVerification();
        } catch (_) {
          if (!haveCache) await _safeDeleteFile(downloadedFile);
          _state = _state.copyWith(
            phase: UpdateCheckPhase.error,
            message: '未能确认语音已断开，已停止安装。请检查通话状态后重试。',
          );
          _safeNotify();
          return _state;
        }
      }
      if (cancelled() || _isInActiveCall()) {
        if (!haveCache) await _safeDeleteFile(downloadedFile);
        return pause();
      }
      _state = _state.copyWith(
        phase: UpdateCheckPhase.installing,
        clearProgress: true,
        message: '正在启动安装程序…',
      );
      _safeNotify();
      if (cancelled() || _isInActiveCall()) {
        if (!haveCache) await _safeDeleteFile(downloadedFile);
        return pause();
      }
      final triggerResult = await _bridge.triggerPlatformUpdate(
        PlatformUpdateRequest(
          kind: _bridge.supportedUpdateKind,
          version: target.version,
          buildNumber: target.buildNumber,
          verifiedInstallerPath: downloadedFile.path,
          testFlightUrl: target.testflightUrl,
          silent: silent,
        ),
      );

      final exitAfterLaunch =
          supportsAutoInstall &&
          triggerResult.launched &&
          triggerResult.requiresAppExit;
      _state = _state.copyWith(
        phase: triggerResult.launched
            ? UpdateCheckPhase.readyToInstall
            : UpdateCheckPhase.error,
        clearProgress: true,
        verifiedInstallerPath: downloadedFile.path,
        requiresAppExit: exitAfterLaunch,
        message: triggerResult.message,
      );
      _safeNotify();
      if (exitAfterLaunch) _onExitForUpdate?.call();
      return _state;
    } catch (error) {
      final resumable = downloadedFile != null &&
          downloadedFile.path.endsWith('.part') && (target.sizeBytes ?? 0) > 0 &&
          (error is SocketException || error is TimeoutException ||
              error is http.ClientException || error is HttpException);
      if (downloadedFile != null && !resumable) {
        await _safeDeleteFile(downloadedFile);
      }
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        clearProgress: true,
        message: resumable ? '下载暂时中断。再次点击更新可继续下载。'
            : _state.phase == UpdateCheckPhase.installing
            ? '无法启动安装程序，当前版本仍可使用。请重试。'
            : '下载或校验更新失败，已清理临时文件（不影响正常使用）',
      );
      _safeNotify();
      return _state;
    }
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_ownsHttpClient) {
      _http.close();
    }
    super.dispose();
  }
}
