import 'dart:convert';
import 'dart:typed_data';

import 'api_client.dart';
import 'models.dart';

typedef SpaceJson = Map<String, dynamic>;

class VoiceChannel {
  VoiceChannel(SpaceJson d)
    : id = d['id'] as String,
      name = d['name'] as String,
      people = (d['voiceCount'] as int?) ?? 0,
      isDefault = d['isDefault'] == true;
  final String id, name;
  final int people;
  final bool isDefault;
}

class SpaceMember {
  SpaceMember(SpaceJson d)
    : id = d['id'] as String,
      name = d['nickname'] as String,
      role = d['role'] as String,
      blocked = d['blocked'] == true,
      voiceMuted = d['voiceMuted'] == true,
      textMuted = d['textMuted'] == true,
      channel = d['channelId'] as String?,
      pending = d['pendingChannelId'] as String?,
      participant = d['participantId'] as String?;
  final String id, name, role;
  final bool blocked, voiceMuted, textMuted;
  final String? channel, pending, participant;
  String get badge => switch (role) {
    'owner' => '房主',
    'admin' => '管理员',
    _ => '成员',
  };
}

class SpaceDetail {
  SpaceDetail(SpaceJson d)
    : role = d['role'] as String,
      self = d['selfId'] as String,
      channels = (d['channels'] as List)
          .cast<SpaceJson>()
          .map(VoiceChannel.new)
          .toList(),
      members = (d['members'] as List)
          .cast<SpaceJson>()
          .map(SpaceMember.new)
          .toList();
  final String self, role;
  final List<VoiceChannel> channels;
  final List<SpaceMember> members;
  bool get owner => role == 'owner';
  bool get manages => owner || role == 'admin';
  bool mayManage(SpaceMember person) =>
      manages &&
      self != person.id &&
      person.role != 'owner' &&
      (owner || person.role == 'member');
  SpaceMember? get me => members.where((m) => m.id == self).firstOrNull;
  String? nameOf(String? id) =>
      channels.where((c) => c.id == id).firstOrNull?.name;
}

class SharedFile {
  SharedFile(SpaceJson d)
    : id = d['id'] as String,
      name = d['name'] as String,
      bytes = d['sizeBytes'] as int,
      mime = d['mimeType'] as String;
  final String id, name, mime;
  final int bytes;
  String get size => bytes >= 1048576
      ? '${(bytes / 1048576).toStringAsFixed(1)} MB'
      : bytes >= 1024
      ? '${(bytes / 1024).ceil()} KB'
      : '$bytes B';
  bool get image => const {
    'image/jpeg',
    'image/png',
    'image/webp',
    'image/gif',
  }.contains(mime);
  bool get text =>
      (mime == 'text/plain' ||
          RegExp(
            r'\.(txt|log|md|csv|json|yaml|srt|ini|xml)$',
            caseSensitive: false,
          ).hasMatch(name)) &&
      bytes <= 512 * 1024;
}

class SpaceMessage {
  SpaceMessage(SpaceJson d)
    : id = d['id'] as int,
      author = d['userId'] as String,
      name = d['nickname'] as String,
      text = d['text'] as String? ?? '',
      at = DateTime.parse(d['createdAt'] as String).toLocal(),
      file = d['attachment'] == null
          ? null
          : SharedFile(d['attachment'] as SpaceJson);
  final int id;
  final String author, name, text;
  final DateTime at;
  final SharedFile? file;
}

class HistoryPage {
  HistoryPage(SpaceJson d)
    : messages = (d['messages'] as List)
          .cast<SpaceJson>()
          .map(SpaceMessage.new)
          .toList(),
      more = d['hasMore'] == true,
      textMuted = d['textMuted'] == true;
  final List<SpaceMessage> messages;
  final bool more, textMuted;
}

/// Bound to the logged-in account and space. Never expose the token to a
/// viewer or an external URL, even for attachments.
class SpaceClient {
  SpaceClient(this._api, this._server, this._token, this.id, this.name);
  final TuoMengApiClient _api;
  final String _server, _token;
  final String id, name;
  String get _path => 'spaces/${Uri.encodeComponent(id)}';
  String _channel(String channel) =>
      '$_path/channels/${Uri.encodeComponent(channel)}';
  Future<SpaceJson> _call(String path, [Map<String, Object?>? body]) =>
      _api.lobby(_server, path, token: _token, body: body);
  Future<SpaceDetail> detail() async => SpaceDetail(await _call(_path));
  Future<SpaceDetail> channel(
    String action, {
    String? channelId,
    String? name,
    bool confirmHistory = false,
  }) async => SpaceDetail(
    await _call('$_path/channels', {
      'action': action,
      'channelId': ?channelId,
      'name': ?name,
      if (confirmHistory) 'confirmHistory': true,
    }),
  );
  Future<SpaceDetail> member(
    String userId,
    String action, {
    bool? enabled,
    String? channelId,
  }) async => SpaceDetail(
    await _call('$_path/members', {
      'action': action,
      'userId': userId,
      'enabled': ?enabled,
      'channelId': ?channelId,
    }),
  );
  Future<HistoryPage> history(String channel, {int? before, int? after}) async {
    final query = Uri(
      queryParameters: {
        'limit': '50',
        if (before != null) 'before': '$before',
        if (after != null) 'after': '$after',
      },
    ).query;
    return HistoryPage(await _call('${_channel(channel)}/messages?$query'));
  }

  Future<SpaceMessage> post(String channel, String text) async => SpaceMessage(
    await _call('${_channel(channel)}/messages', {'text': text}),
  );
  Future<SpaceMessage> upload(
    String channel,
    String name,
    Uint8List bytes,
  ) async {
    final raw = await _api.spaceFile(
      _server,
      '${_channel(channel)}/files',
      _token,
      name: name,
      bytes: bytes,
    );
    return SpaceMessage(jsonDecode(utf8.decode(raw)) as SpaceJson);
  }

  Future<Uint8List> download(String channel, SharedFile file) async {
    final data = await _api.spaceFile(
      _server,
      '${_channel(channel)}/files/${Uri.encodeComponent(file.id)}',
      _token,
    );
    if (data.length != file.bytes) throw const FormatException('文件不完整');
    return data;
  }

  Future<RoomSessionData> admit(String channel) async =>
      RoomSessionData.fromJson(
        await _call('$_path/voice', {
          if (channel != 'default') 'channelId': channel,
        }),
      );
}

String spaceError(Object e) =>
    e is ApiException ? e.displayMessage : '操作没有完成，请检查网络后重试。';
