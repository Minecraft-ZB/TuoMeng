import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/platform/android_call_back.dart';
import 'package:tuomeng/platform/android_platform.dart';
import 'package:tuomeng/platform/android_background_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/call_back');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidPlatformBridge android;
  late List<String> requests;
  setUp(() {
    android = AndroidPlatformBridge(methodChannel: channel);
    requests = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add(call.method);
      return true;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    android.dispose();
  });
  testWidgets(
    'back first closes a dialog then the server view and preserves voice at root',
    (tester) async {
      var selected = true;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) => AndroidCallBack(
              active: true,
              bridge: android,
              backToList: selected
                  ? () => setState(() => selected = false)
                  : null,
              child: Scaffold(
                body: TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(title: Text('设置')),
                  ),
                  child: Text(selected ? '频道' : '大厅'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('频道'));
      await tester.pumpAndSettle();
      expect(find.text('设置'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('频道'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('大厅'), findsOneWidget);
      expect(requests, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(requests, ['moveCallToBackground']);
      expect(find.text('大厅'), findsOneWidget);
    },
  );

  testWidgets('shows battery status and opens system preferences on tap only', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AndroidBackgroundSettings(bridge: android)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('系统已允许'), findsOneWidget);
    expect(requests, ['batteryUnrestricted']);
    await tester.tap(find.text('后台通话'));
    await tester.pumpAndSettle();
    expect(requests.last, 'openBackgroundSettings');
  });
}
