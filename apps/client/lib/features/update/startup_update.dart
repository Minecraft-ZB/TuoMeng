import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/lobby_controller.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import 'update_dialog.dart';

/// 启动后和运行期间都检查更新。只有启动时的空闲登录页允许弹窗或自动安装。
class StartupUpdateGate extends StatefulWidget {
  const StartupUpdateGate({
    super.key,
    required this.roomController,
    required this.lobby,
    required this.updateService,
    required this.child,
    this.enabled = true,
  });

  final VoiceRoomController roomController;
  final LobbyController lobby;
  final TuoMengUpdateService updateService;
  final Widget child;
  final bool enabled;

  @override
  State<StartupUpdateGate> createState() => _StartupUpdateGateState();
}

class _StartupUpdateGateState extends State<StartupUpdateGate>
    with WidgetsBindingObserver {
  bool _checked = false;
  DateTime? _lastCheck;
  Timer? _poll;
  Timer? _prefetch;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.lobby.addListener(_onLobby);
    _onLobby();
  }

  @override
  void didUpdateWidget(StartupUpdateGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lobby != widget.lobby) {
      oldWidget.lobby.removeListener(_onLobby);
      widget.lobby.addListener(_onLobby);
    }
    _onLobby();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _prefetch?.cancel();
    widget.lobby.removeListener(_onLobby);
    super.dispose();
  }

  void _onLobby() {
    if (_checked ||
        !widget.enabled ||
        !widget.lobby.ready ||
        widget.lobby.busy) {
      return;
    }
    _checked = true;
    _poll = Timer.periodic(const Duration(minutes: 1), (_) => _tick());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_check(startup: true));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _checked) _tick();
  }

  bool _enabled(String endpoint) =>
      mounted &&
      widget.enabled &&
      widget.lobby.ready &&
      endpoint.isNotEmpty &&
      widget.lobby.endpoint == endpoint &&
      widget.roomController.settings.serverUrl == endpoint &&
      widget.roomController.settings.autoCheckUpdates;

  void _tick() {
    final endpoint = widget.lobby.endpoint;
    final service = widget.updateService;
    if (!_enabled(endpoint) || service.busy || service.state.requiresAppExit) {
      return;
    }
    final last = _lastCheck;
    if (last == null ||
        DateTime.now().difference(last) >= const Duration(minutes: 15)) {
      unawaited(_check(startup: false));
    } else if (service.state.phase == UpdateCheckPhase.available) {
      // Retry Wi-Fi on resume or within a minute of a route change.
      _cache(endpoint);
    }
  }

  void _cache(String endpoint) {
    if (!_enabled(endpoint) || widget.updateService.busy) return;
    unawaited(widget.updateService.prefetchUpdate(
      serverUrl: endpoint,
      canContinue: () => _enabled(endpoint),
    ));
  }

  bool _idleLogin(String endpoint) {
    if (!mounted ||
        !widget.enabled ||
        ModalRoute.isCurrentOf(context) != true) {
      return false;
    }
    final lobby = widget.lobby;
    final room = widget.roomController;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final focus = FocusManager.instance.primaryFocus?.context;
    return (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        focus?.findAncestorWidgetOfExactType<EditableText>() == null &&
        lobby.ready &&
        lobby.endpoint == endpoint &&
        !lobby.signedIn &&
        !lobby.busy &&
        !lobby.waiting &&
        !room.isBusy &&
        !room.isInRoom &&
        !room.isInActiveCall &&
        room.settings.autoCheckUpdates;
  }

  Future<void> _check({required bool startup}) async {
    final service = widget.updateService;
    final endpoint = widget.lobby.endpoint;
    final room = widget.roomController;
    if (!service.hasConfiguredPublicKey ||
        !_enabled(endpoint) ||
        service.busy ||
        widget.lobby.busy ||
        widget.lobby.waiting) {
      return;
    }
    _lastCheck = DateTime.now();
    final automatic = startup &&
        service.supportsAutoInstall && room.settings.autoUpdateWhenIdle;
    final result = await service.checkForUpdates(
      serverUrl: endpoint,
      autoInstallIfIdle: automatic,
      canAutoInstall: () =>
          _idleLogin(endpoint) && room.settings.autoUpdateWhenIdle &&
          service.state.shouldPrompt(room.settings.dismissedUpdateBuild),
    );
    if (!mounted || !_enabled(endpoint)) return;
    if (result.phase == UpdateCheckPhase.available &&
        service.supportsInCallDownload) {
      // Let startup finish first. A user who clicks sooner takes priority.
      _prefetch?.cancel();
      _prefetch = Timer(
        startup ? const Duration(seconds: 3) : Duration.zero,
        () => _cache(endpoint),
      );
    }
    if (!startup || !result.shouldPrompt(room.settings.dismissedUpdateBuild) ||
        result.phase != UpdateCheckPhase.available ||
        result.requiresUpdate ||
        automatic || !_idleLogin(endpoint)) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) =>
          UpdateDialog(roomController: room, updateService: service),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([widget.roomController, widget.updateService]),
    child: widget.child,
    builder: (context, child) {
      final state = widget.updateService.state;
      final room = widget.roomController;
      // A signed minimum version can gate new work. A failed download or
      // invalid signature must never interrupt an active call or lock login.
      final required = widget.enabled && state.requiresUpdate &&
          state.phase != UpdateCheckPhase.error && !room.isInRoom &&
          !room.isBusy && !room.isInActiveCall;
      return Stack(fit: StackFit.expand, children: [
        ExcludeFocus(excluding: required, child: IgnorePointer(ignoring: required, child: child)),
        if (required) ...[
          const ModalBarrier(dismissible: false, color: Colors.black54),
          UpdateDialog(roomController: room, updateService: widget.updateService),
        ],
      ]);
    },
  );
}
