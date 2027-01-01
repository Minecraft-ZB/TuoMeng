import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Windows platform integration. Native messages can only supply a candidate
/// join link. The lobby still validates the service and asks before joining.
class WindowsShell {
  WindowsShell(this.profile, {MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('tuomeng/windows_shell');

  final String profile;
  final MethodChannel _channel;
  final invite = ValueNotifier<String?>(null);
  final closeToTray = ValueNotifier(true);
  final startup = ValueNotifier(false);
  String get _closeKey => 'closeToTray.$profile';
  String get _hintKey => 'trayHintShown.$profile';

  void acceptLink(Object? value) {
    if (value is! String ||
        value.length > 4096 ||
        !value.startsWith('tuomeng://join?') ||
        value.contains(RegExp(r'[\x00-\x1f"]'))) {
      return;
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.host != 'join' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.path.isNotEmpty ||
        !uri.queryParameters.containsKey('code')) {
      return;
    }
    invite.value = value;
  }

  String? takeLink() {
    final link = invite.value;
    invite.value = null;
    return link;
  }

  Future<void> attach() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'invite') acceptLink(call.arguments);
    });
    try {
      acceptLink(await _channel.invokeMethod<String>('ready'));
      if (profile == 'default') {
        startup.value =
            await _channel.invokeMethod<bool>('getStartup') ?? false;
      }
    } on PlatformException {
      // No registry access should block a call.
    } on MissingPluginException {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    closeToTray.value = prefs.getBool(_closeKey) ?? true;
  }

  Future<bool> setStartup(bool enabled) async {
    if (profile != 'default') return false;
    try {
      if (await _channel.invokeMethod<bool>('setStartup', enabled) != true) {
        return false;
      }
      final actual = await _channel.invokeMethod<bool>('getStartup');
      if (actual != null) startup.value = actual;
      return actual == enabled;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> setCloseToTray(bool enabled) async {
    final saved = await (await SharedPreferences.getInstance()).setBool(
      _closeKey,
      enabled,
    );
    if (saved) closeToTray.value = enabled;
    return saved;
  }

  Future<void> firstTrayHint() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_hintKey) == true) return;
    if (await _channel.invokeMethod<bool>('trayHint') == true) {
      await prefs.setBool(_hintKey, true);
    }
  }

  Future<int?> freeBytes(String directory) =>
      _channel.invokeMethod<int>('freeBytes', directory);

  void dispose() {
    _channel.setMethodCallHandler(null);
    invite.dispose();
    startup.dispose();
    closeToTray.dispose();
  }
}
