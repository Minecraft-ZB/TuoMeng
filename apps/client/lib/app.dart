import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'core/diagnostic_observer.dart';
import 'core/diagnostics.dart';
import 'core/room_controller.dart';
import 'core/lobby_controller.dart';
import 'core/update_service.dart';
import 'platform/android_call_back.dart';
import 'features/desktop_frame.dart';
import 'features/dream_theme.dart';
import 'platform/windows_game_tools.dart';
import 'features/update/startup_update.dart';
import 'features/home/home_page.dart';
import 'features/room/room_page.dart';

/// 《托梦》三端共用根应用组件。
class TuoMengApp extends StatefulWidget {
  const TuoMengApp({
    super.key,
    required this.roomController,
    required this.updateService,
    this.autoInitialize = true,
    this.vault = const LoginVault(),
  });

  final VoiceRoomController roomController;
  final TuoMengUpdateService updateService;
  final bool autoInitialize;
  final LoginVault vault;

  @override
  State<TuoMengApp> createState() => _TuoMengAppState();
}

class _TuoMengAppState extends State<TuoMengApp> {
  late final LobbyController lobby;
  DiagnosticObserver? _diagnostics;
  WindowsGameTools? _gameTools;
  final _messenger=GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    lobby = LobbyController(widget.roomController, vault: widget.vault);
    if (Platform.isWindows) {
      _gameTools=WindowsGameTools(widget.roomController,onDucking:(){
        _messenger.currentState?.showSnackBar(const SnackBar(
          content:Text('Windows 可能会调低游戏和直播声音。若想保持原音量，请打开控制面板 → 声音 → 通信，选择“不执行任何操作”。'),
          duration:Duration(seconds:9),
          showCloseIcon:true,
        ));
      });
    }
    if (Diagnostics.instance != null) {
      _diagnostics = DiagnosticObserver(widget.roomController, widget.updateService);
    }
    unawaited(_boot());
  }

  @override
  void dispose() {
    _gameTools?.dispose();
    _diagnostics?.dispose();
    lobby.dispose();
    super.dispose();
  }

  Future<void> _boot() async {
    if (!widget.autoInitialize) return lobby.start();
    await widget.roomController.initialize();
    if (!mounted) return;
    await lobby.start();
    if (!mounted) return;
    await widget.updateService.ensurePackageInfoLoaded();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '托梦',
      scaffoldMessengerKey:_messenger,
      debugShowCheckedModeBanner: false,
      theme: dreamTheme(),
      builder: (context, child) => Platform.isWindows
          ? DesktopFrame(updates: widget.updateService, child: child!)
          : child!,
      home: StartupUpdateGate(
        roomController: widget.roomController,
        lobby: lobby,
        updateService: widget.updateService,
        enabled: widget.autoInitialize,
        child: AnimatedBuilder(
          animation: widget.roomController,
          builder: (context, _) {
            if (widget.roomController.isInRoom && !widget.roomController.isSpaceCall) {
              return AndroidCallBack(
                bridge: widget.roomController.bridge,
                active: true,
                child: RoomPage(
                  controller: widget.roomController,
                  updateService: widget.updateService,
                ),
              );
            }
            return HomePage(
              controller: widget.roomController,
              lobby: lobby,
              updateService: widget.updateService,
            );
          },
        ),
      ),
    );
  }
}
