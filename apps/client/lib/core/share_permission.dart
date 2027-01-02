import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

/// Windows Application Loopback can isolate a process tree starting at 20348.
bool get supportsDesktopSound {
  if (!Platform.isWindows) return false;
  final match = RegExp(r'(\d{5,})').firstMatch(Platform.operatingSystemVersion);
  return match != null && int.parse(match.group(1)!) >= 20348;
}

Future<(int, int)?> prepareDesktopSource(
  String sourceId, {
  required bool window,
}) async {
  if (!Platform.isWindows) return null;
  final size = await const MethodChannel('tuomeng/windows_audio')
      .invokeListMethod<int>('prepareDesktopSource', {
    'id': sourceId,
    'window': window,
  });
  if (size == null || size.length != 2 || size[0] <= 0 || size[1] <= 0) {
    return null;
  }
  return (size[0], size[1]);
}

// Capabilities come from the room service. Older clients use autoSubscribe
// and must never start silently downloading video or playing screen audio.
bool supportsScreenShare(String? metadata) {
  if (metadata == null || metadata.isEmpty) return false;
  try {
    final data = jsonDecode(metadata);
    return data is Map && data['screenShare'] == true;
  } on FormatException {
    return false;
  }
}

lk.ParticipantTrackPermission? shareAllowedTracks(
  String identity,
  String? metadata,
  List<String> microphones,
) {
  if (supportsScreenShare(metadata)) {
    return lk.ParticipantTrackPermission(identity, true, null);
  }
  // Omit the peer rather than sending an ambiguous empty list of track SIDs.
  if (microphones.isEmpty) return null;
  return lk.ParticipantTrackPermission(identity, false, microphones);
}

class SharePermission {
  SharePermission(this.room);
  final lk.Room room;
  bool _limited = false;

  bool get canShare {
    final local = room.localParticipant;
    if (local == null || !supportsScreenShare(local.metadata)) return false;
    final grants = local.permissions;
    return grants.canPublish &&
        (grants.canPublishSources.isEmpty ||
            grants.canPublishSources.any((s) => s.name == 'SCREEN_SHARE'));
  }

  bool canReceiveFrom(lk.RemoteParticipant sender) =>
      room.localParticipant?.permissions.canSubscribe == true &&
      supportsScreenShare(sender.metadata);

  // Restrict before the first share publication. Refresh after a membership
  // change and a mic republish. Keep voice grants for every generation.
  void sync(bool sharing) {
    final local = room.localParticipant;
    if (local == null) return;
    if (!sharing) {
      if (_limited) {
        local.setTrackSubscriptionPermissions(allParticipantsAllowed: true);
        _limited = false;
      }
      return;
    }
    final microphones = local.trackPublications.values
        .where((p) => p.source == lk.TrackSource.microphone)
        .map((p) => p.sid)
        .toList(growable: false);
    final rules = <lk.ParticipantTrackPermission>[];
    for (final peer in room.remoteParticipants.values) {
      final rule = shareAllowedTracks(peer.identity, peer.metadata, microphones);
      if (rule != null) rules.add(rule);
    }
    local.setTrackSubscriptionPermissions(
      allParticipantsAllowed: false,
      trackPermissions: rules,
    );
    _limited = true;
  }

  void dispose() {
    // This participant is leaving. Do not reopen access to a live track as
    // part of teardown, even if a platform capture stops asynchronously.
    _limited = false;
  }
}
