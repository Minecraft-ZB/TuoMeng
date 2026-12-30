import 'package:flutter/material.dart';

import '../../core/lobby_controller.dart';
import '../../core/portraits.dart';
import '../dream_ui.dart';

/// A stable mark for a server even if two teams share the same name.
class ServerMark extends StatelessWidget {
  const ServerMark({
    super.key,
    required this.space,
    this.size = 43,
    this.active = false,
    this.photo,
  });
  final Space space;
  final Portrait? photo;
  final double size;
  final bool active;
  @override
  Widget build(BuildContext context) {
    const tones = [
      Color(0xff6459be),
      Color(0xff247e85),
      Color(0xff9b506f),
      Color(0xff5064a2),
      Color(0xff86554d),
      Color(0xff357461),
      Color(0xff794084),
    ];
    final hue = tones[space.id.hashCode % tones.length];
    final name = space.name.characters;
    final label = name.isEmpty
        ? '梦'
        : name.first.runes.first >= 0x1f000
        ? name.first
        : name.take(2).toString();
    final initials = Padding(
      padding: const EdgeInsets.all(5),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          label,
          style: TextStyle(
            color: Colors.white,
            fontSize: size * .48,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
    return AnimatedContainer(
      clipBehavior: Clip.antiAlias,
      duration: const Duration(milliseconds: 160),
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(active ? size * .29 : size * .47),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color.lerp(hue, Colors.white, .20)!, hue],
        ),
        border: Border.all(color: Colors.white.withValues(alpha: .09)),
      ),
      child: photo == null
          ? initials
          : PortraitImage(photo: photo!, placeholder: initials),
    );
  }
}

class ServerRail extends StatelessWidget {
  const ServerRail({
    super.key,
    required this.spaces,
    required this.selected,
    required this.connected,
    required this.onSelect,
    required this.create,
    required this.join,
    required this.settings,
    this.photoOf,
    this.small = false,
  });
  final List<Space> spaces;
  final Portrait? Function(Space)? photoOf;
  final String? selected, connected;
  final ValueChanged<Space?> onSelect;
  final VoidCallback create, join, settings;
  final bool small;
  @override
  Widget build(BuildContext context) {
    final side = small ? 38.0 : 43.0;
    Widget item({
      required Widget child,
      required String title,
      required bool active,
      required VoidCallback tap,
      required Key key,
      bool live = false,
    }) {
      return Tooltip(
        message: title,
        preferBelow: false,
        child: InkWell(
          key: key,
          onTap: tap,
          hoverColor: Colors.white.withValues(alpha: .045),
          child: SizedBox(
            height: side + 11,
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (active || live)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      width: 4,
                      height: active ? 31 : 10,
                      decoration: BoxDecoration(
                        color: active ? moonlight : voiceGreen,
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(4),
                        ),
                      ),
                    ),
                  ),
                child,
                if (live)
                  Positioned(
                    bottom: 1,
                    right: 4,
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: voiceGreen,
                        border: Border.all(color: railBase, width: 2),
                      ),
                      child: const Icon(
                        Icons.headphones_rounded,
                        size: 12,
                        color: railBase,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return Material(
      color: railBase,
      child: SizedBox(
        width: small ? 57 : 68,
        child: LayoutBuilder(
          builder: (context, box) => Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.only(top: 6, bottom: 8),
                  children: [
                    item(
                      key: const Key('server_home'),
                      title: '我的服务器',
                      active: selected == null,
                      tap: () => onSelect(null),
                      child: Container(
                        alignment: Alignment.center,
                        width: side,
                        height: side,
                        decoration: BoxDecoration(
                          color: selected == null
                              ? linkPurple
                              : const Color(0xff282a34),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: SoundGlyph(
                          size: side * .54,
                          color: selected == null ? Colors.white : dreamMint,
                        ),
                      ),
                    ),
                    const Divider(
                      indent: 16,
                      endIndent: 16,
                      color: workspaceLine,
                      height: 14,
                    ),
                    for (final s in spaces)
                      item(
                        key: ValueKey('server_rail_${s.id}'),
                        title: s.invite == null
                            ? s.name
                            : '${s.name} · ${s.invite}',
                        active: s.id == selected,
                        live: s.id == connected,
                        tap: () => onSelect(s),
                        child: ServerMark(
                          space: s,
                          photo: photoOf?.call(s),
                          active: s.id == selected,
                          size: side,
                        ),
                      ),
                    const SizedBox(height: 7),
                    Center(
                      child: PopupMenuButton<String>(
                        tooltip: '创建或加入服务器',
                        key: const Key('server_add'),
                        offset: Offset(side, 0),
                        onSelected: (v) => v == 'new' ? create() : join(),
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'new', child: Text('创建服务器')),
                          PopupMenuItem(value: 'join', child: Text('加入服务器')),
                        ],
                        child: Container(
                          width: side,
                          height: side,
                          decoration: const BoxDecoration(
                            color: Color(0xff25272e),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.add_rounded,
                            size: 26,
                            color: voiceGreen,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (box.maxHeight > 185)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: IconButton(
                    onPressed: settings,
                    tooltip: '设置与更新',
                    icon: const Icon(
                      Icons.settings_outlined,
                      color: workspaceSubtle,
                      size: 21,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
