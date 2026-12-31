import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'core/diagnostic_observer.dart';
import 'core/diagnostics.dart';
import 'core/room_controller.dart';
import 'core/lobby_controller.dart';
import 'core/update_service.dart';
import 'features/desktop_frame.dart';
import 'features/dream_ui.dart';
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

  @override
  void initState() {
    super.initState();
    lobby = LobbyController(widget.roomController, vault: widget.vault);
    if (Diagnostics.instance != null) {
      _diagnostics = DiagnosticObserver(widget.roomController, widget.updateService);
    }
    unawaited(_boot());
  }

  @override
  void dispose() {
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
    final scheme =
        ColorScheme.fromSeed(
          brightness: Brightness.dark,
          seedColor: dreamMint,
        ).copyWith(
          surface: nightPanel,
          primary: dreamMint,
          onPrimary: const Color(0xff0a2b2e),
          secondary: dreamLilac,
          onSurface: moonlight,
          onSurfaceVariant: starlight,
          surfaceContainer: const Color(0xff19253b),
          outlineVariant: nightLine,
          error: dreamCoral,
        );
    OutlineInputBorder outline(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(13),
          borderSide: BorderSide(color: color, width: width),
        );

    return MaterialApp(
      title: '托梦',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: scheme,
        fontFamilyFallback: const [
          'Microsoft YaHei UI',
          'PingFang SC',
          'Noto Sans CJK SC',
        ],
        appBarTheme: const AppBarTheme(
          backgroundColor: nightBase,
          scrolledUnderElevation: 0,
          centerTitle: false,
        ),
        dividerColor: nightLine,
        splashFactory: InkSparkle.splashFactory,
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(72, 44),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(13),
            ),
            textStyle: const TextStyle(
              fontFamilyFallback: [
                'Microsoft YaHei UI',
                'PingFang SC',
                'Noto Sans CJK SC',
              ],
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: nightPanel,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: const BorderSide(color: nightLine),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xff263854),
          contentTextStyle: const TextStyle(color: moonlight, fontSize: 14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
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
          contentPadding: const EdgeInsets.symmetric(
            vertical: 17,
            horizontal: 16,
          ),
          border: outline(nightLine),
          enabledBorder: outline(const Color(0xff32415c)),
          focusedBorder: outline(dreamMint, 1.5),
          errorBorder: outline(dreamCoral),
        ),
      ),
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
      ),
    );
  }
}
