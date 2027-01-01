import 'dart:async';

import 'package:flutter/material.dart';

import 'android_platform.dart';
import 'platform_bridge.dart';

/// Keep an active voice call alive at the root of the Android task. Dialogs
/// and drawers use their own routes/local history and get back events first.
class AndroidCallBack extends StatelessWidget {
  const AndroidCallBack({
    super.key,
    required this.bridge,
    required this.active,
    required this.child,
    this.backToList,
  });

  final PlatformBridge bridge;
  final bool active;
  final Widget child;
  final VoidCallback? backToList;

  @override
  Widget build(BuildContext context) {
    final android = bridge;
    if (android is! AndroidPlatformBridge) return child;
    return PopScope<Object?>(
      canPop: !active && backToList == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !context.mounted) return;
        final route = ModalRoute.of(context);
        if (route?.isCurrent != true) return;
        if (route!.willHandlePopInternally) {
          Navigator.of(context).pop();
        } else if (backToList != null) {
          backToList!();
        } else if (active) {
          unawaited(android.moveCallToBackground());
        }
      },
      child: child,
    );
  }
}
