part of 'share_controls.dart';

class _Viewer extends StatefulWidget {
  const _Viewer({required super.key, required this.room, required this.share});
  final VoiceRoomController room;
  final ScreenShareController share;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  bool _floating = false, _full = false, _visible = true;
  Offset? _position;
  Timer? _hide;
  LocalHistoryEntry? _back;
  bool get _desktop => Platform.isWindows;

  @override
  void initState() {
    super.initState();
    _registerBack();
  }

  // Android's back gesture minimizes the picture before leaving the channel.
  void _registerBack() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _floating || _back != null) return;
      final route = ModalRoute.of(context);
      if (route == null) return;
      final entry = LocalHistoryEntry(
        onRemove: () {
          if (_back == null) return;
          _back = null;
          if (mounted) _minimize(true);
        },
      );
      _back = entry;
      route.addLocalHistoryEntry(entry);
    });
  }

  void _forgetBack() {
    final entry = _back;
    _back = null;
    entry?.remove();
  }

  @override
  void dispose() {
    _hide?.cancel();
    _forgetBack();
    if (_desktop && _full) unawaited(windowManager.setFullScreen(false));
    super.dispose();
  }

  void _minimize(bool value) {
    if (value) {
      _forgetBack();
      if (_full) _fullscreen(false);
    } else {
      _registerBack();
    }
    setState(() {
      _visible = true;
      _floating = value;
    });
  }

  void _fullscreen(bool enabled) {
    if (_desktop) unawaited(windowManager.setFullScreen(enabled));
    setState(() {
      _full = enabled;
      _visible = true;
    });
    _wake();
  }

  void _wake() {
    if (!_visible) setState(() => _visible = true);
    _hide?.cancel();
    if (!_full || _floating) return;
    _hide = Timer(const Duration(seconds: 3), () {
      if (mounted && _full && !_floating) setState(() => _visible = false);
    });
  }

  Future<void> _audio() async {
    final c = widget.share;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: c,
          builder: (_, child) {
            final volume = c.shareVolume;
            if (!c.watching || !c.hasRemoteAudio) {
              return const ListTile(title: Text('这路共享声音已结束'));
            }
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '共享声音',
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                        ),
                      ),
                      Text(
                        '${(volume * 100).round()}%',
                        style: const TextStyle(fontSize: 18, color: dreamMint),
                      ),
                      IconButton(
                        tooltip: '恢复 100%',
                        onPressed: () => c.setShareVolume(1),
                        icon: const Icon(Icons.restart_alt_rounded),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      IconButton(
                        tooltip: '静音',
                        icon: const Icon(Icons.volume_off_rounded),
                        onPressed: () => c.setShareVolume(0),
                      ),
                      Expanded(
                        child: Slider(
                          key: const Key('share_volume'),
                          max: 2,
                          divisions: 40,
                          allowedInteraction: SliderInteraction.slideThumb,
                          value: volume.clamp(0, 2).toDouble(),
                          onChanged: c.setShareVolume,
                        ),
                      ),
                      const Text('200%'),
                    ],
                  ),
                  Text(
                    widget.room.isDeafened ? '你已闭耳，恢复收听后生效。' : '只调整共享声音，队友的说话音量不受影响。',
                    style: const TextStyle(color: workspaceSubtle, fontSize: 13),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _video(BuildContext context) {
    final c = widget.share;
    final track = c.video;
    Widget wait(BuildContext _) => Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
          if (!_floating) ...[
            const SizedBox(height: 14),
            Text(
              c.watchStatus ?? '正在加载共享画面…',
              textAlign: TextAlign.center,
              style: const TextStyle(color: workspaceSubtle, fontSize: 14),
            ),
          ],
        ],
      ),
    );
    return ColoredBox(
      color: const Color(0xff0b0c10),
      child: track == null
          ? wait(context)
          : lk.VideoTrackRenderer(
              track,
              key: ObjectKey(track),
              fit: lk.VideoViewFit.contain,
              mirrorMode: lk.VideoViewMirrorMode.off,
              placeholderBuilder: wait,
            ),
    );
  }

  Widget _icon(IconData icon, String title, VoidCallback onTap, {Color tint = moonlight}) {
    return IconButton(
      tooltip: title,
      icon: Icon(icon, color: tint, size: _floating ? 20 : 23),
      onPressed: onTap,
    );
  }

  Widget _header(String name, double width) {
    final c = widget.share;
    final notice = !_floating && width < 470 && c.video != null ? c.watchStatus : null;
    return Container(
      color: const Color(0xde171820),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: Row(
        children: [
          if (!_floating) ...[
            _icon(Icons.picture_in_picture_alt_rounded, '悬浮小窗', () => _minimize(true)),
            if (width >= 400) const SizedBox(width: 6),
          ] else
            _icon(Icons.open_in_full_rounded, '展开观看', () => _minimize(false)),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: moonlight,
                      fontWeight: FontWeight.w600,
                      fontSize: _floating ? 12 : 15,
                    ),
                  ),
                ),
                if (notice != null)
                  Flexible(
                    child: Text(
                      notice,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: dreamLilac, fontSize: 12),
                    ),
                  ),
              ],
            ),
          ),
          if (!_floating && c.streams.length > 1)
            _icon(
              Icons.switch_video_rounded,
              '切换共享画面',
              () => _choose(context, widget.room, listOnly: true),
              tint: dreamLilac,
            ),
          _icon(Icons.close_rounded, '停止观看', c.stopWatching),
        ],
      ),
    );
  }

  Widget _controls(double width) {
    final c = widget.share;
    final room = widget.room;
    final details = c.watchStatus ?? _pictureReading(c, sending: false);
    final quality = c.hasWatchLayers ? _qualityLabel(c.watchQuality) : '单档';
    final muted = room.isManualMuted || room.isHostMuted || room.isDeafened;
    return ColoredBox(
      color: const Color(0xde171820),
      child: Row(
        children: [
          if (c.sharing)
            _icon(Icons.stop_screen_share_rounded, '停止我的共享', c.stop, tint: dreamCoral)
          else if (c.canShare && !c.busy && width >= 304)
            _icon(
              Icons.screen_share_rounded,
              '共享我的屏幕',
              () => openShareSetup(context, room),
              tint: dreamMint,
            ),
          if (!room.isHostMuted && !room.isDeafened)
            _icon(
              muted ? Icons.mic_off_rounded : Icons.mic_rounded,
              muted ? '取消静音' : '静音',
              room.toggleMute,
              tint: muted ? dreamCoral : dreamMint,
            ),
          Expanded(
            child: Tooltip(
              message: '观看画质与实时数据',
              child: InkWell(
                key: const Key('watch_stats'),
                onTap: () => _showShareDetails(context, room, c, viewing: true),
                borderRadius: BorderRadius.circular(10),
                child: SizedBox.expand(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (width >= 470) ...[
                        Flexible(
                          child: Text(
                            details,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: workspaceSubtle, fontSize: 13),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Flexible(
                        flex: width >= 470 ? 0 : 1,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '画质 · $quality',
                            style: const TextStyle(
                              color: dreamMint,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                      const Icon(Icons.expand_more_rounded, color: dreamMint, size: 19),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (c.hasRemoteAudio)
            _icon(
              room.isDeafened || c.shareVolume == 0
                  ? Icons.volume_off_outlined
                  : Icons.volume_up_rounded,
              '共享声音',
              _audio,
            ),
          _icon(
            _full ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
            _full ? '退出全屏' : '全屏观看',
            () => _fullscreen(!_full),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.share;
    final desktop = c.streams.where((s) => s.id == c.watchingId).firstOrNull;
    final name = desktop == null ? '共享屏幕' : _name(desktop);
    return LayoutBuilder(
      builder: (context, box) {
        final size = box.biggest;
        final floatWidth = math.min(
          size.width,
          math.min(size.width * .55, size.height * 1.22).clamp(198.0, 370.0),
        );
        final width = _floating ? floatWidth : size.width;
        final height = _floating ? math.min(size.height, width * 9 / 16 + 37) : size.height;
        final maxX = math.max(0.0, size.width - width);
        final maxY = math.max(0.0, size.height - height);
        final current = _position ?? Offset(maxX - 12, c.sharing ? 63 : 14);
        final left = current.dx.clamp(0.0, maxX);
        final top = current.dy.clamp(0.0, maxY);
        final fullBar = !_floating && _visible && height >= 108;
        final fill = _floating || !_full;
        final small = _floating && height >= 64;
        return Stack(
          children: [
            Positioned(
              top: top,
              left: left,
              width: width,
              height: height,
              child: Material(
                key: const Key('share_viewer'),
                color: railBase,
                elevation: _floating ? 12 : 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(_floating ? 13 : 0),
                  side: _floating ? const BorderSide(color: workspaceLine) : BorderSide.none,
                ),
                clipBehavior: Clip.antiAlias,
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape): () {
                      if (_full) {
                        _fullscreen(false);
                      } else {
                        _minimize(true);
                      }
                    },
                  },
                  child: Focus(
                    autofocus: !_floating,
                    child: MouseRegion(
                      onHover: (_) => _wake(),
                      cursor: _floating ? SystemMouseCursors.move : MouseCursor.defer,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanUpdate: _floating
                            ? (event) => setState(() {
                                final next = (_position ?? Offset(left, top)) + event.delta;
                                _position = Offset(next.dx.clamp(0, maxX), next.dy.clamp(0, maxY));
                              })
                            : null,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Padding(
                              padding: EdgeInsets.only(
                                top: small
                                    ? 37
                                    : fill && fullBar
                                    ? 48
                                    : 0,
                                bottom: fill && fullBar ? 48 : 0,
                              ),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  if (_floating) {
                                    _minimize(false);
                                  } else if (_full && _visible) {
                                    setState(() => _visible = false);
                                  } else {
                                    _wake();
                                  }
                                },
                                onDoubleTap: !_floating ? () => _fullscreen(!_full) : null,
                                child: _video(context),
                              ),
                            ),
                            if (small || fullBar)
                              Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                height: small ? 37 : 48,
                                child: _header(name, width),
                              ),
                            if (fullBar)
                              Positioned(
                                bottom: 0,
                                left: 0,
                                right: 0,
                                height: 48,
                                child: _controls(width),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
