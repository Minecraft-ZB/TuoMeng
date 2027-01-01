import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/listening_levels.dart';
import 'package:tuomeng/core/models.dart';
import 'package:tuomeng/core/profile_store.dart';

void main() {
  test('mute follows the account after rejoin without affecting namesakes', () {
    ServerRoomMember m(String id, String actor) => ServerRoomMember.fromJson({
      'participantId': id,
      'actorId': actor,
      'nickname': '同名',
    });
    final levels = ListeningLevels();
    levels.refresh('test', 'self', [m('self', 'a'), m('r', 'b')], {});
    final saved = levels.persist('r', 0, {})!;
    final store = UserProfileSettings(clientId: 'self', listeningLevels: saved);
    final restored = UserProfileSettings.fromJson(
      store.toJson(),
      fallbackClientId: 'fallback',
    ).listeningLevels;
    levels.clear();
    levels.refresh('test', 's', [
      m('s', 'a'),
      m('new', 'b'),
      m('r', 'c'),
    ], restored);
    expect(levels.current, {'new': 0.0, 'r': 1.0});
    levels.refresh('test', 's', [m('s', 'a')], restored);
    expect(levels.current, isEmpty);
    levels.clear();
    levels.refresh('other', 's', [m('s', 'a'), m('new', 'b')], restored);
    expect(levels.current, {'new': 1.0});
  });
}
