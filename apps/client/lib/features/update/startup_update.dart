import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/lobby_controller.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import 'update_dialog.dart';

/// 放在首页路由内。只在本次启动的登录页检查，不在退出账号或离房时补弹。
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

class _StartupUpdateGateState extends State<StartupUpdateGate> {
  bool _checked = false;

  @override
  void initState() {
    super.initState();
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
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_check());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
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

  Future<void> _check() async {
    final service = widget.updateService;
    final endpoint = widget.lobby.endpoint;
    final room = widget.roomController;
    if (!service.hasConfiguredPublicKey ||
        endpoint.isEmpty ||
        !room.settings.autoCheckUpdates ||
        widget.lobby.signedIn ||
        widget.lobby.busy ||
        widget.lobby.waiting ||
        room.isBusy ||
        room.isInRoom) {
      return;
    }
    final automatic =
        service.supportsAutoInstall && room.settings.autoUpdateWhenIdle;
    final result = await service.checkForUpdates(
      serverUrl: endpoint,
      autoInstallIfIdle: automatic,
      canAutoInstall: () =>
          _idleLogin(endpoint) && room.settings.autoUpdateWhenIdle,
    );
    if (!mounted ||
        automatic ||
        result.phase != UpdateCheckPhase.available ||
        !_idleLogin(endpoint)) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) =>
          UpdateDialog(roomController: room, updateService: service),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
