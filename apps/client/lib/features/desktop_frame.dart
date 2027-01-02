import 'dart:async';

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../core/update_service.dart';
import 'dream_ui.dart';

/// Replaces only the native caption. The OS still owns resize borders and shadows.
class DesktopFrame extends StatefulWidget {
  const DesktopFrame({super.key, required this.child, required this.updates});
  final Widget child;
  final TuoMengUpdateService updates;

  @override
  State<DesktopFrame> createState() => _DesktopFrameState();
}

class _DesktopFrameState extends State<DesktopFrame> with WindowListener {
  bool _maximized = false;
  bool _fullScreen = false;
  bool _focused = true;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    unawaited(_syncMaximized());
  }

  Future<void> _syncMaximized() async {
    final maximized = await windowManager.isMaximized();
    if (mounted && maximized != _maximized) {
      setState(() => _maximized = maximized);
    }
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);
  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);
  @override
  void onWindowFocus() => setState(() => _focused = true);
  @override
  void onWindowBlur() => setState(() => _focused = false);
  @override
  void onWindowEnterFullScreen() => setState(() => _fullScreen = true);
  @override
  void onWindowLeaveFullScreen() => setState(() => _fullScreen = false);

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (!_fullScreen) Material(
          color: railBase,
          child: SizedBox(
            height: 32,
            child: Row(
              children: [
                Expanded(
                  child: DragToMoveArea(
                    child: SizedBox.expand(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 19),
                        child: Row(
                          children: [
                            SoundGlyph(
                              size: 19,
                              color: _focused ? dreamMint : starlight,
                            ),
                            const SizedBox(width: 10),
                            const Text(
                              '托梦',
                              style: TextStyle(
                                color: moonlight,
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                                letterSpacing: 2,
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Text(
                              'DreamLink',
                              style: TextStyle(
                                fontSize: 12,
                                letterSpacing: .5,
                                color: starlight,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const Spacer(),
                            ListenableBuilder(
                              listenable: widget.updates,
                              builder: (context, _) {
                                final state = widget.updates.state;
                                if (state.currentBuildNumber <= 0) {
                                  return const SizedBox.shrink();
                                }
                                return Text(
                                  'v${state.currentVersion}',
                                  style: const TextStyle(
                                    color: Color(0xff899ab5),
                                    fontSize: 11,
                                    letterSpacing: .5,
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                _caption('最小化', Icons.remove, windowManager.minimize),
                _caption(
                  _maximized ? '还原' : '最大化',
                  _maximized
                      ? Icons.filter_none_rounded
                      : Icons.crop_square_rounded,
                  () => _maximized
                      ? windowManager.unmaximize()
                      : windowManager.maximize(),
                ),
                _caption(
                  '关闭窗口',
                  Icons.close_rounded,
                  windowManager.close,
                  close: true,
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1, thickness: 1, color: workspaceLine),
        Expanded(child: widget.child),
      ],
    );
  }

  Widget _caption(
    String label,
    IconData icon,
    VoidCallback action, {
    bool close = false,
  }) => Semantics(
    label: label,
    tooltip: label,
    button: true,
    child: InkWell(
      onTap: action,
      hoverColor: close ? const Color(0xffc23b56) : raisedSurface,
      child: SizedBox(
        width: 48,
        height: 32,
        child: Icon(
          icon,
          color: _focused ? moonlight : starlight,
          size: close
              ? 19
              : icon == Icons.filter_none_rounded
              ? 14
              : 17,
        ),
      ),
    ),
  );
}
