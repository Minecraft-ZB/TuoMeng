import 'dart:async';

import 'package:flutter/material.dart';

import 'core/room_controller.dart';
import 'core/lobby_controller.dart';
import 'core/update_service.dart';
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

  @override
  void initState() {
    super.initState();
    lobby = LobbyController(widget.roomController, vault: widget.vault);
    unawaited(_boot());
  }

  @override
  void dispose() {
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

    // 非阻塞启动更新检查：任何失败或断网都不影响启动、进房和通话。
    final settings = widget.roomController.settings;
    if (settings.autoCheckUpdates && lobby.ready) {
      unawaited(
        widget.updateService.checkForUpdates(
          serverUrl: lobby.endpoint,
          autoInstallIfIdle: settings.autoUpdateWhenIdle,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final baseScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF10B981),
      brightness: Brightness.dark,
      surface: const Color(0xFF0F172A),
    );

    return MaterialApp(
      title: '托梦',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: baseScheme,
        scaffoldBackgroundColor: const Color(0xFF0B1120),
        cardTheme: CardThemeData(
          color: const Color(0xFF151F32),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF0F172A),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
          ),
        ),
      ),
      home: AnimatedBuilder(
        animation: widget.roomController,
        builder: (context, _) {
          if (widget.roomController.isInRoom) {
            return RoomPage(
              controller: widget.roomController,
              updateService: widget.updateService,
            );
          }
          return HomePage(
            controller: widget.roomController,
            lobby: lobby,
            updateService: widget.updateService,
          );
        },
      ),
    );
  }
}
