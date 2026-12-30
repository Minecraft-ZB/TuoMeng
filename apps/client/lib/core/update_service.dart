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
  downloading,
  verifying,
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

  bool get hasAvailableUpdate =>
      availableRelease != null &&
      availableRelease!.buildNumber > currentBuildNumber;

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
/// 4. 正在语音通话中严禁打断安装（必须等离房后执行）。
class TuoMengUpdateService extends ChangeNotifier {
  TuoMengUpdateService({
    required PlatformBridge bridge,
    required bool Function() isInActiveCall,
    http.Client? httpClient,
    String? publicKeyBase64,
    String? channel,
    String? currentVersionOverride,
    int? currentBuildNumberOverride,
    Duration timeout = const Duration(seconds: 15),
  })  : _bridge = bridge,
        _isInActiveCall = isInActiveCall,
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        _publicKeyBase64 = (publicKeyBase64 ?? kCompileTimeUpdatePubKey).trim(),
        _timeout = timeout,
        _state = UpdateStateSnapshot(
          phase: UpdateCheckPhase.idle,
          currentVersion: currentVersionOverride ?? '0.1.0',
          currentBuildNumber: currentBuildNumberOverride ?? 1,
          channel: (channel ?? kCompileTimeUpdateChannel).trim().isEmpty
              ? 'stable'
              : (channel ?? kCompileTimeUpdateChannel).trim(),
        );

  /// RFC 8410 Ed25519 SubjectPublicKeyInfo (SPKI) 12 字节 ASN.1 固定头部。
  static const List<int> _ed25519SpkiHeader = <int>[
    0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00,
  ];
  static final RegExp _safeFilenameRegex = RegExp(r'^[A-Za-z0-9._-]+$');

  final PlatformBridge _bridge;
  final bool Function() _isInActiveCall;
  final http.Client _http;
  final bool _ownsHttpClient;
  final String _publicKeyBase64;
  final Duration _timeout;

  UpdateStateSnapshot _state;
  bool _disposed = false;
  bool _versionLoaded = false;

  UpdateStateSnapshot get state => _state;
  bool get hasConfiguredPublicKey => _publicKeyBase64.isNotEmpty;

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
      final bytes = await file.readAsBytes();
      final actualSha = computeSha256Hex(bytes);
      final normalizedExpectedSha = expectedSha256Hex.trim().toLowerCase();
      if (normalizedExpectedSha.length != 64 || actualSha != normalizedExpectedSha) {
        await _safeDeleteFile(file);
        return (ok: false, error: '安装包 SHA-256 校验不匹配，已自动删除并中止安装');
      }

      final sigOk = await verifyEd25519Bytes(
        data: bytes,
        signatureBase64: expectedSignatureBase64,
        publicKeyBase64: publicKeyBase64,
      );
      if (!sigOk) {
        await _safeDeleteFile(file);
        return (ok: false, error: '安装包 Ed25519 签名验证失败，已自动删除并中止安装');
      }
      return (ok: true, error: null);
    } catch (e) {
      await _safeDeleteFile(file);
      return (ok: false, error: '校验安装包异常：$e');
    }
  }

  static Future<void> _safeDeleteFile(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// 从运行包元数据加载当前版本号与构建号。
  Future<void> ensurePackageInfoLoaded() async {
    if (_versionLoaded) {
      return;
    }
    _versionLoaded = true;
    try {
      final info = await PackageInfo.fromPlatform();
      final parsedBuild = int.tryParse(info.buildNumber) ?? _state.currentBuildNumber;
      _state = _state.copyWith(
        currentVersion: info.version.isNotEmpty ? info.version : _state.currentVersion,
        currentBuildNumber: parsedBuild,
      );
      _safeNotify();
    } catch (_) {
      // 测试环境无原生 PackageInfo 插件时沿用初始值。
    }
  }

  /// 检查服务端是否有新版本（任何异常均静默安全降级，绝不抛错阻塞启动或进房）。
  Future<UpdateStateSnapshot> checkForUpdates({
    required String serverUrl,
    bool autoInstallIfIdle = false,
  }) async {
    await ensurePackageInfoLoaded();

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
        message: checkedServer.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final normalizedServer = checkedServer.url!;

    if (!hasConfiguredPublicKey) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '当前客户端未注入更新验签公钥（TUOMENG_UPDATE_PUBKEY），已安全跳过自动更新',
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
      final uri = Uri.parse('$normalizedServer/api/v1/updates/manifest').replace(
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
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          message: '更新服务暂不可用（HTTP ${response.statusCode}），不影响正常通话',
        );
        _safeNotify();
        return _state;
      }

      // 关键安全校验：对原始 HTTP 响应体字节执行 Ed25519 验签！
      final manifestSig = response.headers['x-tuomeng-manifest-signature'] ?? '';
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

      _state = _state.copyWith(
        phase: UpdateCheckPhase.available,
        availableRelease: target,
        message: '发现新版本 v${target.version}+${target.buildNumber}',
      );
      _safeNotify();

      if (autoInstallIfIdle && !_isInActiveCall()) {
        return await downloadAndInstallUpdate(
          serverUrl: normalizedServer,
          silent: true,
        );
      }
      return _state;
    } catch (_) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '检查更新失败（网络不可达或响应异常），不影响启动与进房',
      );
      _safeNotify();
      return _state;
    }
  }

  /// 下载、双重验签并触发平台安装器。
  ///
  /// 铁律：通话中（`_isInActiveCall() == true`）绝对禁止启动安装打断语音！
  Future<UpdateStateSnapshot> downloadAndInstallUpdate({
    required String serverUrl,
    bool silent = false,
  }) async {
    final target = _state.availableRelease;
    if (target == null) {
      return _state;
    }

    if (_isInActiveCall()) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.blockedInCall,
        message: '正在语音通话中，为避免打断通话已暂停安装；请离开房间后再更新',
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
        phase: UpdateCheckPhase.readyToInstall,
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
        message: checkedServer.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final normalizedServer = checkedServer.url!;
    if (rawUrl.isEmpty ||
        expectedSha.isEmpty ||
        expectedFileSig.isEmpty) {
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
    final checkedDownload =
        TransportSecurityPolicy.validateHttpUri(resolvedDownloadUrl);
    if (checkedDownload.uri == null) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: checkedDownload.error ??
            TransportSecurityPolicy.publicHttpRejectedMessage,
      );
      _safeNotify();
      return _state;
    }
    final downloadUri = checkedDownload.uri!;

    final filename = downloadUri.pathSegments.isNotEmpty
        ? downloadUri.pathSegments.last
        : 'tuomeng-update.bin';
    if (!_safeFilenameRegex.hasMatch(filename)) {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        message: '更新包文件名不合法，已安全拒绝下载',
      );
      _safeNotify();
      return _state;
    }

    File? downloadedFile;
    try {
      _state = _state.copyWith(
        phase: UpdateCheckPhase.downloading,
        downloadProgress: 0.0,
        message: '正在下载新版本安装包 $filename...',
      );
      _safeNotify();

      final profileDir = await _bridge.getProfileStorageDirectory();
      final updatesDir = Directory(p.join(profileDir, 'updates'));
      if (!await updatesDir.exists()) {
        await updatesDir.create(recursive: true);
      }
      downloadedFile = File(p.join(updatesDir.path, filename));
      await _safeDeleteFile(downloadedFile);

      final request = http.Request('GET', downloadUri);
      final streamed = await _http.send(request).timeout(_timeout);
      if (streamed.statusCode != 200) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearProgress: true,
          message: '下载更新包失败（HTTP ${streamed.statusCode}），不影响正常使用',
        );
        _safeNotify();
        return _state;
      }

      final totalBytes = streamed.contentLength ?? target.sizeBytes ?? 0;
      var receivedBytes = 0;
      final sink = downloadedFile.openWrite();
      try {
        await for (final chunk in streamed.stream) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          if (totalBytes > 0) {
            _state = _state.copyWith(
              downloadProgress: (receivedBytes / totalBytes).clamp(0.0, 1.0),
            );
            _safeNotify();
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }

      if (_isInActiveCall()) {
        // 下载期间用户进房了 -> 不删已下载包或立即中止安装，绝不打断通话。
        _state = _state.copyWith(
          phase: UpdateCheckPhase.blockedInCall,
          clearProgress: true,
          message: '检测到你已进入语音通话，已暂停安装，离房后可继续',
        );
        _safeNotify();
        return _state;
      }

      _state = _state.copyWith(
        phase: UpdateCheckPhase.verifying,
        downloadProgress: 1.0,
        message: '正在执行 SHA-256 与 Ed25519 双重验签...',
      );
      _safeNotify();

      final verifyResult = await verifyInstallerFileOrDelete(
        file: downloadedFile,
        expectedSha256Hex: expectedSha,
        expectedSignatureBase64: expectedFileSig,
        publicKeyBase64: _publicKeyBase64,
      );
      if (!verifyResult.ok) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.error,
          clearProgress: true,
          message: verifyResult.error ?? '更新包安全校验失败，已删除文件',
        );
        _safeNotify();
        return _state;
      }

      // 再次检查通话状态，确保真正启动安装器前一刻绝对没有在通话。
      if (_isInActiveCall()) {
        _state = _state.copyWith(
          phase: UpdateCheckPhase.blockedInCall,
          clearProgress: true,
          verifiedInstallerPath: downloadedFile.path,
          message: '更新包校验通过，但你正在通话中；请离开房间后点击“立即更新”',
        );
        _safeNotify();
        return _state;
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

      _state = _state.copyWith(
        phase: triggerResult.launched
            ? UpdateCheckPhase.readyToInstall
            : UpdateCheckPhase.error,
        clearProgress: true,
        verifiedInstallerPath: downloadedFile.path,
        requiresAppExit: triggerResult.requiresAppExit,
        message: triggerResult.message,
      );
      _safeNotify();
      return _state;
    } catch (_) {
      if (downloadedFile != null) {
        await _safeDeleteFile(downloadedFile);
      }
      _state = _state.copyWith(
        phase: UpdateCheckPhase.error,
        clearProgress: true,
        message: '下载或校验更新失败，已清理临时文件（不影响正常使用）',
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
