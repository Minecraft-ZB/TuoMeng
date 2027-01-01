import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'core/api_client.dart';
import 'core/diagnostic_observer.dart';
import 'core/diagnostics.dart';
import 'core/direct_network.dart';
import 'core/livekit_adapter.dart';
import 'core/profile_store.dart';
import 'core/room_controller.dart';
import 'core/update_service.dart';
import 'platform/platform_bridge_factory.dart';
import 'platform/windows_platform.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // 支持 `--profile=<name>` 启动多份独立身份实例（如单机双开两客户端互听实测）。
  final profileId = parseProfileArg(args);
  Diagnostics.start(profileId);
  captureAppErrors();
  await directNetwork.install();
  final bridge = createPlatformBridge(profileId: profileId);
  if (bridge is WindowsPlatformBridge) {
    for (final argument in args) {
      bridge.shell.acceptLink(argument);
    }
  }
  final profileStore = FileBackedProfileStore(bridge: bridge);
  final apiClient = TuoMengApiClient();
  final liveKitAdapter = RealLiveKitAdapter();

  final roomController = VoiceRoomController(
    platformBridge: bridge,
    profileStore: profileStore,
    apiClient: apiClient,
    liveKitAdapter: liveKitAdapter,
  );
  final updateService = TuoMengUpdateService(
    bridge: bridge,
    isInActiveCall: () =>
        roomController.isBusy ||
        roomController.isInRoom ||
        roomController.isInActiveCall,
    onExitForUpdate: () => unawaited(bridge.finishTrayQuit()),
  );

  runApp(
    TuoMengApp(roomController: roomController, updateService: updateService),
  );
}
