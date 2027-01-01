import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'api_client.dart';
import 'models.dart';
import 'portraits.dart';
import 'space_events.dart';
export 'space_events.dart';

typedef SpaceJson = Map<String, dynamic>;

List<String> _names(Object? raw) =>
    raw is List ? List.unmodifiable(raw.whereType<String>()) : const [];

class VoiceChannel {
  VoiceChannel(SpaceJson d)
    : id = d['id'] as String,
      name = d['name'] as String,
      unread = d['unread'] as int?,
      latestMessageId = d['latestMessageId'] as int?,
      latestMentionId = (d['latestMentionId'] as int?) ?? 0,
      people = (d['voiceCount'] as int?) ?? 0,
      isDefault = d['isDefault'] == true,
      kind = d['kind'] as String? ?? 'voice',
      locked = d['locked'] == true,
      unlocked = d['locked'] != true || d['unlocked'] == true,
      allowed = d['allowed'] != false,
      canWrite = d['canWrite'] != false,
      access = d['access'] as String? ?? 'member',
      writeAccess = d['writeAccess'] as String? ?? 'member',
      roles = _names(d['roles']),
      writeRoles = _names(d['writeRoles']);
  final String id, name;
  final int people;
  final int? unread;
  final int? latestMessageId;
  final int latestMentionId;
  final bool isDefault;
  final bool locked, unlocked, allowed, canWrite;
  final String kind, access, writeAccess;
  final List<String> roles, writeRoles;
  bool get isText => kind == 'text';
}

class SpaceMember {
  SpaceMember(SpaceJson d)
    : id = d['id'] as String,
      avatarVersion = d['avatarVersion'] as String?,
      name = d['nickname'] as String,
      role = d['role'] as String? ?? 'member',
      roles = _names(d['roles']),
      blocked = d['blocked'] == true,
      deafened = d['deafened'] == true,
      voiceMuted = d['voiceMuted'] == true,
      textMuted = d['textMuted'] == true,
      channel = d['channelId'] as String?,
      deviceKind = voiceDeviceKind(d['deviceKind']),
      pending = d['pendingChannelId'] as String?,
      participant = d['participantId'] as String?;
  final String id, name, role;
  final String? avatarVersion;
  final List<String> roles;
  final bool blocked, voiceMuted, textMuted, deafened;
  final String? channel, pending, participant, deviceKind;
  String get badge => switch (role) {
    'owner' => '房主',
    'admin' => '管理员',
    _ => '成员',
  };
}

class SpaceDetail {
  SpaceDetail(SpaceJson d)
    : events = d['events'] == true,
      role = d['role'] as String,
      avatarVersion = d['avatarVersion'] as String?,
      name = d['name'] as String? ?? '',
      inviteCode = (d['joinId'] ?? d['inviteCode']) as String?,
      locked = d['locked'] == true,
      inviteRole = d['inviteRole'] as String? ?? 'owner',
      totalMembers =
          (d['totalMembers'] ??
                  d['memberCount'] ??
                  (d['members'] as List).length)
              as int,
      roles = _names(d['roles']),
      formerMembers = (d['formerMembers'] as List? ?? const [])
          .cast<SpaceJson>()
          .map(SpaceMember.new)
          .toList(),
      self = d['selfId'] as String,
      channels = (d['channels'] as List)
          .cast<SpaceJson>()
          .map(VoiceChannel.new)
          .toList(),
      members = (d['members'] as List)
          .cast<SpaceJson>()
          .map(SpaceMember.new)
          .toList();
  final bool events;
  final String self, role;
  final String? avatarVersion;
  final String name, inviteRole;
  final String? inviteCode;
  final bool locked;
  final int totalMembers;
  final List<String> roles;
  final List<SpaceMember> formerMembers;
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
      preview = d['preview'] == true,
      bytes = d['sizeBytes'] as int,
      mime = d['mimeType'] as String;
  final String id, name, mime;
  final int bytes;
  final bool preview;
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
  bool get longMessage => mime == 'text/plain; charset=utf-8';
  bool get text =>
      longMessage ||
      mime == 'text/plain' ||
      RegExp(
        r'\.(txt|log|md|csv|json|yaml|srt|ini|xml)$',
        caseSensitive: false,
      ).hasMatch(name);
}

class SpaceMessage {
  SpaceMessage(SpaceJson d)
    : id = d['id'] as int,
      quote = d['quote'] as String?,
      deleted = d['deleted'] == true,
      edited = d['edited'] == true,
      author = d['userId'] as String,
      name = d['nickname'] as String,
      text = d['text'] as String? ?? '',
      at = DateTime.parse(d['createdAt'] as String).toLocal(),
      file = d['attachment'] == null
          ? null
          : SharedFile(d['attachment'] as SpaceJson);
  final int id;
  final String author, name, text;
  final String? quote;
  final bool edited, deleted;
  final DateTime at;
  final SharedFile? file;
}

class HistoryPage {
  HistoryPage(SpaceJson d)
    : messages = (d['messages'] as List)
          .cast<SpaceJson>()
          .map(SpaceMessage.new)
          .toList(),
      changes = (d['changes'] as List? ?? const [])
          .cast<SpaceJson>()
          .map(SpaceMessage.new)
          .toList(),
      revision = d['revision'] as int?,
      moreChanges = d['moreChanges'] == true,
      more = d['hasMore'] == true,
      textMuted = d['textMuted'] == true;
  final List<SpaceMessage> messages, changes;
  final int? revision;
  final bool more, moreChanges, textMuted;
}

/// Bound to the logged-in account and space. Never expose the token to a
/// viewer or an external URL, even for attachments.
class SpaceClient {
  SpaceClient(this._api, this._server, this._token, this.id, this.name);
  late final _photos = PortraitBook(_api, _server, _token);
  Portrait? portrait(SpaceMember? member) => member == null
      ? null
      : _photos.get(member.avatarVersion, space: id, member: member.id);
  Future<SpaceDetail> rename(String name) async =>
      SpaceDetail(await _call('$_path/settings', {'name': name}));
  final TuoMengApiClient _api;
  final String _server, _token;
  final String id, name;
  String imageScope(String account, String channel) => sha256
      .convert(utf8.encode(jsonEncode([_server, account, id, channel])))
      .toString();
  String get service => _server;
  String get _path => 'spaces/${Uri.encodeComponent(id)}';
  String _channel(String channel) =>
      '$_path/channels/${Uri.encodeComponent(channel)}';
  Future<SpaceJson> _call(String path, [Map<String, Object?>? body]) =>
      _api.lobby(_server, path, token: _token, body: body);
  SpaceEvents listen() =>
      SpaceEvents(_api.spaceEventsUri(_server, _path), _token);
  Future<SpaceDetail> detail() async => SpaceDetail(await _call(_path));
  Future<SpaceDetail> settings({
    String? password,
    String? inviteRole,
    List<String>? roles,
  }) async => SpaceDetail(
    await _call('$_path/settings', {
      'password': ?password,
      'inviteRole': ?inviteRole,
      'roles': ?roles,
    }),
  );

  Future<void> deleteSpace(String confirmName) async {
    await _call('$_path/delete', {'confirmName': confirmName});
  }

  Future<SpaceDetail> channel(
    String action, {
    String? channelId,
    String? name,
    String? password,
    String? kind,
    String? access,
    List<String>? roles,
    String? writeAccess,
    List<String>? writeRoles,
    bool confirmHistory = false,
  }) async => SpaceDetail(
    await _call('$_path/channels', {
      'action': action,
      'channelId': ?channelId,
      'name': ?name,
      'password': ?password,
      'kind': ?kind,
      'access': ?access,
      'roles': ?roles,
      'writeAccess': ?writeAccess,
      'writeRoles': ?writeRoles,
      if (confirmHistory) 'confirmHistory': true,
    }),
  );
  Future<List<String>> audit() async =>
      ((await _call('$_path/audit'))['events'] as List).cast<String>();
  Future<SpaceDetail> member(
    String userId,
    String action, {
    bool? enabled,
    int? minutes,
    String? confirmName,
    List<String>? roles,
    String? channelId,
  }) async => SpaceDetail(
    await _call('$_path/members', {
      'action': action,
      'userId': userId,
      'enabled': ?enabled,
      'minutes': ?minutes,
      'confirmName': ?confirmName,
      'roles': ?roles,
      'channelId': ?channelId,
    }),
  );
  Future<void> markRead(String channel, int cursor) async {
    await _call('${_channel(channel)}/seen', {'cursor': cursor});
  }

  final _revisions = <String, int>{};
  Future<List<SpaceMessage>> search(String channel, String keyword) async =>
      HistoryPage(
        await _call('${_channel(channel)}/messages', {'search': keyword}),
      ).messages;
  Future<SpaceMessage> change(String channel, int id, {String? text}) async =>
      SpaceMessage(
        await _call('${_channel(channel)}/messages/$id', {
          'action': text == null ? 'delete' : 'edit',
          'text': ?text,
        }),
      );
  Future<SpaceMessage> reply(String channel, String text, int id) async =>
      SpaceMessage(
        await _call('${_channel(channel)}/messages', {
          'text': text,
          'replyTo': id,
        }),
      );
  Future<HistoryPage> history(String channel, {int? before, int? after}) async {
    final query = Uri(
      queryParameters: {
        'limit': '50',
        if (before != null) 'before': '$before',
        if (after != null) 'after': '$after',
        if (after != null && _revisions[channel] != null)
          'since': '${_revisions[channel]}',
      },
    ).query;
    final page = HistoryPage(
      await _call('${_channel(channel)}/messages?$query'),
    );
    if (before == null && page.revision != null) {
      _revisions[channel] = page.revision!;
    }
    return page;
  }

  Future<SpaceMessage> post(String channel, String text) async {
    if (text.length <= 128 * 1024 &&
        utf8.encode(jsonEncode({'text': text})).length <= 384 * 1024) {
      return SpaceMessage(
        await _call('${_channel(channel)}/messages', {'text': text}),
      );
    }
    final bytes = utf8.encode(text);
    return SpaceMessage(
      await _api.sendParts(
        _server,
        _channel(channel),
        _token,
        Stream.value(bytes),
        bytes.length,
      ),
    );
  }

  Future<SpaceMessage> upload(String channel, String name, Uint8List bytes) =>
      uploadStream(channel, name, Stream.value(bytes), bytes.length);

  Future<SpaceMessage> uploadStream(
    String channel,
    String name,
    Stream<List<int>> input,
    int length, {
    bool Function()? active,
    void Function(int)? progress,
  }) async => SpaceMessage(
    await _api.sendParts(
      _server,
      _channel(channel),
      _token,
      input,
      length,
      name: name,
      active: active,
      progress: progress,
    ),
  );

  Stream<List<int>> downloadStream(String channel, SharedFile file) =>
      _api.chatBytes(
        _server,
        '${_channel(channel)}/files/${Uri.encodeComponent(file.id)}',
        _token,
        file.bytes,
      );

  Future<Uint8List> preview(String channel, SharedFile file) => _api.thumbnail(
    _server,
    '${_channel(channel)}/files/${Uri.encodeComponent(file.id)}?preview=1',
    _token,
  );
  Future<Uint8List> download(String channel, SharedFile file) async {
    final out = BytesBuilder(copy: false);
    await for (final data in downloadStream(channel, file)) {
      out.add(data);
    }
    return out.takeBytes();
  }

  Future<RoomSessionData> admit(
    String channel, {
    String? expectedParticipantId,
  }) async => RoomSessionData.fromJson(
    await _call('$_path/voice', {
      'deviceKind': ?localVoiceDevice,
      if (channel != 'default') 'channelId': channel,
      if (expectedParticipantId != null) ...{
        'moved': true,
        'expectedParticipantId': expectedParticipantId,
      },
    }),
  );
}

String spaceError(Object e) =>
    e is ApiException ? e.displayMessage : '操作没有完成，请检查网络后重试。';
