import 'dart:io';

import 'package:flutter/foundation.dart';

import 'android_platform.dart';
import 'ios_platform.dart';
import 'platform_bridge.dart';
import 'windows_platform.dart';

/// 按当前运行平台实例化对应的 [PlatformBridge]。
PlatformBridge createPlatformBridge({String profileId = 'default'}) {
  final sanitized = sanitizeProfileId(profileId);
  if (kIsWeb) {
    return FallbackPlatformBridge(profileId: sanitized);
  }
  if (Platform.isWindows) {
    return WindowsPlatformBridge(profileId: sanitized);
  }
  if (Platform.isAndroid) {
    return AndroidPlatformBridge(profileId: sanitized);
  }
  if (Platform.isIOS) {
    return IosPlatformBridge(profileId: sanitized);
  }
  return FallbackPlatformBridge(profileId: sanitized);
}

/// 从命令行参数解析 `--profile=<name>` 或 `--profile <name>`。
String parseProfileArg(List<String> args) {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i].trim();
    if (arg.startsWith('--profile=')) {
      return sanitizeProfileId(arg.substring('--profile='.length));
    }
    if (arg == '--profile' && i + 1 < args.length) {
      return sanitizeProfileId(args[i + 1]);
    }
  }
  return 'default';
}
