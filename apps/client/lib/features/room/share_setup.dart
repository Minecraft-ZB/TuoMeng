import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import '../../core/room_controller.dart';
import '../../core/screen_share.dart';
import '../dream_ui.dart';

typedef ShareChoice = ({ShareSettings quality, String? sourceId, bool window});

Future<void> openShareSetup(BuildContext context, VoiceRoomController room) async {
  final share = room.screenShare;
  if (share == null || !share.canShare || share.busy || share.sharing) return;
  final session = room.callGeneration;
  final profile = room.settings;
  final choice = await showDialog<ShareChoice>(
    context: context,
    builder: (_) => ShareSetup(
      desktop: room.bridge.platformName == 'windows',
      supportsSound: share.hasAudioSupport,
      initial: ShareSettings(
        width: profile.shareWidth,
        height: profile.shareHeight,
        fps: profile.shareFps,
        bitrateKbps: profile.shareKbps,
      ),
    ),
  );
  // Only a positive click in this call authorizes capture.
  if (choice == null || !context.mounted) return;
  if (room.callGeneration != session ||
      !room.isInRoom ||
      room.screenShare != share ||
      !share.canShare ||
      share.busy ||
      share.sharing) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('通话状态已改变，请重新选择要共享的画面。')));
    return;
  }
  await share.start(choice.quality, sourceId: choice.sourceId, window: choice.window);
  if (share.sharing && room.callGeneration == session) {
    await room.setShareQuality(choice.quality);
  }
}

/// Only the local picker holds source names, IDs and thumbnails.
class ShareSetup extends StatefulWidget {
  const ShareSetup({
    super.key,
    required this.desktop,
    required this.supportsSound,
    required this.initial,
  });
  final bool desktop, supportsSound;
  final ShareSettings initial;
  @override
  State<ShareSetup> createState() => _ShareSetupState();
}

const _profiles = [
  ('省流', 854, 480, 24, 1000),
  ('均衡', 1280, 720, 30, 2500),
  ('流畅', 1280, 720, 60, 4000),
  ('高清', 1920, 1080, 30, 5000),
  ('高帧', 1920, 1080, 60, 8000),
];

const _fields = [('宽度', 320, 1920), ('高度', 180, 1080), ('帧率', 5, 60), ('码率', 150, 16000)];

class _ShareSetupState extends State<ShareSetup> {
  late final List<TextEditingController> _fieldsText;
  late bool _picking;
  rtc.DesktopCapturerSource? _selected;
  bool _audio = false;
  bool _manual = false;

  @override
  void initState() {
    super.initState();
    _picking = widget.desktop;
    final q = widget.initial;
    _fieldsText = [
      for (final v in [q.width, q.height, q.fps, q.bitrateKbps])
        TextEditingController(text: v.toString()),
    ];
    _manual = _selectedProfile == null;
  }

  @override
  void dispose() {
    for (final f in _fieldsText) {
      f.dispose();
    }
    super.dispose();
  }

  int _read(int i) => int.tryParse(_fieldsText[i].text) ?? 0;
  String? get _problem {
    for (final (i, field) in _fields.indexed) {
      final v = _read(i);
      if (v < field.$2 || v > field.$3) return '${field.$1}请填 ${field.$2}–${field.$3}';
      if (i < 2 && v.isOdd) return '宽度和高度请填偶数';
    }
    return null;
  }

  String? get _selectedProfile => _profiles
      .where((p) => p.$2 == _read(0) && p.$3 == _read(1) && p.$4 == _read(2) && p.$5 == _read(3))
      .firstOrNull
      ?.$1;

  bool get _window => _selected?.type == rtc.SourceType.Window;
  bool get _soundAvailable {
    if (!widget.supportsSound) return false;
    if (!widget.desktop) return true;
    return _selected != null &&
        (!_window ||
            !RegExp(
              r'^(托梦(?:\s+(?:·\s+)?DreamLink)?|TuoMeng|DreamLink)$',
              caseSensitive: false,
            ).hasMatch(_selected!.name.trim()));
  }

  void _confirm() {
    if (_picking || _problem != null || (widget.desktop && _selected == null)) return;
    Navigator.pop<ShareChoice>(context, (
      quality: ShareSettings(
        width: _read(0),
        height: _read(1),
        fps: _read(2),
        bitrateKbps: _read(3),
        audio: _soundAvailable && _audio,
      ),
      sourceId: _selected?.id,
      window: _window,
    ));
  }

  Widget _input(int i) {
    final field = _fields[i];
    return TextField(
      key: ValueKey('share_setting_$i'),
      controller: _fieldsText[i],
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      textInputAction: i == 3 ? TextInputAction.done : TextInputAction.next,
      onChanged: (_) => setState(() {}),
      onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      decoration: InputDecoration(
        labelText: field.$1,
        suffixText: i == 2
            ? 'fps'
            : i == 3
            ? 'kbps'
            : 'px',
        floatingLabelBehavior: FloatingLabelBehavior.always,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      ),
    );
  }

  Widget _settings() {
    final selected = _selectedProfile;
    final problem = _problem;
    final audio = _soundAvailable;
    return SingleChildScrollView(
      key: const Key('share_quality'),
      primary: false,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.desktop)
            Material(
              color: channelBase,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const Key('share_reselect'),
                onTap: () => setState(() {
                  _audio = false;
                  _selected = null;
                  _picking = true;
                }),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    children: [
                      SizedBox(width: 72, height: 45, child: _SourceThumbnail(_selected!)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _sourceLabel(_selected!),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Text('更换', style: TextStyle(color: dreamMint)),
                      const Icon(Icons.chevron_right_rounded, size: 18, color: dreamMint),
                    ],
                  ),
                ),
              ),
            ),
          const SizedBox(height: 12),
          Row(
            children: [
              const Expanded(
                child: Text('画质', style: TextStyle(fontWeight: FontWeight.w600)),
              ),
              const Icon(Icons.memory_rounded, size: 16, color: workspaceSubtle),
              const SizedBox(width: 5),
              const Text('本机 CPU 优先', style: TextStyle(color: workspaceSubtle, fontSize: 13)),
            ],
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, bounds) {
              final columns = bounds.maxWidth >= 410 ? 3 : 2;
              final width = (bounds.maxWidth - 8 * (columns - 1)) / columns;
              Widget option(String title, String description, bool active, VoidCallback choose) =>
                  SizedBox(
                    width: width,
                    child: Material(
                      color: active ? const Color(0xff203d3b) : raisedSurface,
                      shape: RoundedRectangleBorder(
                        side: BorderSide(color: active ? dreamMint : workspaceLine),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Semantics(
                        selected: active,
                        button: true,
                        child: InkWell(
                          key: ValueKey('share_preset_$title'),
                          onTap: choose,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        title,
                                        style: TextStyle(
                                          color: active ? dreamMint : moonlight,
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    if (active)
                                      const Icon(
                                        Icons.check_circle_rounded,
                                        color: dreamMint,
                                        size: 16,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    description,
                                    style: TextStyle(
                                      color: active ? dreamMint : workspaceSubtle,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final p in _profiles)
                    option(p.$1, '${p.$3}p · ${p.$4} 帧', !_manual && selected == p.$1, () {
                      FocusManager.instance.primaryFocus?.unfocus();
                      setState(() {
                        final values = [p.$2, p.$3, p.$4, p.$5];
                        for (final (i, v) in values.indexed) {
                          _fieldsText[i].text = v.toString();
                        }
                        _manual = false;
                      });
                    }),
                  option('自定义', '分辨率 / 码率', _manual, () => setState(() => _manual = true)),
                ],
              );
            },
          ),
          if (_manual) ...[
            const SizedBox(height: 18),
            for (final i in [0, 2])
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Row(
                  children: [
                    Expanded(child: _input(i)),
                    const SizedBox(width: 10),
                    Expanded(child: _input(i + 1)),
                  ],
                ),
              ),
          ],
          Padding(
            padding: EdgeInsets.only(top: _manual ? 0 : 12),
            child: Text(
              problem ??
                  '${_read(0)} × ${_read(1)}   ·   ${_read(2)} 帧/秒   ·   上限 ${_read(3)} kbps',
              style: TextStyle(color: problem != null ? dreamCoral : dreamMint, fontSize: 13),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            _manual
                ? '宽高用偶数，最高 1920 × 1080。帧率 5–60，码率 150–16000 kbps。'
                : '网络拥挤时优先保语音。高分辨率和高帧率会增加本机负载。',
            style: const TextStyle(color: workspaceSubtle, fontSize: 13, height: 1.45),
          ),
          if (audio)
            SwitchListTile.adaptive(
              key: const Key('share_sound'),
              contentPadding: EdgeInsets.zero,
              value: _audio,
              onChanged: (v) => setState(() => _audio = v),
              title: Text(
                !widget.desktop
                    ? '共享设备声音'
                    : _window
                    ? '共享此应用的声音'
                    : '共享电脑声音',
              ),
              subtitle: Text(
                !widget.desktop
                    ? '即使只选一个应用，也会共享整台设备上允许录制的媒体和游戏声。不含托梦语音和麦克风。'
                    : _window
                    ? '包括同一进程的其他窗口。'
                    : '包括其他应用和通知音，排除托梦本身。',
                style: const TextStyle(fontSize: 13, color: workspaceSubtle),
              ),
            ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 2),
                child: Icon(Icons.shield_outlined, color: dreamLilac, size: 17),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  widget.desktop
                      ? (_window ? '频道成员可点开观看这个窗口。' : '频道成员可看到整块屏幕，包括弹出的通知。')
                      : '下一步会向系统申请录屏权限。请留意屏幕上的通知。',
                  style: const TextStyle(fontSize: 13, color: dreamLilac, height: 1.45),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
    backgroundColor: conversationBase,
    clipBehavior: Clip.antiAlias,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: _picking ? 730 : 514, maxHeight: _picking ? 580 : 666),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final short = bounds.maxHeight < 240;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!short)
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 6, 5, 5),
                  child: Row(
                    children: [
                      Icon(
                        _picking ? Icons.desktop_windows_outlined : Icons.screen_share_outlined,
                        color: dreamMint,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _picking ? '选择共享画面' : '共享屏幕',
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
              if (!short) const Divider(height: 1, color: workspaceLine),
              if (_picking)
                Expanded(
                  child: _DesktopPicker(
                    onPick: (source) => setState(() {
                      _selected = source;
                      _picking = false;
                    }),
                  ),
                )
              else ...[
                Flexible(child: _settings()),
                if (bounds.maxHeight >= 110)
                  Container(
                    decoration: const BoxDecoration(
                      color: channelBase,
                      border: Border(top: BorderSide(color: workspaceLine)),
                    ),
                    padding: const EdgeInsets.fromLTRB(12, 9, 14, 9),
                    child: Row(
                      children: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton.icon(
                            key: const Key('share_start'),
                            onPressed: _problem == null ? _confirm : null,
                            icon: const Icon(Icons.screen_share_outlined, size: 19),
                            label: const FittedBox(fit: BoxFit.scaleDown, child: Text('开始共享')),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    ),
  );
}

String _sourceLabel(rtc.DesktopCapturerSource source) => source.name.trim().isNotEmpty
    ? source.name.trim()
    : source.type == rtc.SourceType.Screen
    ? '显示器'
    : '未命名窗口';

class _DesktopPicker extends StatefulWidget {
  const _DesktopPicker({required this.onPick});
  final ValueChanged<rtc.DesktopCapturerSource> onPick;

  @override
  State<_DesktopPicker> createState() => _DesktopPickerState();
}

class _DesktopPickerState extends State<_DesktopPicker> {
  List<rtc.DesktopCapturerSource> _sources = const [];
  int _revision = 0;
  bool _screen = false, _loading = true;
  String? _failure;
  final _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final sources = await rtc.desktopCapturer.getSources(
        types: [rtc.SourceType.Window, rtc.SourceType.Screen],
        thumbnailSize: rtc.ThumbnailSize(304, 171),
      );
      if (!mounted) return;
      setState(() {
        _revision++;
        _sources = sources;
        if (_revision == 1 && !sources.any((s) => s.type == rtc.SourceType.Window)) _screen = true;
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _failure = '暂时读不到窗口列表，请刷新重试。';
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final filter = _search.text.trim().toLowerCase();
    final shown = _sources
        .where(
          (s) =>
              (s.type == rtc.SourceType.Screen) == _screen &&
              (_screen || filter.isEmpty || _sourceLabel(s).toLowerCase().contains(filter)),
        )
        .toList();
    Widget tab(bool screen, String title) => TextButton(
      key: ValueKey('share_tab_$screen'),
      style: TextButton.styleFrom(
        backgroundColor: _screen == screen ? dreamMint.withValues(alpha: .12) : null,
        foregroundColor: _screen == screen ? dreamMint : workspaceSubtle,
      ),
      onPressed: () => setState(() => _screen = screen),
      child: Text(title),
    );
    return LayoutBuilder(
      builder: (_, box) {
        final wide = box.maxWidth > 530;
        Widget search() => TextField(
          key: const Key('share_search'),
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: '搜索窗口',
            isDense: true,
            prefixIcon: const Icon(Icons.search_rounded, size: 20),
            suffixIcon: filter.isEmpty
                ? null
                : IconButton(
                    tooltip: '清空搜索',
                    onPressed: () => setState(_search.clear),
                    icon: const Icon(Icons.close_rounded, size: 17),
                  ),
          ),
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
          child: Column(
            children: [
              Row(
                children: [
                  tab(false, '窗口'),
                  const SizedBox(width: 4),
                  tab(true, '整块屏幕'),
                  const SizedBox(width: 12),
                  Expanded(child: (!_screen && wide) ? search() : const SizedBox.shrink()),
                  IconButton(
                    tooltip: '刷新画面列表',
                    onPressed: _loading ? null : _refresh,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ],
              ),
              if (!_screen && !wide && box.maxHeight > 200) search(),
              if (box.maxHeight > 94) const SizedBox(height: 10),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _failure != null || shown.isEmpty
                    ? Center(
                        child: Text(
                          _failure ?? (filter.isNotEmpty && !_screen ? '没有匹配的窗口' : '没有可用画面，请刷新重试。'),
                          style: const TextStyle(color: workspaceSubtle),
                        ),
                      )
                    : GridView.builder(
                        key: ValueKey((_screen, _revision, filter)),
                        primary: false,
                        itemCount: shown.length,
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: box.maxWidth >= 620
                              ? 3
                              : box.maxWidth >= 346
                              ? 2
                              : 1,
                          mainAxisSpacing: 12,
                          crossAxisSpacing: 12,
                          mainAxisExtent: box.maxWidth >= 430 ? 154 : 126,
                        ),
                        itemBuilder: (_, i) {
                          final source = shown[i];
                          final name = _screen
                              ? '显示器 ${i + 1}  ·  ${_sourceLabel(source)}'
                              : _sourceLabel(source);
                          return Material(
                            color: raisedSurface,
                            borderRadius: BorderRadius.circular(11),
                            clipBehavior: Clip.antiAlias,
                            child: Tooltip(
                              message: name,
                              child: InkWell(
                                key: ValueKey('share_source_${source.id}'),
                                onTap: () => widget.onPick(source),
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Column(
                                    children: [
                                      Expanded(
                                        child: SizedBox.expand(child: _SourceThumbnail(source)),
                                      ),
                                      const SizedBox(height: 7),
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 3,
                                          left: 3,
                                          right: 3,
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              _screen
                                                  ? Icons.monitor_rounded
                                                  : Icons.web_asset_rounded,
                                              color: dreamMint,
                                              size: 17,
                                            ),
                                            const SizedBox(width: 7),
                                            Expanded(
                                              child: Text(
                                                name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(fontSize: 13),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (box.maxHeight > 200)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: Text(
                    '下一步可以调整画质，确认后才开始共享。',
                    style: TextStyle(fontSize: 13, color: workspaceSubtle),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _SourceThumbnail extends StatefulWidget {
  const _SourceThumbnail(this.source);
  final rtc.DesktopCapturerSource source;
  @override
  State<_SourceThumbnail> createState() => _SourceThumbnailState();
}

class _SourceThumbnailState extends State<_SourceThumbnail> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final source = widget.source;
    try {
      // flutter_webrtc on Windows lists names first. Fetch only visible
      // tiles, once each, instead of polling every window at video speed.
      final data =
          source.thumbnail ??
          await rtc.WebRTC.invokeMethod('getDesktopSourceThumbnail', <String, dynamic>{
            'sourceId': source.id,
            'thumbnailSize': {'width': 304, 'height': 171},
          });
      if (mounted && data is Uint8List && data.isNotEmpty) {
        setState(() => _bytes = data);
      }
    } catch (_) {
      // A protected or minimized application may have no preview.
    }
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = Icon(
      widget.source.type == rtc.SourceType.Window
          ? Icons.web_asset_rounded
          : Icons.desktop_windows_rounded,
      color: workspaceSubtle,
      size: 25,
    );
    return DecoratedBox(
      decoration: BoxDecoration(color: railBase, borderRadius: BorderRadius.circular(7)),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: _bytes == null
            ? Center(child: placeholder)
            : Image.memory(
                _bytes!,
                fit: BoxFit.contain,
                cacheWidth: 380,
                errorBuilder: (_, error, stackTrace) => Center(child: placeholder),
              ),
      ),
    );
  }
}
