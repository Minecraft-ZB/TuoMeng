import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuomeng/core/lobby_controller.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/room_controller.dart';
import 'package:tuomeng/features/home/server_order.dart';
import 'package:tuomeng/features/home/server_rail.dart';
import 'package:tuomeng/features/settings/game_settings.dart';
import 'package:tuomeng/platform/platform_bridge.dart';
import 'package:tuomeng/platform/windows_game_tools.dart';

class _Call extends Fake with ChangeNotifier implements VoiceRoomController {
  @override
  UserProfileSettings settings = const UserProfileSettings(clientId: 'ui-test');
  @override
  bool isInRoom = true;
  @override
  bool isHostMuted = false;
  @override
  bool isDeafened = false;
  @override
  bool isManualMuted = true;
  @override
  bool isMicActivelyPublishing = false;
  @override
  int callGeneration = 1;
  @override
  RoomConnectionPhase connectionPhase = RoomConnectionPhase.connected;
  @override
  List<RoomMemberView> members = [];
  @override
  Future<void> setPttBinding(PttKeyBinding binding) async {
    settings = settings.copyWith(
      pttVirtualKeyCode: binding.virtualKeyCode,
      pttModifiers: binding.modifiers,
    );
    notifyListeners();
  }

  void update() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  Space space(String id) =>
      Space.fromJson({'id': id, 'name': id, 'memberCount': 1});

  test(
    'server sort, group and collapse persist per account across refresh',
    () async {
      final groups = ServerOrder(('example', 'a'));
      final list = [space('1'), space('2'), space('3')];
      groups.assign(list[0], '开黑');
      groups.move(list, list[2], list[0]);
      expect(groups.folder(list[2]), '开黑');
      groups.fold('开黑');
      expect(await groups.save(list), isTrue);
      final reload = ServerOrder(('example', 'a'));
      await reload.load();
      final refreshed = [space('1'), space('2'), space('3'), space('4')];
      expect(reload.ordered(refreshed).map((s) => s.id), ['3', '1', '2', '4']);
      expect(reload.collapsed('开黑'), isTrue);
      expect(reload.folder(refreshed[2]), '开黑');
      final other = ServerOrder(('example', 'b'));
      await other.load();
      expect(other.ordered(refreshed).first.id, '1');
      expect(other.folder(refreshed[2]), isNull);
    },
  );

  testWidgets('dragging a server icon reorders without opening it', (t) async {
    final list = [space('a'), space('b'), space('c')];
    final order = ServerOrder('test');
    int taps = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (ctx, set) => ServerRail(
              spaces: order.ordered(list),
              selected: null,
              connected: null,
              order: order,
              onSelect: (_) => taps++,
              create: () {},
              join: () {},
              onGroup: (_) {},
              onFolder: (name) => set(() => order.fold(name)),
              onMove: (a, b) => set(() => order.move(list, a, b)),
            ),
          ),
        ),
      ),
    );
    final from = find.byKey(const ValueKey('server_rail_c'));
    final to = find.byKey(const ValueKey('server_rail_a'));
    final pointer = await t.startGesture(t.getCenter(from));
    await t.pump(const Duration(milliseconds: 330));
    await pointer.moveTo(t.getCenter(to));
    await t.pump(const Duration(milliseconds: 80));
    await pointer.up();
    await t.pumpAndSettle();
    expect(taps, 0);
    expect(t.getCenter(from).dy, lessThan(t.getCenter(to).dy));
    expect(order.ordered(list).first.id, 'c');
  });

  test('disabled game tools remain opt-in across old profiles', () {
    final old = UserProfileSettings.fromJson({}, fallbackClientId: 'a');
    expect(old.gameHud || old.callHotkeys, isFalse);
    expect(old.gameHudPassthrough, isTrue);
    final next = old.copyWith(
      gameHud: true,
      callHotkeys: true,
      gameHudPassthrough: false,
      voiceSensitivity: 107,
      pttVirtualKeyCode: bindingFor(LogicalKeyboardKey.f11),
    );
    final loaded = UserProfileSettings.fromJson(
      next.toJson(),
      fallbackClientId: 'a',
    );
    expect(loaded.voiceSensitivity, 100);
    expect(loaded.callHotkeys && loaded.gameHud, isTrue);
    expect(loaded.gameHudPassthrough, isFalse);
    expect(loaded.pttKeyBinding.displayName, 'F11');
    expect(bindingFor(LogicalKeyboardKey.escape), isNull);
  });

  testWidgets('talk key recorder saves on release and Esc cancels', (t) async {
    final call = _Call();
    addTearDown(call.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => recordTalkKey(context, call),
            child: const Text('record'),
          ),
        ),
      ),
    );
    await t.tap(find.text('record'));
    await t.pumpAndSettle();
    expect(WindowsGameTools.recordingKey, isTrue);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyDownEvent(LogicalKeyboardKey.keyG);
    expect(call.settings.pttVirtualKeyCode, 0x56);
    await t.sendKeyUpEvent(LogicalKeyboardKey.keyG);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(call.settings.pttVirtualKeyCode, 0x47);
    final binding = UserProfileSettings.fromJson(
      call.settings.toJson(),
      fallbackClientId: '',
    ).pttKeyBinding;
    expect(binding.displayName, contains('Ctrl'));
    expect(binding.matches({0x47}.contains), isFalse);
    expect(binding.matches({0x47, 0x11}.contains), isTrue);
    expect(WindowsGameTools.recordingKey, isFalse);
    await t.tap(find.text('record'));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(WindowsGameTools.recordingKey, isFalse);
    expect(call.settings.pttVirtualKeyCode, 0x47);
  });

  testWidgets('call window and shortcut registration both stop on leave', (
    t,
  ) async {
    const channel = MethodChannel('tuomeng/call_tools');
    final messenger = t.binding.defaultBinaryMessenger;
    final updates = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'ducking') return true;
      updates.add(call.arguments as Map);
      return {'keys': true, 'overlay': true};
    });
    final call = _Call();
    int notices = 0;
    final tools = WindowsGameTools(call, onDucking: () => notices++);
    addTearDown(() {
      tools.dispose();
      call.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
    await t.pump();
    expect(updates.last['label'], '');
    expect(updates.last['keys'], isFalse);
    call.settings = call.settings.copyWith(gameHud: true, callHotkeys: true);
    call.update();
    await t.pump();
    expect(updates.last['keys'], isTrue);
    expect(updates.last['label'], contains('已闭麦'));
    call.isInRoom = false;
    call.update();
    await t.pump();
    expect(updates.last['label'], '');
    expect(updates.last['keys'], isFalse);
    expect(notices, 1);
  });
}
