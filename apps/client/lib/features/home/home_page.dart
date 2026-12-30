import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/lobby_controller.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/android_platform.dart';
import '../../platform/platform_bridge.dart';
import '../settings/settings_page.dart';
import '../update/update_dialog.dart';

const _mint = Color(0xFF6CE6C1);
const _subtle = Color(0xFFB0BDD2);

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.controller,
    required this.updateService,
    required this.lobby,
  });
  final VoiceRoomController controller;
  final TuoMengUpdateService updateService;
  final LobbyController lobby;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final _nickname = TextEditingController();
  final _betaCode = TextEditingController();
  String? _loginEndpoint;
  LobbyController get lobby => widget.lobby;
  VoiceRoomController get room => widget.controller;
  bool _loaded = false;
  bool _showingLink = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    lobby.addListener(_onReady);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onReady());
  }

  @override
  void dispose() {
    lobby.removeListener(_onReady);
    WidgetsBinding.instance.removeObserver(this);
    _nickname.dispose();
    _betaCode.dispose();
    super.dispose();
  }

  void _onReady() {
    if (!mounted || !room.initialized || lobby.busy) return;
    if (_loginEndpoint != lobby.endpoint || lobby.savedName != null) {
      _loginEndpoint = lobby.endpoint;
      _betaCode.clear();
    }
    if (!_loaded) {
      _loaded = true;
      _nickname.text = room.settings.nickname;
      _consumeLink();
    }
  }

  Future<void> _loginWithNickname() =>
      lobby.tryLocal(_nickname.text, betaCode: _betaCode.text);

  Future<void> _pasteBetaCode() async {
    final endpoint = lobby.endpoint;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (mounted &&
        lobby.endpoint == endpoint &&
        !lobby.busy &&
        lobby.savedName == null &&
        data?.text != null) {
      _betaCode.text = data!.text!.trim();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _consumeLink();
  }

  Future<void> _consumeLink() async {
    final bridge = room.bridge;
    if (bridge is! AndroidPlatformBridge || lobby.busy || _showingLink) return;
    final link = await bridge.consumePendingDeepLink();
    if (link != null && mounted && !lobby.busy) await _invite(link);
  }

  void message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<bool> _confirm(String title, String description, String action) async {
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: Text(description),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _invite(String raw) async {
    final invite = InviteLinkParser.parse(raw);
    if (invite == null) return message('请检查邀请码或邀请链接');
    if (lobby.signedIn) {
      final ok = await _confirm('接受邀请？', invite.inviteCode, '加入');
      if (ok && mounted) await lobby.join(raw);
      return;
    }
    final host = invite.serverUrl;
    if (host == null && !lobby.ready) return message('首次使用请粘贴好友分享的完整邀请链接');
    if (host != null && !lobby.acceptsHost(host)) {
      if (lobby.fixedService) return message('邀请来自其他服务，请向好友确认');
      _showingLink = true;
      final ok = await _confirm('使用好友的服务？', '将连接到 $host。只接受可信好友的邀请。', '确认连接');
      _showingLink = false;
      if (ok && mounted) {
        await lobby.selectService(host, code: invite.inviteCode);
      }
    } else {
      setState(() => lobby.pendingCode = invite.inviteCode);
    }
  }

  Future<void> _form(
    String action,
    String label,
    String key, {
    String initial = '',
    String? hint,
    bool secret = false,
    bool paste = false,
    required Future<void> Function(String value, String password) submit,
  }) async {
    final values = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EntryDialog(
        action: action,
        label: label,
        fieldKey: key,
        initial: initial,
        hint: hint,
        secret: secret,
        paste: paste,
      ),
    );
    if (values != null && mounted) await submit(values.$1, values.$2);
  }

  Future<void> _join() => _form(
    '加入服务器',
    '邀请码或邀请链接',
    'invite_code_field',
    initial: lobby.pendingCode ?? '',
    paste: true,
    hint: '粘贴好友发来的邀请',
    submit: (v, _) => lobby.join(v),
  );

  Future<void> _create() => _form(
    '创建服务器',
    '服务器名称',
    'room_name_field',
    hint: '例如 周五开黑',
    secret: lobby.requiresSecret,
    submit: lobby.create,
  );

  Future<void> _copy(String text, String title) async {
    await Clipboard.setData(ClipboardData(text: text));
    message('已复制$title');
  }

  Future<void> _spaceAction(Space s, String action) async {
    switch (action) {
      case 'code':
        await _copy(s.invite!, '邀请码');
      case 'link':
        await _copy(lobby.shareLink(s), '邀请链接');
      case 'rotate':
        if (await _confirm('更换邀请码？', '旧邀请将失效，已加入的朋友不受影响。', '更换') && mounted) {
          await lobby.rotate(s);
        }
      case 'leave':
        if (await _confirm('退出「${s.name}」？', '下次加入需要重新获取邀请。', '退出') &&
            mounted) {
          await lobby.leave(s);
        }
    }
  }

  Future<void> _accountAction(String value) async {
    switch (value) {
      case 'rename':
        await _form(
          '修改昵称',
          '你的昵称',
          'rename_field',
          initial: lobby.savedName ?? '',
          submit: (name, _) => lobby.rename(name),
        );
      case 'logout':
        if (await _confirm(
              '退出登录？',
              lobby.local ? '退出后无法用同一昵称找回账号。临时离开请直接关闭应用。' : '这台设备将不再记住本次登录。',
              '退出登录',
            ) &&
            mounted) {
          await lobby.logout();
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([room, lobby, widget.updateService]),
      builder: (context, _) {
        final update = widget.updateService.state;
        final username = lobby.savedName ?? '';
        final problem = lobby.error ?? room.errorMessage;
        final showUpdate =
            update.hasAvailableUpdate &&
            update.availableRelease!.buildNumber !=
                room.settings.dismissedUpdateBuild;
        final signed = lobby.signedIn;
        return Scaffold(
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            title: Row(
              children: [
                const Icon(Icons.nightlight_round, color: _mint),
                const SizedBox(width: 9),
                const Text('托梦', style: TextStyle(fontWeight: FontWeight.w800)),
                if (room.bridge.profileId != 'default') ...[
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'Profile: ${room.bridge.profileId}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: _subtle),
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              if (signed)
                IconButton(
                  tooltip: '刷新服务器',
                  icon: const Icon(Icons.refresh),
                  onPressed: lobby.busy ? null : lobby.refresh,
                ),
              IconButton(
                tooltip: '设置与更新',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => SettingsPage(
                      controller: room,
                      updateService: widget.updateService,
                    ),
                  ),
                ),
              ),
              if (signed)
                PopupMenuButton<String>(
                  tooltip: '个人资料',
                  enabled: !lobby.busy,
                  onSelected: _accountAction,
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'rename', child: Text('修改昵称')),
                    PopupMenuItem(value: 'logout', child: Text('退出登录')),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: _avatar(username),
                  ),
                ),
            ],
          ),
          body: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(0, -.85),
                radius: 1.2,
                colors: [Color(0xFF102C36), Color(0xFF0B1120)],
              ),
            ),
            child: SafeArea(
              child: Align(
                alignment: signed ? Alignment.topCenter : Alignment.center,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 24,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: signed ? 680 : 406),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (showUpdate) ...[
                          _UpdateBanner(
                            versionLabel:
                                'v${update.availableRelease!.version}',
                            onOpenDialog: () => showDialog<void>(
                              context: context,
                              builder: (_) => UpdateDialog(
                                roomController: room,
                                updateService: widget.updateService,
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (room.micPermission ==
                            MicPermissionState.permanentlyDenied)
                          _PermissionAlertBanner(
                            onOpenSettings: room.openSystemAppSettings,
                          ),
                        if (problem != null || lobby.warning != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 16),
                            child: Text(
                              problem ?? lobby.warning!,
                              style: const TextStyle(color: Color(0xFFFDA4AF)),
                            ),
                          ),
                        if (lobby.busy && !lobby.waiting)
                          const LinearProgressIndicator(minHeight: 2),
                        if (signed) ..._dashboard(username) else ..._login(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  CircleAvatar _avatar(String text) => CircleAvatar(
    radius: 17,
    backgroundColor: _mint,
    foregroundColor: const Color(0xFF06221E),
    child: Text(
      text.isEmpty ? '梦' : text.characters.first,
      style: const TextStyle(fontWeight: FontWeight.bold),
    ),
  );

  List<Widget> _login() {
    final saved = lobby.savedName;
    return [
      const SizedBox(height: 12),
      const _Wave(),
      const SizedBox(height: 16),
      const Text(
        'DreamLink',
        textAlign: TextAlign.center,
        style: TextStyle(
          color: _mint,
          fontSize: 15,
          letterSpacing: 2,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        saved == null ? '登录托梦' : '欢迎回来',
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 24),
      if (lobby.pendingCode != null)
        const Text('已收到邀请，登录后即可加入。', textAlign: TextAlign.center),
      if (lobby.waiting) ...[
        const Text('请在浏览器中完成授权，随后回到托梦。', textAlign: TextAlign.center),
        TextButton(onPressed: lobby.cancelLogin, child: const Text('取消登录')),
      ] else if (!lobby.ready) ...[
        if (!lobby.busy && room.initialized)
          if (lobby.endpoint.isEmpty && !lobby.fixedService)
            const Text('首次使用，请导入好友分享的完整邀请链接。', textAlign: TextAlign.center)
          else
            OutlinedButton.icon(
              onPressed: lobby.start,
              icon: const Icon(Icons.refresh),
              label: const Text('重新连接'),
            ),
      ] else if (saved != null) ...[
        FilledButton.icon(
          key: const Key('resume_login'),
          onPressed: lobby.busy ? null : lobby.refresh,
          icon: _avatar(saved),
          label: Text('以 $saved 的身份进入', overflow: TextOverflow.ellipsis),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
        ),
        TextButton(
          onPressed: lobby.busy ? null : () => _accountAction('logout'),
          child: const Text('退出此账号'),
        ),
      ] else ...[
        if (lobby.local) ...[
          TextField(
            key: const Key('nickname_field'),
            controller: _nickname,
            maxLength: 24,
            textInputAction: lobby.beta
                ? TextInputAction.next
                : TextInputAction.done,
            onSubmitted: lobby.beta ? null : (_) => _loginWithNickname(),
            decoration: const InputDecoration(
              labelText: '昵称',
              hintText: '朋友怎么称呼你？',
              counterText: '',
              prefixIcon: Icon(Icons.person_outline),
            ),
          ),
          const SizedBox(height: 12),
          if (lobby.beta) ...[
            TextField(
              key: const Key('beta_code_field'),
              controller: _betaCode,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _loginWithNickname(),
              decoration: InputDecoration(
                labelText: '内测码',
                hintText: '粘贴服主发来的内测码',
                prefixIcon: const Icon(Icons.lock_outline),
                suffixIcon: IconButton(
                  tooltip: '粘贴内测码',
                  icon: const Icon(Icons.content_paste),
                  onPressed: lobby.busy ? null : _pasteBetaCode,
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
          FilledButton(
            key: const Key('local_login'),
            onPressed: lobby.busy ? null : _loginWithNickname,
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(50),
            ),
            child: const Text('进入托梦'),
          ),
          const SizedBox(height: 12),
          Text(
            lobby.beta
                ? '首次登录需要内测码，30 天内可在本机点头像进入。'
                : '本地试用 · 昵称仅供显示，登录在这台设备保留 30 天',
            style: const TextStyle(fontSize: 12, color: _subtle),
            textAlign: TextAlign.center,
          ),
        ],
        for (final provider in ['qq', 'wechat'])
          if (lobby.providers.contains(provider))
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: FilledButton.icon(
                key: Key('login_$provider'),
                onPressed: lobby.busy ? null : () => lobby.authorize(provider),
                style: FilledButton.styleFrom(
                  backgroundColor: provider == 'qq'
                      ? const Color(0xFF1767BF)
                      : const Color(0xFF087B50),
                  foregroundColor: Colors.white,
                  minimumSize: const Size.fromHeight(52),
                ),
                icon: Icon(
                  provider == 'qq' ? Icons.open_in_new : Icons.qr_code_scanner,
                ),
                label: Text(provider == 'qq' ? '使用 QQ 登录' : '微信扫码登录'),
              ),
            ),
        if (!lobby.local && lobby.providers.isEmpty)
          const Text('服主还没有启用登录方式，请联系服主。', textAlign: TextAlign.center),
      ],
      if (!lobby.waiting && !lobby.fixedService) ...[
        const SizedBox(height: 14),
        TextButton.icon(
          icon: const Icon(Icons.link),
          onPressed: lobby.busy
              ? null
              : () => _form(
                  '导入邀请',
                  '邀请链接',
                  'initial_invite',
                  paste: true,
                  submit: (v, _) => _invite(v),
                ),
          label: const Text('使用好友邀请'),
        ),
        if (!lobby.ready && !lobby.busy)
          TextButton(
            onPressed: () => _form(
              '连接自建服务',
              '自建服务地址',
              'custom_endpoint',
              submit: (v, _) => lobby.selectService(v),
            ),
            child: const Text('高级 · 自建服务'),
          ),
      ],
    ];
  }

  List<Widget> _dashboard(String username) {
    final busy = lobby.busy || room.isBusy;
    return [
      const SizedBox(height: 14),
      Text(
        username,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: _mint, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 6),
      const Text(
        '我的服务器',
        style: TextStyle(fontWeight: FontWeight.w800, fontSize: 28),
      ),
      const SizedBox(height: 22),
      Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              key: const Key('create_room_button'),
              onPressed: busy ? null : _create,
              icon: const Icon(Icons.add_circle_outline, size: 18),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 50),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              label: const Text('创建服务器'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: OutlinedButton.icon(
              key: const Key('join_room_button'),
              onPressed: busy ? null : _join,
              icon: const Icon(Icons.login_rounded, size: 18),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 50),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              label: const Text('加入服务器'),
            ),
          ),
        ],
      ),
      if (lobby.pendingCode != null)
        ListTile(
          leading: const Icon(Icons.mail_outline),
          title: const Text('你有一份待确认的邀请'),
          trailing: const Icon(Icons.chevron_right),
          onTap: busy ? null : _join,
        ),
      const SizedBox(height: 22),
      if (lobby.spaces.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Column(
            children: [
              Icon(Icons.headphones_rounded, size: 48, color: _mint),
              SizedBox(height: 12),
              Text(
                '还没有加入服务器',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
              ),
              SizedBox(height: 8),
              Text('创建一个小队，或粘贴朋友发来的邀请。', style: TextStyle(color: _subtle)),
            ],
          ),
        ),
      for (final s in lobby.spaces)
        Card(
          key: ValueKey(s.id),
          margin: const EdgeInsets.only(bottom: 14),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  children: [
                    _avatar(s.name),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.name,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 17,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            '${s.members} 位成员${s.owner ? ' · 我创建的' : ''}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: _subtle,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '服务器管理',
                      enabled: !busy,
                      onSelected: (v) => _spaceAction(s, v),
                      itemBuilder: (_) => [
                        if (s.owner) ...const [
                          PopupMenuItem(value: 'code', child: Text('复制邀请码')),
                          PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
                          PopupMenuItem(value: 'rotate', child: Text('更换邀请码')),
                        ] else
                          const PopupMenuItem(
                            value: 'leave',
                            child: Text('退出服务器'),
                          ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    if (s.owner) ...[
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: busy
                              ? null
                              : () => _spaceAction(s, 'code'),
                          icon: const Icon(Icons.person_add_alt, size: 17),
                          label: const Text('邀请好友'),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                    ],
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: busy ? null : () => lobby.voice(s),
                        icon: const Icon(Icons.graphic_eq, size: 18),
                        label: const Text('加入语音'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
    ];
  }
}

class _Wave extends StatelessWidget {
  const _Wave();
  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      for (final double h in <double>[
        6,
        13,
        23,
        11,
        29,
        44,
        21,
        14,
        35,
        54,
        33,
        18,
        9,
        21,
        12,
        6,
      ])
        Container(
          width: 4,
          height: h,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(
            color: Color.lerp(_mint, const Color(0xFF86B6FF), h / 54),
            borderRadius: BorderRadius.circular(4),
          ),
        ),
    ],
  );
}

class _EntryDialog extends StatefulWidget {
  const _EntryDialog({
    required this.action,
    required this.label,
    required this.fieldKey,
    required this.initial,
    required this.secret,
    required this.paste,
    this.hint,
  });
  final String action, label, fieldKey, initial;
  final String? hint;
  final bool secret, paste;
  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  late final _value = TextEditingController(text: widget.initial);
  final _secret = TextEditingController();
  bool _missing = false;
  @override
  void dispose() {
    _value.dispose();
    _secret.dispose();
    super.dispose();
  }

  void _submit() {
    if (_value.text.trim().isEmpty) {
      setState(() => _missing = true);
      return;
    }
    Navigator.pop(context, (_value.text.trim(), _secret.text));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.action),
    scrollable: true,
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: Key(widget.fieldKey),
            controller: _value,
            autofocus: true,
            onSubmitted: widget.secret ? null : (_) => _submit(),
            decoration: InputDecoration(
              labelText: widget.label,
              hintText: widget.hint,
              errorText: _missing ? '请填写${widget.label}' : null,
              suffixIcon: widget.paste
                  ? IconButton(
                      tooltip: '粘贴',
                      icon: const Icon(Icons.content_paste),
                      onPressed: () async {
                        final data = await Clipboard.getData(
                          Clipboard.kTextPlain,
                        );
                        if (mounted && data?.text != null) {
                          _value.text = data!.text!.trim();
                        }
                      },
                    )
                  : null,
            ),
          ),
          if (widget.secret) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _secret,
              obscureText: true,
              onSubmitted: (_) => _submit(),
              decoration: const InputDecoration(labelText: '创建口令'),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('confirm_entry'),
        onPressed: _submit,
        child: const Text('确定'),
      ),
    ],
  );
}

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({required this.versionLabel, required this.onOpenDialog});

  final String versionLabel;
  final VoidCallback onOpenDialog;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF10B981).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFF34D399).withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.system_update_alt, color: Color(0xFF34D399)),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '发现可升级的新版本 $versionLabel（已通过 Ed25519 验签）',
              style: const TextStyle(fontSize: 13),
            ),
          ),
          TextButton(onPressed: onOpenDialog, child: const Text('查看详情')),
        ],
      ),
    );
  }
}

class _PermissionAlertBanner extends StatelessWidget {
  const _PermissionAlertBanner({required this.onOpenSettings});

  final Future<bool> Function() onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFFF59E0B).withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.mic_off, color: Color(0xFFFBBF24)),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              '麦克风权限被系统永久拒绝，无法正常语音通话。',
              style: TextStyle(fontSize: 13),
            ),
          ),
          TextButton(onPressed: onOpenSettings, child: const Text('去系统设置')),
        ],
      ),
    );
  }
}
