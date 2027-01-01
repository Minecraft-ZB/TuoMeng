import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/space_client.dart';
import '../dream_ui.dart';

/// This state belongs to one live account and workspace. Opening a workspace
/// or regaining access establishes a baseline, never a batch of stale alerts.
class ChannelMentions {
  (String, String)? _owner;
  Map<String, int> _cursors = const {};

  void clear() {
    _owner = null;
    _cursors = const {};
  }

  VoiceChannel? receive(String space, SpaceDetail data) {
    final owner = (space, data.self);
    final previous = _owner == owner ? _cursors : const <String, int>{};
    final current = <String, int>{};
    VoiceChannel? latest;
    for (final channel in data.channels) {
      final cursor = channel.latestMessageId;
      if (!channel.isText ||
          !channel.allowed ||
          !channel.unlocked ||
          cursor == null) {
        continue;
      }
      final old = previous[channel.id];
      current[channel.id] = old != null && old > cursor ? old : cursor;
      final mention = channel.latestMentionId;
      if (old != null &&
          mention > old &&
          mention <= cursor &&
          mention > (latest?.latestMentionId ?? 0)) {
        latest = channel;
      }
    }
    _owner = owner;
    _cursors = current;
    return latest;
  }
}

String _tag(SpaceMember member) {
  final id = member.id;
  final suffix = id.length <= 8 ? id : id.substring(id.length - 8);
  return '@${member.name}#$suffix';
}

String mentionTag(SpaceMember member, Iterable<SpaceMember> roster) {
  final ambiguous = roster.any(
    (m) => m.id != member.id && !m.blocked && m.name == member.name,
  );
  return ambiguous ? _tag(member) : '@${member.name}';
}

bool mentionsMe(String text, String? self, Map<String, SpaceMember> members) {
  if (self == null || !text.contains('@')) return false;
  final member = members[self];
  if (member == null || member.blocked) return false;
  final labels = {_tag(member), mentionTag(member, members.values)};
  for (final label in labels) {
    final name = RegExp.escape(label);
    if (RegExp(
      r'(?:^|[^\w.+@-])' + name + r'(?=$|[\s,.;:!?，。；：！？、（）()\[\]{}“”「」])',
      unicode: true,
    ).hasMatch(text)) {
      return true;
    }
  }
  return false;
}

/// Never pass chat text, names, access tokens or a channel id to the OS.
Future<bool> sendSystemMention() async {
  final channel = switch (defaultTargetPlatform) {
    TargetPlatform.windows => const MethodChannel('tuomeng/windows_shell'),
    TargetPlatform.android => const MethodChannel(
      'io.github.minecraftzb.tuomeng/platform',
    ),
    _ => null,
  };
  try {
    return await channel?.invokeMethod<bool>('mention') ?? false;
  } on Exception {
    return false;
  }
}

class MentionNotice extends StatelessWidget {
  const MentionNotice({
    super.key,
    required this.channel,
    required this.onClose,
    required this.onOpen,
  });
  final String channel;
  final VoidCallback onClose, onOpen;
  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 430),
      child: Material(
        color: raisedSurface,
        elevation: 8,
        borderRadius: BorderRadius.circular(12),
        child: Row(
          children: [
            const SizedBox(width: 12),
            const Icon(
              Icons.alternate_email_rounded,
              color: dreamMint,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '有人在 #$channel 提到了你',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(onPressed: onOpen, child: const Text('查看')),
            IconButton(
              tooltip: '关闭提及提醒',
              icon: const Icon(Icons.close, size: 18),
              onPressed: onClose,
            ),
          ],
        ),
      ),
    ),
  );
}
