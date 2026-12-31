import 'package:flutter/material.dart';

import '../../core/portraits.dart';
import '../dream_ui.dart';

/// Only display a device reported for the current voice session.
class VoiceAvatar extends StatelessWidget {
  const VoiceAvatar(
    this.name, {
    required this.device,
    required this.size,
    this.speaking = false,
    this.photo,
    super.key,
  });

  final String name;
  final String? device;
  final double size;
  final bool speaking;
  final Portrait? photo;

  @override
  Widget build(BuildContext context) {
    final avatar = DreamAvatar(
      name,
      size: size,
      speaking: speaking,
      photo: photo,
    );
    final mobile = device == 'mobile';
    if (!mobile && device != 'desktop') return avatar;
    final large = size >= 40;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        avatar,
        Positioned(
          right: -3,
          bottom: -2,
          child: Tooltip(
            message: mobile ? '手机端' : '电脑端',
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: channelBase,
                shape: BoxShape.circle,
                border: Border.all(color: workspaceLine),
              ),
              child: Padding(
                padding: EdgeInsets.all(large ? 4 : 2),
                child: Icon(
                  mobile
                      ? Icons.smartphone_rounded
                      : Icons.desktop_windows_rounded,
                  size: large ? 15 : 11,
                  color: mobile ? dreamMint : dreamLilac,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
