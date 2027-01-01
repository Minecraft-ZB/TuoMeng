import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuomeng/platform/windows_shell.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('only a typed join link reaches the lobby, once', () {
    final shell = WindowsShell('default');
    addTearDown(shell.dispose);
    for (final link in [
      'https://example.org',
      'tuomeng://join?unknown',
      'tuomeng://user@join?code=TM-FAKE',
      'tuomeng://join?code=invalid\n',
    ]) {
      shell.acceptLink(link);
      expect(shell.takeLink(), isNull);
    }
    const expected = 'tuomeng://join?code=TM-FAKE';
    shell.acceptLink(expected);
    expect(shell.takeLink(), expected);
    expect(shell.takeLink(), isNull);
  });
  test(
    'startup opt-in confirms native state and remembers close behavior',
    () async {
      SharedPreferences.setMockInitialValues({});
      const channel = MethodChannel('test/desktop-shell');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var startup = false;
      var prompts = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setStartup') startup = call.arguments as bool;
        if (call.method == 'getStartup') return startup;
        if (call.method == 'trayHint') ++prompts;
        if (call.method == 'ready') return '';
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final shell = WindowsShell('default', channel: channel);
      addTearDown(shell.dispose);
      await shell.attach();
      expect(shell.startup.value, isFalse);
      expect(await shell.setStartup(true), isTrue);
      expect(shell.startup.value, isTrue);
      expect(shell.closeToTray.value, isTrue);
      expect(await shell.setCloseToTray(false), isTrue);
      await shell.firstTrayHint();
      await shell.firstTrayHint();
      expect(prompts, 1);
      await shell.attach();
      expect(shell.closeToTray.value, isFalse);
    },
  );
}
