import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/lobby_controller.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../../core/update_service.dart';
import '../../platform/android_platform.dart';
import '../../platform/platform_bridge.dart';
import '../desktop_frame.dart';
import '../dream_ui.dart';
import '../room/space_panel.dart';
import '../settings/settings_page.dart';
import '../update/update_dialog.dart';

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
  bool _checkingVoice = false;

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
    if (state == AppLifecycleState.resumed) _resume();
  }

  Future<void> _resume() async {
    await _consumeLink();
    if (mounted) await lobby.refreshOnResume();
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
            scrollable: true,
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
      await _serverForm(create: false, initial: raw);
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
    } else if (!lobby.ready && host != null) {
      lobby.pendingCode = invite.inviteCode;
      await lobby.retryConnection();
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
    bool private = false,
    required Future<void> Function(String value, String password) submit,
  }) async {
    final values = await showDialog<(String, String, String)>(
      context: context,
      builder: (_) => _EntryDialog(
        action: action,
        label: label,
        fieldKey: key,
        initial: initial,
        hint: hint,
        secret: secret,
        paste: paste,
        private: private,
      ),
    );
    if (values != null && mounted) await submit(values.$1, values.$2);
  }

  Future<void> _join() => _serverForm(create: false);
  Future<void> _create() => _serverForm(create: true);

  Future<void> _serverForm({required bool create, String? initial}) async {
    final values = await showDialog<(String, String, String)>(
      context: context,
      builder: (_) => _EntryDialog(
        action: create ? '创建服务器' : '加入服务器',
        label: create ? '服务器名称' : '加入 ID 或邀请链接',
        fieldKey: create ? 'room_name_field' : 'invite_code_field',
        initial: create ? '' : (initial ?? lobby.pendingCode ?? ''),
        paste: !create,
        hint: create ? '例如 周五开黑' : '粘贴 TS 开头的 ID 或好友邀请',
        secret: create && lobby.requiresSecret,
        serverPassword: true,
      ),
    );
    if (values == null || !mounted) return;
    if (create) {
      await lobby.create(values.$1, values.$2, password: values.$3);
    } else {
      await lobby.join(values.$1, password: values.$3);
    }
  }

  Future<void> _talk(Space space) async {
    if (_checkingVoice || lobby.busy || room.isBusy) return;
    setState(() => _checkingVoice = true);
    final client = lobby.access(space);
    final generation = room.callGeneration;
    try {
      final detail = await client.detail();
      final channel = detail.channels.where((c) => c.isDefault && !c.isText).firstOrNull;
      if (!mounted || generation != room.callGeneration || !lobby.signedIn) return;
      if (channel == null || !channel.allowed) {
        message('默认语音频道暂不可进，请在频道列表选择其他频道。');
        await showSpacePanel(context, lobby, space);
        return;
      }
      if (!channel.unlocked && !await authorizeVoiceChannel(context, client, channel)) return;
      if (!mounted || generation != room.callGeneration || !lobby.signedIn) return;
      await lobby.voice(space, channel: channel.id);
    } catch (e) {
      if (mounted) message(spaceError(e));
    } finally {
      if (mounted) setState(() => _checkingVoice = false);
    }
  }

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
      case 'delete':
        if (s.owner && await confirmDeleteSpace(context, lobby.access(s)) && mounted) {
          await lobby.refresh();
        }
      case 'leave':
        if (await _confirm('退出「${s.name}」？', '下次加入需要重新获取邀请。', '退出') &&
            mounted) {
          await lobby.leave(s);
        }
    }
  }

  Future<void> _existingAccount() => _form(
    '登录已有账号',
    '账号恢复码',
    'recovery_code',
    hint: '输入 DLR 开头的恢复码',
    private: true,
    paste: true,
    submit: (code, _) => lobby.recover(code, confirm: (preview) async {
      if (!mounted) return false;
      final first = preview.firstSpace;
      return _confirm(
        '切换到这个账号？',
        '${preview.nickname} · 尾号 ${preview.suffix}\n'
        '已加入 ${preview.spaceCount} 个服务器${first == null ? '' : '，包括「$first」'}。\n\n'
        '当前账号会留在本机，可点头像切回。两个账号的小队不会合并。',
        '确认切换',
      );
    }),
  );

  Widget _existingLoginButton() => TextButton.icon(
    key: const Key('recover_login'),
    icon: const Icon(Icons.key_rounded, size: 17),
    onPressed: lobby.busy ? null : _existingAccount,
    label: const Text('登录已有账号'),
  );

  Future<void> _accountAction(String value) async {
    if (value.startsWith('back:')) {
      await lobby.switchBack(int.parse(value.substring(5)));
      return;
    }
    switch (value) {
      case 'existing':
        await _existingAccount();
      case 'recovery':
        if (!await _confirm(
              '生成新的账号恢复码？',
              '在自己的另一台设备上选“登录已有账号”，输入这里生成的恢复码。它可以反复登录，请严格保密。生成新码后，旧码立即失效，已登录设备不受影响。',
              '生成恢复码',
            ) || !mounted) {
          return;
        }
        final code = await lobby.rotateRecovery();
        if (!mounted || code == null) return;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('请私下保存恢复码'),
            scrollable: true,
            content: SizedBox(
              width: 350,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (lobby.accountSuffix != null) Text('账号尾号 ${lobby.accountSuffix}'),
                  const Text('仅显示这一次，可以反复使用。拿到它的人就能登录你的账号。请私下保存，千万别当成邀请码发给朋友。'),
                  const SizedBox(height: 20),
                  SelectableText(
                    code,
                    style: const TextStyle(color: dreamMint, fontSize: 18, fontFamily: 'monospace'),
                  ),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('我已保存'),
              ),
            ],
          ),
        );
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
              lobby.deviceLogin
                  ? '只会移除这个账号在本机的登录。为免丢失账号，请先私下保存恢复码。登录其他账号可直接选“登录已有账号”，不用退出。'
                  : lobby.local ? '退出后无法用同一昵称找回账号。临时离开请直接关闭应用。' : '这台设备将不再记住本次登录。',
              '退出登录',
            ) &&
            mounted) {
          await lobby.logout();
        }
    }
  }

  Future<void> _settings() async {
    final controller = room;
    controller.showAudioSettings(true);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            SettingsPage(controller: room, updateService: widget.updateService),
      ),
    );
    controller.showAudioSettings(false);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([room, lobby, widget.updateService]),
      builder: (context, _) => Scaffold(
        backgroundColor: nightBase,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (_, bounds) =>
                lobby.signedIn ? _dashboard(bounds.maxWidth) : _welcome(bounds),
          ),
        ),
      ),
    );
  }

  List<Widget> _notices() {
    final update = widget.updateService.state;
    final problem = lobby.error ?? room.errorMessage ?? lobby.warning;
    final notice = room.statusMessage;
    return [
      if (notice != null && problem == null && lobby.signedIn)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Material(
            color: const Color(0xFF17363F),
            borderRadius: BorderRadius.circular(12),
            child: ListTile(
              leading: const Icon(Icons.info_outline_rounded, color: dreamMint),
              title: Text(notice, style: const TextStyle(color: moonlight, fontSize: 14)),
              trailing: IconButton(
                onPressed: room.clearMessages,
                icon: const Icon(Icons.close_rounded, size: 18),
                tooltip: '知道了',
              ),
            ),
          ),
        ),
      if (update.hasAvailableUpdate &&
          update.availableRelease!.buildNumber !=
              room.settings.dismissedUpdateBuild) ...[
        _UpdateBanner(
          versionLabel: 'v${update.availableRelease!.version}',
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
      if (room.micPermission == MicPermissionState.permanentlyDenied)
        _PermissionAlertBanner(onOpenSettings: room.openSystemAppSettings),
      if (problem != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 17,
                  color: dreamCoral,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  problem,
                  style: const TextStyle(
                    color: dreamCoral,
                    height: 1.5,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
      if (lobby.busy && !lobby.waiting && !lobby.confirmingLogin)
        const Padding(
          padding: EdgeInsets.only(bottom: 10),
          child: LinearProgressIndicator(minHeight: 2, color: dreamMint),
        ),
    ];
  }

  Widget _brand({required bool compact}) {
    if (context.findAncestorWidgetOfExactType<DesktopFrame>() != null) {
      return lobby.signedIn
          ? const Text(
              '小队大厅',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: moonlight,
              ),
            )
          : const SizedBox.shrink();
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SoundGlyph(size: compact ? 21 : 27),
        const SizedBox(width: 10),
        Text(
          '托梦',
          style: TextStyle(
            color: moonlight,
            fontSize: compact ? 18 : 24,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.2,
          ),
        ),
        if (!compact) ...[
          const SizedBox(width: 12),
          const Text(
            'DreamLink',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w500,
              color: Color(0xFFDBE4FF),
              letterSpacing: 1.1,
            ),
          ),
        ],
      ],
    );
  }

  Widget _topActions({bool signed = false}) {
    final name = lobby.savedName ?? '';
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (room.bridge.profileId != 'default')
          Flexible(
            child: Text(
              'Profile: ${room.bridge.profileId}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: starlight),
            ),
          ),
        if (signed)
          IconButton(
            tooltip: '刷新服务器',
            onPressed: lobby.busy ? null : lobby.refresh,
            icon: const Icon(Icons.refresh_rounded, size: 21, color: starlight),
          ),
        IconButton(
          tooltip: '设置与更新',
          onPressed: _settings,
          icon: const Icon(Icons.settings_outlined, size: 21, color: moonlight),
        ),
        if (signed)
          PopupMenuButton<String>(
            tooltip: '个人资料',
            enabled: !lobby.busy,
            onSelected: _accountAction,
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'rename', child: Text('修改昵称')),
              if (lobby.deviceLogin) ...[
                const PopupMenuItem(value: 'recovery', child: Text('账号恢复码')),
                const PopupMenuItem(value: 'existing', child: Text('登录已有账号')),
                for (final (i, name) in lobby.savedAccounts.indexed)
                  PopupMenuItem(
                    value: 'back:$i',
                    child: Text('切回 $name', maxLines: 2, overflow: TextOverflow.ellipsis),
                  ),
              ],
              const PopupMenuItem(value: 'logout', child: Text('退出登录')),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              child: DreamAvatar(name, size: 33),
            ),
          ),
      ],
    );
  }

  Widget _welcome(BoxConstraints bounds) {
    final wide = bounds.maxWidth >= 740;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compact = bounds.maxHeight < 505;
    final panoramaHeight = keyboard || compact
        ? 60.0
        : (bounds.maxHeight * .31).clamp(172.0, 276.0);
    final inset = wide ? 34.0 : 22.0;
    final artwork = Stack(
      fit: StackFit.expand,
      children: [
        if (wide || (!keyboard && !compact)) const NightScene(),
        Positioned(
          left: inset,
          right: wide ? inset : 12,
          top: wide ? 30 : 6,
          child: Row(
            children: [
              _brand(compact: !wide),
              if (!wide)
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: _topActions(),
                  ),
                ),
            ],
          ),
        ),
        if (wide && !compact)
          Positioned(
            left: inset,
            bottom: 37,
            right: inset,
            child: const FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: Text(
                '今晚，一起开麦。',
                style: TextStyle(
                  fontSize: 31,
                  letterSpacing: 1.8,
                  fontWeight: FontWeight.w700,
                  color: moonlight,
                ),
              ),
            ),
          ),
      ],
    );
    final form = Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: _login(),
        ),
      ),
    );
    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(flex: 49, child: artwork),
          Expanded(
            flex: 51,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 16, 0),
                  child: _topActions(),
                ),
                Expanded(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: EdgeInsets.fromLTRB(
                        bounds.maxWidth < 890 ? 30 : 46,
                        14,
                        bounds.maxWidth < 890 ? 30 : 46,
                        compact ? 16 : 54,
                      ),
                      child: form,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    return SingleChildScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: panoramaHeight, child: artwork),
          Padding(
            padding: EdgeInsets.fromLTRB(inset, compact ? 14 : 22, inset, 30),
            child: form,
          ),
        ],
      ),
    );
  }

  List<Widget> _login() {
    final saved = lobby.savedName;
    final waiting = lobby.waiting;
    final busy = lobby.busy;
    const heading = TextStyle(
      fontWeight: FontWeight.w800,
      fontSize: 29,
      color: moonlight,
      letterSpacing: .6,
    );
    const label = TextStyle(
      fontSize: 14,
      color: Color(0xFFD4DFF1),
      fontWeight: FontWeight.w600,
    );
    return [
      Row(
        children: [
          Expanded(
            child: Text(
              waiting
                  ? '等待授权'
                  : saved == null
                  ? '登录托梦'
                  : '欢迎回来',
              style: heading,
            ),
          ),
          if (lobby.beta && saved == null) ...[
            const Icon(Icons.circle, size: 7, color: dreamMint),
            const SizedBox(width: 6),
            const Text('内测版', style: TextStyle(color: dreamMint, fontSize: 12)),
          ],
        ],
      ),
      const SizedBox(height: 24),
      ..._notices(),
      if (lobby.pendingCode != null)
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: Text('已收到邀请，登录后即可加入。', style: TextStyle(color: dreamMint)),
        ),
      if (waiting) ...[
        const LinearProgressIndicator(minHeight: 2, color: dreamMint),
        const SizedBox(height: 20),
        const Text('请在浏览器中完成授权，随后回到托梦。', style: TextStyle(color: starlight)),
        TextButton(onPressed: lobby.cancelLogin, child: const Text('取消登录')),
      ] else if (!lobby.ready) ...[
        if (busy || !room.initialized)
          const Text('正在连接托梦…', style: TextStyle(color: starlight))
        else if (lobby.endpoint.isEmpty && !lobby.fixedService)
          const Text('还没有连接服务。请粘贴好友发来的完整邀请链接，或安装官方最新版。', style: TextStyle(color: starlight))
        else
          OutlinedButton.icon(
            onPressed: lobby.retryConnection,
            icon: const Icon(Icons.refresh),
            label: const Text('重新连接'),
          ),
      ] else if (saved != null) ...[
        FilledButton(
          key: const Key('resume_login'),
          onPressed: busy ? null : lobby.refresh,
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF192E38),
            foregroundColor: dreamMint,
            side: const BorderSide(color: Color(0xFF326158)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(17),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 20),
          ),
          child: Row(
            children: [
              DreamAvatar(saved, size: 50),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      saved,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 18,
                        color: moonlight,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      lobby.accountSuffix == null
                          ? '点击头像进入'
                          : '尾号 ${lobby.accountSuffix} · 点击进入',
                      style: const TextStyle(fontSize: 13, color: dreamMint),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.arrow_forward_rounded),
            ],
          ),
        ),
        const SizedBox(height: 16),
        if (lobby.deviceLogin) ...[
          _existingLoginButton(),
          for (final (i, name) in lobby.savedAccounts.indexed)
            TextButton(
              onPressed: busy ? null : () => lobby.switchBack(i),
              child: Text('切回 $name', maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
        ],
        TextButton(
          onPressed: busy ? null : () => _accountAction('logout'),
          child: const Text('退出此账号', style: TextStyle(color: starlight)),
        ),
      ] else ...[
        if (lobby.local) ...[
          if (lobby.deviceLogin) ...[
            _existingLoginButton(),
            const SizedBox(height: 10),
            const Divider(color: nightLine),
            const SizedBox(height: 12),
          ],
          const Text('昵称', style: label),
          const SizedBox(height: 8),
          TextField(
            key: const Key('nickname_field'),
            controller: _nickname,
            maxLength: 24,
            textInputAction: lobby.beta
                ? TextInputAction.next
                : TextInputAction.done,
            onSubmitted: lobby.beta ? null : (_) => _loginWithNickname(),
            decoration: const InputDecoration(
              hintText: '朋友怎么称呼你？',
              counterText: '',
              prefixIcon: Icon(Icons.person_outline_rounded, size: 21),
            ),
          ),
          if (lobby.beta) ...[
            const SizedBox(height: 18),
            const Text('内测码', style: label),
            const SizedBox(height: 8),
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
                hintText: '粘贴服主发来的内测码',
                prefixIcon: const Icon(Icons.lock_outline_rounded, size: 20),
                suffixIcon: IconButton(
                  tooltip: '粘贴内测码',
                  icon: const Icon(Icons.content_paste_rounded, size: 19),
                  onPressed: busy ? null : _pasteBetaCode,
                ),
              ),
            ),
          ],
          const SizedBox(height: 24),
          FilledButton(
            key: const Key('local_login'),
            onPressed: busy ? null : _loginWithNickname,
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(13),
              ),
              foregroundColor: const Color(0xFF082B2C),
              backgroundColor: dreamMint,
            ),
            child: const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '创建新账号',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
                ),
                SizedBox(width: 10),
                Icon(Icons.arrow_forward_rounded, size: 19),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.verified_user_outlined,
                size: 15,
                color: starlight,
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  lobby.deviceLogin
                      ? '同名也会创建新账号。要同步原来的小队和身份，请选“登录已有账号”。'
                      : lobby.beta
                      ? '本机保留登录 30 天，下次点头像即可进入。'
                      : '本地试用 · 登录在这台设备保留 30 天',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.5,
                    color: starlight,
                  ),
                ),
              ),
            ],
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

  Widget _dashboard(double width) {
    final wide = width >= 760;
    final busy = lobby.busy || room.isBusy || _checkingVoice;
    final name = lobby.savedName ?? '';
    final inset = wide ? 36.0 : 16.0;
    final spaces = lobby.spaces;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1160),
        child: Column(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(inset, 9, inset - 6, 10),
              child: Row(
                children: [
                  _brand(compact: !wide),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _topActions(signed: true),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(inset, wide ? 14 : 4, inset, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ..._notices(),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(20),
                      child: Stack(
                        children: [
                          const Positioned.fill(
                            child: NightScene(banner: true),
                          ),
                          if (!wide)
                            const Positioned.fill(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Color(0x960B1120),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          Padding(
                            padding: EdgeInsets.all(wide ? 22 : 18),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                FractionallySizedBox(
                                  widthFactor: wide ? .62 : .86,
                                  child: Text(
                                    '你好，$name',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: moonlight,
                                      fontWeight: FontWeight.w800,
                                      fontSize: wide ? 27 : 22,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  lobby.accountSuffix != null
                                      ? '账号尾号 ${lobby.accountSuffix}'
                                      : wide ? '建个小队，或者用朋友的邀请加入。' : '今天和谁一起开麦？',
                                  style: const TextStyle(
                                    color: Color(0xFFCFD9F0),
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  children: [
                                    FilledButton.icon(
                                      key: const Key('create_room_button'),
                                      onPressed: busy ? null : _create,
                                      icon: const Icon(
                                        Icons.add_rounded,
                                        size: 19,
                                      ),
                                      style: FilledButton.styleFrom(
                                        backgroundColor: dreamMint,
                                        foregroundColor: const Color(
                                          0xFF093333,
                                        ),
                                        minimumSize: const Size(0, 44),
                                        padding: EdgeInsets.symmetric(
                                          horizontal: wide ? 19 : 11,
                                        ),
                                      ),
                                      label: const Text('创建服务器'),
                                    ),
                                    FilledButton.icon(
                                      key: const Key('join_room_button'),
                                      onPressed: busy ? null : _join,
                                      icon: const Icon(
                                        Icons.login_rounded,
                                        size: 18,
                                      ),
                                      style: FilledButton.styleFrom(
                                        backgroundColor: const Color(
                                          0xFF273A59,
                                        ),
                                        foregroundColor: moonlight,
                                        minimumSize: const Size(0, 44),
                                        padding: EdgeInsets.symmetric(
                                          horizontal: wide ? 19 : 11,
                                        ),
                                      ),
                                      label: const Text('加入服务器'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (lobby.pendingCode != null)
                      ListTile(
                        leading: const Icon(Icons.mail_outline),
                        title: const Text('你有一份待确认的邀请'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: busy ? null : _join,
                      ),
                    const SizedBox(height: 28),
                    Row(
                      children: [
                        const Text(
                          '我的服务器',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 20,
                            color: moonlight,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          '${spaces.length}',
                          style: const TextStyle(
                            color: starlight,
                            fontWeight: FontWeight.w600,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (spaces.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 22),
                        child: Column(
                          children: [
                            const Icon(
                              Icons.headphones_rounded,
                              size: 42,
                              color: dreamLilac,
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              '还没有加入服务器',
                              style: TextStyle(
                                fontSize: 17,
                                color: moonlight,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              lobby.deviceLogin
                                  ? '其他设备上有小队？核对账号尾号，或用那台设备上的恢复码登录。'
                                  : '加入后，小队会一直保留在这里。',
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: starlight),
                            ),
                            if (lobby.deviceLogin) _existingLoginButton(),
                          ],
                        ),
                      )
                    else
                      Material(
                        color: nightPanel,
                        shape: RoundedRectangleBorder(
                          side: const BorderSide(color: nightLine),
                          borderRadius: BorderRadius.circular(18),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          children: [
                            for (final s in spaces) ...[
                              if (s != spaces.first)
                                const Divider(
                                  height: 1,
                                  indent: 18,
                                  endIndent: 18,
                                  color: nightLine,
                                ),
                              _space(s, wide, busy),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _space(Space s, bool wide, bool busy) {
    void open() => showSpacePanel(context, lobby, s);
    final channels = OutlinedButton.icon(
      onPressed: busy ? null : open,
      icon: const Icon(Icons.tag_rounded, size: 17),
      label: const Text('频道'),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        foregroundColor: dreamLilac,
        minimumSize: const Size(0,42),
      ),
    );
    final details = Row(
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(30),
          onTap: busy ? null : open,
          child: DreamAvatar(s.name, size: wide ? 49 : 42),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                onTap: busy ? null : open,
                child: Row(children: [
                  if (s.locked) const Padding(
                    padding: EdgeInsets.only(right: 5),
                    child: Tooltip(message: '加入需密码',child: Icon(Icons.lock_rounded,size: 16,color: dreamLilac)),
                  ),
                  Flexible(child: Text(
                    s.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 17, color: moonlight, fontWeight: FontWeight.w700),
                  )),
                ]),
              ),
              const SizedBox(height: 4),
              Text(
                '${s.members} 位成员 · 累计 ${s.totalMembers} 人${s.owner ? ' · 房主' : s.admin ? ' · 管理员' : ''}',
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: starlight),
              ),
              if (wide && s.invite != null) _joinId(s, busy),
            ],
          ),
        ),
      ],
    );
    final menu = PopupMenuButton<String>(
      tooltip: '服务器管理',
      enabled: !busy,
      onSelected: (v) => _spaceAction(s, v),
      icon: const Icon(Icons.more_horiz_rounded, color: starlight),
      itemBuilder: (_) => [
        if (s.invite != null) ...const [
          PopupMenuItem(value: 'code', child: Text('复制加入 ID')),
          PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
        ],
        if (s.owner) ...[
          const PopupMenuItem(value: 'rotate', child: Text('更换邀请码')),
          const PopupMenuItem(value: 'delete', child: Text('删除服务器',style:TextStyle(color:dreamCoral))),
        ] else
          const PopupMenuItem(value: 'leave', child: Text('退出服务器')),
      ],
    );
    final invite = OutlinedButton.icon(
      onPressed: busy ? null : () => _spaceAction(s, 'link'),
      icon: const Icon(Icons.person_add_alt_rounded, size: 17),
      label: const Text('邀请好友'),
      style: OutlinedButton.styleFrom(
        padding: EdgeInsets.symmetric(horizontal: wide ? 16 : 5),
        foregroundColor: moonlight,
        minimumSize: const Size(0, 42),
      ),
    );
    final talk = FilledButton.icon(
      onPressed: busy ? null : () => _talk(s),
      icon: const SoundGlyph(size: 16),
      label: const Text('加入语音'),
      style: FilledButton.styleFrom(
        backgroundColor: const Color(0xFF163B40),
        foregroundColor: dreamMint,
        minimumSize: const Size(0, 42),
        padding: EdgeInsets.symmetric(horizontal: wide ? 18 : 5),
      ),
    );
    return Padding(
      key: ValueKey(s.id),
      padding: EdgeInsets.fromLTRB(wide ? 22 : 15, 16, wide ? 10 : 15, 16),
      child: wide
          ? Row(
              children: [
                Expanded(child: details),
                channels,
                const SizedBox(width: 10),
                if (s.invite != null) ...[
                  invite,
                  const SizedBox(width: 12),
                ],
                talk,
                const SizedBox(width: 4),
                menu,
              ],
            )
          : Column(
              children: [
                Row(
                  children: [
                    Expanded(child: details),
                    channels,
                    menu,
                  ],
                ),
                if (s.invite != null) Align(
                  alignment: Alignment.centerLeft,
                  child: _joinId(s, busy),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    if (s.invite != null) ...[
                      Expanded(child: invite),
                      const SizedBox(width: 10),
                    ],
                    Expanded(child: talk),
                  ],
                ),
              ],
            ),
    );
  }

  Widget _joinId(Space space, bool busy) => Padding(
    padding: const EdgeInsets.only(top: 7),
    child: Tooltip(
      message: '复制加入 ID',
      child: Material(
        color: const Color(0xFF183A43),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          key: ValueKey('join-id-${space.id}'),
          onTap: busy ? null : () => _copy(space.invite!, '加入 ID'),
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Text('加入 ID', style: TextStyle(color: Color(0xFFB2DED9), fontSize: 12)),
              const SizedBox(width: 9),
              Flexible(child: FittedBox(fit: BoxFit.scaleDown,child: Text(space.invite!,
                style: const TextStyle(fontFeatures:[FontFeature.tabularFigures()], fontWeight: FontWeight.w800, letterSpacing: .7, color: dreamMint, fontSize: 14)))),
              const SizedBox(width: 9),
              const Icon(Icons.copy_rounded, size: 15, color: dreamMint),
            ]),
          ),
        ),
      ),
    ),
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
    this.private = false,
    this.serverPassword = false,
    this.hint,
  });
  final String action, label, fieldKey, initial;
  final String? hint;
  final bool secret, paste, private, serverPassword;
  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  late final _value = TextEditingController(text: widget.initial);
  final _secret = TextEditingController();
  final _password = TextEditingController();
  bool _missing = false;
  @override
  void dispose() {
    _value.dispose();
    _secret.dispose();
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    if (_value.text.trim().isEmpty) {
      setState(() => _missing = true);
      return;
    }
    Navigator.pop(context, (_value.text.trim(), _secret.text, _password.text));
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
            obscureText: widget.private,
            autocorrect: !widget.private,
            enableSuggestions: !widget.private,
            enableIMEPersonalizedLearning: !widget.private,
            controller: _value,
            autofocus: true,
            textInputAction: widget.secret || widget.serverPassword
                ? TextInputAction.next : TextInputAction.done,
            onSubmitted: widget.secret || widget.serverPassword ? null : (_) => _submit(),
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
          if (widget.fieldKey == 'recovery_code') ...[
            const SizedBox(height: 12),
            const Text('在已登录的设备上点头像，选“账号恢复码”。恢复码可反复登录，只能自己使用，请勿分享。'),
          ],
          if (widget.secret) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _secret,
              obscureText: true,
              textInputAction: widget.serverPassword ? TextInputAction.next : TextInputAction.done,
              onSubmitted: widget.serverPassword ? null : (_) => _submit(),
              decoration: const InputDecoration(labelText: '创建口令'),
            ),
          ],
          if (widget.serverPassword) ...[
            const SizedBox(height: 14),
            TextField(
              key: const Key('server_password_field'),
              controller: _password,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              maxLength: 64,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: '服务器密码（选填）',
                hintText: widget.paste ? '未加密的服务器请留空' : '留空即可凭邀请加入',
                counterText: '',
                prefixIcon: const Icon(Icons.lock_outline_rounded),
              ),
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
              '新版本 $versionLabel 可用',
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
            child: Text('请在系统设置中允许托梦使用麦克风。', style: TextStyle(fontSize: 13)),
          ),
          TextButton(onPressed: onOpenSettings, child: const Text('去系统设置')),
        ],
      ),
    );
  }
}
