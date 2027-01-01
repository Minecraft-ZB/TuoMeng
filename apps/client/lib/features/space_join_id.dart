import 'package:flutter/material.dart';
import 'dream_ui.dart';

class SpaceJoinIdChip extends StatelessWidget {
  const SpaceJoinIdChip(
    this.id, {
    super.key,
    this.actionKey,
    required this.onCopy,
    this.large = false,
  });
  final String id;
  final Key? actionKey;
  final VoidCallback? onCopy;
  final bool large;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: '复制服务器加入 ID',
    child: Material(
      color: const Color(0xff1e3937),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        key: actionKey,
        onTap: onCopy,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          constraints: BoxConstraints(minHeight: large ? 44 : 32),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '加入 ID',
                style: TextStyle(color: Color(0xffadd7d1), fontSize: 12),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    id,
                    maxLines: 1,
                    style: const TextStyle(
                      color: dreamMint,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .25,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              const Icon(Icons.copy_rounded, size: 15, color: dreamMint),
            ],
          ),
        ),
      ),
    ),
  );
}
