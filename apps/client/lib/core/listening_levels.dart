import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'models.dart';

// A voice ticket is temporary. Bind a preference only to two authenticated
// accounts at the same service, never to a nickname or a displayed avatar.
class ListeningLevels {
  final keys = <String, String>{};
  final current = <String, double>{};
  void clear() {
    keys.clear();
    current.clear();
  }

  void refresh(
    String server,
    String self,
    List<ServerRoomMember> members,
    Map<String, double> saved,
  ) {
    final owner = members
        .where((m) => m.participantId == self)
        .firstOrNull
        ?.actorId;
    final present = members.map((m) => m.participantId).toSet();
    keys.removeWhere((id, _) => !present.contains(id));
    current.removeWhere((id, _) => !present.contains(id));
    for (final member in members) {
      final id = member.participantId;
      if (id == self) continue;
      if (owner != null && member.actorId != null) {
        final key = keys.putIfAbsent(
          id,
          () => sha256
              .convert(utf8.encode(jsonEncode([server, owner, member.actorId])))
              .toString(),
        );
        current.putIfAbsent(id, () => saved[key] ?? 1);
      } else {
        current.putIfAbsent(id, () => 1);
      }
    }
  }

  Map<String, double>? persist(
    String id,
    double volume,
    Map<String, double> saved,
  ) {
    current[id] = volume;
    final key = keys[id];
    if (key == null) return null;
    final copy = Map.of(saved)..remove(key);
    if (volume != 1) copy[key] = volume;
    return copy;
  }
}
