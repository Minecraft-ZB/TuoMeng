import 'package:flutter/material.dart';

/// Keep the same TextField, controller, focus and selection while revealing.
class SecretToggle extends StatelessWidget {
  const SecretToggle({super.key, required this.hidden, required this.toggle});
  final bool hidden;
  final VoidCallback toggle;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: hidden ? '显示内容' : '隐藏内容',
    onPressed: toggle,
    icon: Icon(
      hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined,
      size: 19,
    ),
  );
}
