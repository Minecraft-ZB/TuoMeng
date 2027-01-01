import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/lobby_controller.dart';
import '../../core/diagnostics.dart';
import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../core/space_client.dart';
import '../../core/update_service.dart';
import '../../platform/android_platform.dart';
import '../../platform/windows_platform.dart';
import '../../platform/android_call_back.dart';
import '../../platform/platform_bridge.dart';
import '../desktop_frame.dart';
import '../dream_ui.dart';
import '../room/space_panel.dart';
import '../room/voice_network.dart';
import '../room/voice_dock.dart';
import 'server_rail.dart';
import 'server_order.dart';
import 'profile_editor.dart';
import '../settings/settings_page.dart';
import '../secret_toggle.dart';
import 'entry_dialog.dart';
import '../space_join_id.dart';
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
  bool _loaded = false, _hideBeta = true;
  bool _showingLink = false;
  bool _checkingVoice = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final bridge = room.bridge;
    if (bridge is WindowsPlatformBridge) bridge.shell.invite.addListener(_windowsLink);
    lobby.addListener(_onReady);
    _moveCheck = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_watchCall()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _onReady());
  }

  @override
  void dispose() {
    final bridge = room.bridge;
    if (bridge is WindowsPlatformBridge) bridge.shell.invite.removeListener(_windowsLink);
    _moveCheck?.cancel();
    lobby.removeListener(_onReady);
    WidgetsBinding.instance.removeObserver(this);
    _nickname.dispose();
    _betaCode.dispose();
    super.dispose();
  }

  void _onReady() {
    if (!mounted || !room.initialized || lobby.busy) return;
    final scope = lobby.signedIn ? lobby.accountScope : null;
    if (scope != _signedAccount) {
      // Keep the account suffix visible after switching between saved logins.
      final changedAccount = scope != null && _signedAccount != null;
      _signedAccount = scope;
      final order=_order=ServerOrder(scope??'guest');
      if(scope!=null) {
        unawaited(order.load().then((_){
        if(mounted && identical(order,_order))setState((){});
      }));
      }
      _chats.clear();
      _browsing = !changedAccount && lobby.pendingCode == null ? null : '';
    }
    if (_loginEndpoint != lobby.endpoint || lobby.savedName != null) {
      _loginEndpoint = lobby.endpoint;
      _betaCode.clear();
    }
    if (_loaded) _windowsLink();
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

  void _windowsLink() {
    final bridge = room.bridge;
    if (bridge is WindowsPlatformBridge && bridge.shell.invite.value != null &&
        mounted && _loaded && !lobby.busy && !_showingLink) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_consumeLink());
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  Future<void> _consumeLink() async {
    final bridge = room.bridge;
    if (lobby.busy || _showingLink) return;
    final link = switch (bridge) {
      AndroidPlatformBridge android => await android.consumePendingDeepLink(),
      WindowsPlatformBridge windows => windows.shell.takeLink(),
      _ => null,
    };
    if (link == null || !mounted || lobby.busy) return;
    _showingLink = true;
    try {
      await _invite(link);
    } finally {
      _showingLink = false;
      if (mounted) _windowsLink();
    }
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
      if (Uri.tryParse(host)?.scheme!='https') return message('请向好友索取 HTTPS 邀请链接');
      _showingLink = true;
      final ok = await _confirm('使用好友的服务？', '将连接到 $host。\n\n此服务与当前服务的账号和聊天分开，请核对完整地址。不要在其他服务输入原账号的恢复码和内测码。', '我信任此服务');
      _showingLink = false;
      if (ok && mounted) {
        _betaCode.clear();
        _nickname.clear();
        await lobby.selectService(host, code: invite.inviteCode, confirmed:true);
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
    await showDialog<bool>(
      context: context,
      builder: (_) => EntryDialog(
        submit:(value,secret,_) async {
          if (key == 'custom_endpoint') {
            final url = InviteLinkParser.normalizeServerUrl(value);
            if (url == null || Uri.parse(url).scheme != 'https') return '请填写完整的 HTTPS 服务地址。';
            if (!await _confirm('切换到自建服务？','将连接到 $url。\n\n这个服务由其他人管理，账号和历史也与当前服务分开。请核对完整地址，勿向陌生服务提供原账号恢复码或内测码。','我信任此服务')) return '';
            if (!mounted) return '';
            _betaCode.clear();
            _nickname.clear();
          }
          await submit(value,secret);
          return lobby.error;
        },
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
  }

  Future<void> _join() => _serverForm(create: false);
  Future<void> _create() => _serverForm(create: true);

  Future<void> _serverForm({required bool create, String? initial}) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => EntryDialog(
        submit:(value,secret,password) async {
          if(create) {
            await lobby.create(value, secret, password: password);
          } else {
            await lobby.join(value, password:password);
          }
          return lobby.error;
        },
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
    if (accepted == true && mounted && lobby.error == null && lobby.spaces.isNotEmpty) {
      _browse(lobby.spaces.first);
    }
  }

  Future<void> _talk(Space space) async {
    if (_checkingVoice || lobby.busy || room.isBusy) return;
    setState(() => _checkingVoice = true);
    final client = lobby.access(space);
    final generation = room.callGeneration;
    try {
      final detail = await client.detail();
      final channel = detail.channels
          .where((c) => c.isDefault && !c.isText)
          .firstOrNull;
      if (!mounted || generation != room.callGeneration || !lobby.signedIn) {
        return;
      }
      if (channel == null || !channel.allowed) {
        message('默认语音频道暂不可进，请在频道列表选择其他频道。');
        _browse(space);
        return;
      }
      if (!channel.unlocked &&
          !await authorizeVoiceChannel(context, client, channel)) {
        return;
      }
      if (!mounted || generation != room.callGeneration || !lobby.signedIn) {
        return;
      }
      _browse(space);
      _chats[space.id] = channel.id;
      await _joinVoice(space, channel.id);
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
      case 'appearance':
        if (s.owner) await _editProfile(s);
      case 'code':
        await _copy(s.invite!, '邀请码');
      case 'folder':
        await _group(s);
      case 'link':
        await _copy(lobby.shareLink(s), '邀请链接');
      case 'rotate':
        if (await _confirm('更换邀请码？', '旧邀请将失效，已加入的朋友不受影响。', '更换') && mounted) {
          await lobby.rotate(s);
        }
      case 'delete':
        if (s.owner &&
            await confirmDeleteSpace(context, lobby.access(s)) &&
            mounted) {
          await lobby.refreshMemberships();
        }
      case 'leave':
        if (room.isInRoom) {
          message('请先断开语音，再退出服务器。');
          return;
        }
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
    submit: (code, _) => lobby.recover(
      code,
      confirm: (preview) async {
        if (!mounted) return false;
        final first = preview.firstSpace;
        return _confirm(
          '切换到这个账号？',
          '${preview.nickname} · 尾号 ${preview.suffix}\n'
              '已加入 ${preview.spaceCount} 个服务器${first == null ? '' : '，包括「$first」'}。\n\n'
              '当前账号会留在本机，可点头像切回。两个账号的小队不会合并。',
          '确认切换',
        );
      },
    ),
  );

  Widget _existingLoginButton() => TextButton.icon(
    key: const Key('recover_login'),
    icon: const Icon(Icons.key_rounded, size: 17),
    onPressed: lobby.busy ? null : _existingAccount,
    label: const Text('登录已有账号'),
  );

  Future<void> _editProfile([Space? space]) async {
    if (lobby.busy || !lobby.signedIn) return;
    final owner = lobby.accountScope;
    Future<void> commit(Future<void> Function() operation) async {
      if (!mounted || !lobby.signedIn || owner != lobby.accountScope) {
        throw const FormatException('账号已切换，请重新打开资料。');
      }
      if (lobby.busy) throw const FormatException('资料正在同步，请稍后重新保存。');
      await operation();
      if (lobby.error != null) throw FormatException(lobby.error!);
    }

    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProfileEditor(
        name: space?.name ?? lobby.savedName ?? room.settings.nickname,
        photo: space == null ? lobby.portrait : lobby.serverPortrait(space),
        server: space != null,
        saveName: (name) => commit(
          () => space == null
              ? lobby.rename(name)
              : lobby.renameSpace(space, name),
        ),
        savePhoto: (bytes) =>
            commit(() => lobby.changePortrait(bytes, space: space)),
      ),
    );
    if (mounted && saved == true && owner == lobby.accountScope) {
      message(space == null ? '个人资料已更新' : '服务器资料已更新');
    }
  }

  Future<void> _devices() async {
    String? remove;
    while(mounted){
      try{
        final list = await lobby.devices(remove:remove);
        if(!mounted)return;
        remove = await showDialog<String>(context:context,builder:(dialog)=>SimpleDialog(
          title:const Text('登录设备'),
          children:[
            for(final d in list)
              ListTile(
                title: Text(d['current']==true ? '当前设备' : '其他设备 · ${(d['id'] as String).substring(0,6)}'),
                subtitle: Text(d['created']==0?'保留登录': '最近登录  ${DateTime.fromMillisecondsSinceEpoch(d['created'] as int).toString().substring(0,16)}'),
                trailing:d['current']==true?const Icon(Icons.check):TextButton(
                  onPressed:()=>Navigator.pop(dialog,d['id']),child:const Text('退出')),
              ),
            if (list.length>1)
              TextButton(onPressed:()=>Navigator.pop(dialog,'others'),child:const Text('退出其他所有设备')),
            TextButton(onPressed:()=>Navigator.pop(dialog),child:const Text('完成')),
          ],
        ));
        if(!mounted || remove==null)return;
        if(!await _confirm(remove=='others'?'退出其他所有设备？':'退出这台设备？',
            '这会结束该账号当前的语音，并使未使用的恢复码失效。本机保留登录。','确认退出')) {
          return;
        }
      } catch(e){
        if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('设备列表暂时无法更新，请稍后重试')));
        return;
      }
    }
  }

  Future<void> _accountAction(String value) async {
    if (value.startsWith('back:')) {
      await lobby.switchBack(int.parse(value.substring(5)));
      return;
    }
    switch (value) {
      case 'existing':
        await _existingAccount();
      case 'devices':
        await _devices();
      case 'recovery':
        if (!await _confirm(
              '生成新的账号恢复码？',
              '在另一台设备选“登录已有账号”，输入新恢复码。它只能使用一次，请妥善保管。生成新码后，旧码立即失效。两台设备都能保持登录。',
              '生成恢复码',
            ) ||
            !mounted) {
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
                  if (lobby.accountSuffix != null)
                    Text('账号尾号 ${lobby.accountSuffix}'),
                  const Text('仅显示这一次。拿到它的人就能登录你的账号。请私下保存，千万别当成邀请码发给朋友。'),
                  const SizedBox(height: 20),
                  SelectableText(
                    code,
                    style: const TextStyle(
                      color: dreamMint,
                      fontSize: 18,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton.icon(
                key:const Key('copy_recovery_code'),
                onPressed:()=>_copy(code,'恢复码'),icon:const Icon(Icons.copy_rounded),label:const Text('复制恢复码')),
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('我已保存'),
              ),
            ],
          ),
        );
      case 'rename':
        await _editProfile();
      case 'logout':
        if (await _confirm(
              '退出登录？',
              lobby.deviceLogin
                  ? '只会移除这个账号在本机的登录。为免丢失账号，请先私下保存恢复码。登录其他账号可直接选“登录已有账号”，不用退出。'
                  : lobby.local
                  ? '退出后无法用同一昵称找回账号。临时离开请直接关闭应用。'
                  : '这台设备将不再记住本次登录。',
              '退出登录',
            ) &&
            mounted) {
          await lobby.logout();
        }
    }
  }

  Future<void> _settings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            SettingsPage(controller: room, updateService: widget.updateService),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([room, lobby, widget.updateService]),
      builder: (context, _) => AndroidCallBack(
        bridge: room.bridge,
        active: room.isInRoom,
        backToList: lobby.signedIn && _selectedSpace != null
            ? () => _browse(null)
            : null,
        child: Scaffold(
          backgroundColor: nightBase,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (_, bounds) =>
                  lobby.signedIn ? _workspace(bounds) : _welcome(bounds),
            ),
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
              title: Text(
                notice,
                style: const TextStyle(color: moonlight, fontSize: 14),
              ),
              trailing: IconButton(
                onPressed: room.clearMessages,
                icon: const Icon(Icons.close_rounded, size: 18),
                tooltip: '知道了',
              ),
            ),
          ),
        ),
      if (update.shouldPrompt(room.settings.dismissedUpdateBuild)) ...[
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

  Widget _topActions() => Row(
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
      IconButton(
        tooltip: '设置与更新',
        onPressed: _settings,
        icon: const Icon(Icons.settings_outlined, size: 21, color: moonlight),
      ),
    ],
  );

  Widget _welcome(BoxConstraints bounds) {
    final wide = bounds.maxWidth >= 740 || (bounds.maxWidth >= 645 && bounds.maxHeight < 530);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compact = bounds.maxHeight < 530;
    final panoramaHeight = keyboard || compact
        ? 60.0
        : (bounds.maxHeight * .31).clamp(172.0, 276.0);
    final inset = wide ? 34.0 : 22.0;
    final artwork = Stack(
      fit: StackFit.expand,
      children: [
        if (wide || (!keyboard && !compact)) const NightScene(),
        if(wide) const DecoratedBox(decoration:BoxDecoration(gradient:LinearGradient(
          begin:Alignment.centerLeft,end:Alignment.centerRight,
          stops:[.72,1], colors:[Colors.transparent,nightBase],
        ))),
        Positioned(
          left: inset,
          right: wide ? inset : 12,
          top: wide ? 30 : 6,
          child: Row(
            children: [
              _brand(compact: !wide),
              if (!wide || compact)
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
          children: _login(compact:compact),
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
                if (!compact) Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 16, 0),
                  child: _topActions(),
                ),
                Expanded(
                  child: Center(
                    child: Scrollbar(child:SingleChildScrollView(
                      primary:true,padding: EdgeInsets.fromLTRB(
                        bounds.maxWidth < 890 ? 18 : 46,
                        compact ? 0:14,
                        bounds.maxWidth < 890 ? 18 : 46,
                        compact ? 16 : 54,
                      ),
                      child: form,
                    )),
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

  List<Widget> _login({bool compact=false}) {
    final saved = lobby.savedName;
    final waiting = lobby.waiting;
    final busy = lobby.busy;
    final heading = TextStyle(
      fontWeight: FontWeight.w800,
      fontSize: compact ? 23 : 29,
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
                  ? (lobby.local && lobby.ready ? '初次使用托梦' : '登录托梦')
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
      SizedBox(height: compact ? 10:24),
      if (!compact || !lobby.ready || lobby.error != null) ..._notices(),
      if(lobby.usingCustomService)
        Padding(padding:const EdgeInsets.only(bottom:10),child:Text('自建服务 · ${lobby.endpoint}',maxLines:3,overflow:TextOverflow.ellipsis,style:const TextStyle(color:dreamLilac,fontSize:12))),
      if (Diagnostics.instance case final log?)
        ListenableBuilder(
          listenable: log,
          builder: (_, _) => log.enabled && log.ready
              ? const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Text('登录后自动同步运行日志，可在「设置 → 更新」关闭。',
                    style: TextStyle(color: starlight, fontSize: 12)),
                )
              : const SizedBox.shrink(),
        ),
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
          const Text(
            '还没有连接服务。请粘贴好友发来的完整邀请链接，或安装官方最新版。',
            style: TextStyle(color: starlight),
          )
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
              child: Text(
                '切回 $name',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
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
            if (!compact) ...[
              const SizedBox(height: 10),
              const Divider(color: nightLine),
              const SizedBox(height: 12),
            ],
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
            SizedBox(height: compact ? 8:18),
            const Text('内测码', style: label),
            const SizedBox(height: 8),
            TextField(
              key: const Key('beta_code_field'),
              controller: _betaCode,
              obscureText: _hideBeta,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _loginWithNickname(),
              decoration: InputDecoration(
                hintText: '粘贴服主发来的内测码',
                prefixIcon: const Icon(Icons.lock_outline_rounded, size: 20),
                suffixIcon: Row(mainAxisSize:MainAxisSize.min,children:[
                  SecretToggle(hidden:_hideBeta,toggle:()=>setState(()=>_hideBeta=!_hideBeta)),
                  IconButton(
                  tooltip: '粘贴内测码',
                  icon: const Icon(Icons.content_paste_rounded, size: 19),
                  onPressed: busy ? null : _pasteBetaCode,
                )]),
              ),
            ),
          ],
          SizedBox(height:compact ? 10:24),
          FilledButton(
            key: const Key('local_login'),
            onPressed: busy ? null : _loginWithNickname,
            style: FilledButton.styleFrom(
              minimumSize: Size.fromHeight(compact ? 44:52),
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
      if (compact && lobby.ready && lobby.error == null) ..._notices(),
      if (!lobby.waiting) ...[
        const SizedBox(height: 14),
        if (!lobby.fixedService) TextButton.icon(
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
        if (!lobby.busy)
          TextButton(
            key:const Key('advanced_service'),
            onPressed: () => _form(
              '连接自建服务',
              '自建服务地址',
              'custom_endpoint',
              hint:'https://…',
              initial:lobby.usingCustomService ? lobby.endpoint:'',
              submit: (v, _) => lobby.selectService(v, confirmed:true),
            ),
            child: const Text('高级 · 自建服务'),
          ),
        if (!lobby.busy && lobby.usingCustomService && lobby.defaultService?.isNotEmpty == true)
          TextButton(
            onPressed: () {
              _betaCode.clear();
              _nickname.clear();
              unawaited(lobby.selectService(lobby.defaultService!, confirmed:true));
            },
            child:const Text('返回默认服务'),
          ),
      ],
    ];
  }

  String? _browsing;
  Object? _signedAccount;
  ServerOrder _order=ServerOrder('guest');
  void _updateOrder(void Function() action){
    if(!mounted|| !lobby.signedIn || _signedAccount!=lobby.accountScope) return;
    setState(action);
    final order=_order;
    unawaited(order.save(lobby.spaces).then((ok){
      if(!ok && mounted && identical(order,_order))message('此设备未能记住服务器排列。');
    }));
  }

  Future<void> _group(Space space) async{
    final order=_order;
    final name=await editGroup(context,order,space,lobby.spaces);
    if(name!=null && mounted && identical(order,_order)){
      _updateOrder(()=>order.assign(space,name));
    }
  }

  bool _switchingCall = false;
  final Map<String, String> _chats = {};
  int _openSignal = 0;
  Timer? _moveCheck;
  bool _checkingMove = false;

  void _browse(Space? space) {
    if (!mounted) return;
    setState(() => _browsing = space?.id ?? '');
  }

  Space? get _selectedSpace {
    final all = lobby.spaces;
    if (_browsing == '') return null;
    return all.where((s) => s.id == _browsing).firstOrNull ?? all.firstOrNull;
  }

  Future<void> _joinVoice(Space space, String channel) async {
    if (!mounted || _switchingCall || lobby.busy || room.isBusy) return;
    _switchingCall = true;
    try {
      if (room.isInRoom) {
        if (lobby.activeSpace?.id == space.id) {
          if (lobby.activeChannel != channel) {
            await lobby.switchChannel(channel);
          }
          return;
        }
        final generation = room.callGeneration;
        if (!await _confirm(
          '切换语音服务器？',
          '将离开当前语音，前往「${space.name}」。切换后先保持闭麦。',
          '切换',
        )) {
          return;
        }
        if (!mounted || room.callGeneration != generation || !lobby.signedIn) {
          return;
        }
        final deaf = room.isDeafened;
        await room.leaveRoom();
        if (!mounted ||
            room.voiceReplaced ||
            !lobby.signedIn ||
            room.callGeneration != generation + 1) {
          return;
        }
        await lobby.voice(space, channel: channel, muted: true, deafened: deaf);
      } else {
        await lobby.voice(space, channel: channel);
      }
    } finally {
      _switchingCall = false;
    }
  }

  // Keep watching the connected server even when a different one is on screen.
  Future<void> _watchCall() async {
    if (!mounted ||
        !room.isSpaceCall ||
        _checkingMove ||
        _switchingCall ||
        lobby.busy ||
        room.isBusy) {
      return;
    }
    final active = lobby.activeSpace;
    if (active == null || _selectedSpace?.id == active.id) return;
    _checkingMove = true;
    final generation = room.callGeneration;
    try {
      final data = await active.detail();
      if (mounted && generation == room.callGeneration) {
        await _followMove(active.id, data);
      }
    } on ApiException catch (e) {
      if (mounted &&
          generation == room.callGeneration &&
          [401, 403, 404].contains(e.statusCode)) {
        await _lostVoiceSpace();
      }
    } catch (_) {
      // The RTC connection and its own liveness checks continue independently.
    } finally {
      _checkingMove = false;
    }
  }

  Future<void> _lostVoiceSpace() async {
    await room.leaveRoom(notice: '已失去访问权限，请刷新服务器列表。');
    if (mounted && lobby.signedIn) await lobby.refresh();
  }

  Future<void> _followMove(String id, SpaceDetail data) async {
    if (!room.isSpaceCall ||
        lobby.activeSpace?.id != id ||
        lobby.busy ||
        room.isBusy ||
        _switchingCall ||
        room.connectionPhase != RoomConnectionPhase.connected) {
      return;
    }
    final me = data.me;
    if (me == null ||
        me.participant != room.session?.participantId ||
        me.pending == null) {
      return;
    }
    final target = data.channels.where((c) => c.id == me.pending).firstOrNull;
    if (target == null ||
        target.isText ||
        !target.unlocked ||
        !target.allowed) {
      return;
    }
    await lobby.switchChannel(target.id, moved: true);
  }

  Widget _rail({bool small = false, VoidCallback? close}) => ServerRail(
    spaces: _order.ordered(lobby.spaces),
    order:_order,
    onMove:(dragged,over)=>_updateOrder(()=>_order.move(lobby.spaces,dragged,over)),
    onGroup:_group,
    onFolder:(name)=>_updateOrder(()=>_order.fold(name)),
    photoOf: lobby.serverPortrait,
    small: small,
    selected: _selectedSpace?.id,
    connected: room.isSpaceCall ? lobby.activeSpace?.id : null,
    onSelect: (s) {
      close?.call();
      _browse(s);
    },
    create: () {
      close?.call();
      _create();
    },
    join: () {
      close?.call();
      _join();
    },
  );

  void _openActive() {
    final target = lobby.spaces
        .where((s) => s.id == lobby.activeSpace?.id)
        .firstOrNull;
    if (target == null) return;
    _chats[target.id] = lobby.activeChannel;
    _browse(target);
    _openSignal++;
  }

  Widget _callDock(bool compact) => WorkspaceVoiceDock(
    room: room,
    displayName: lobby.savedName,
    photo: lobby.portrait,
    accountMenu: (avatar) => _accountMenu(lobby.savedName ?? room.settings.nickname,avatar:avatar),
    serverName:
        lobby.spaces
            .where((s) => s.id == lobby.activeSpace?.id)
            .firstOrNull
            ?.name ??
        lobby.activeSpace?.name ??
        '',
    channelName: room.session?.roomName ?? '语音频道',
    openNetwork: () => showVoiceNetwork(context, room, _settings),
    openSettings: _settings,
    openVoice: _openActive,
    compact: compact,
  );

  Widget _workspace(BoxConstraints bounds) {
    final selected = _selectedSpace;
    final live = room.isInRoom && room.isSpaceCall;
    final here =
        live && selected != null && lobby.activeSpace?.id == selected.id;
    final notices = _notices();
    final dashboard = selected == null;
    final content = dashboard
        ? _dashboard(bounds.maxWidth)
        : SpacePanelView(
            key: ValueKey((lobby.accountScope, selected.id)),
            voiceRequest: _openSignal,
            client: lobby.access(selected),
            current: here ? lobby.activeChannel : null,
            call: here ? room : null,
            initialChannel: _chats[selected.id],
            onChat: (id) => _chats[selected.id] = id,
            rail: (small, close) => _rail(small: small, close: close),
            onJoin: (id) => _joinVoice(selected, id),
            onDetail: (data) => _followMove(selected.id, data),
            onProfile: (data) => lobby.observeProfile(selected, data),
            lostVoice: _lostVoiceSpace,
            onHome: () => _browse(null),
            onChanged: () => lobby.refreshMemberships(),
            onDeleted: () async {
              _browse(null);
              await lobby.refreshMemberships();
            },
            onServerAction: (value) => _spaceAction(selected, value),
            personal: !live ? _profilePanel() : null,
            notices: notices,
            dock: live ? _callDock : null,
          );
    final page = content;

    // Tie the notice to this room's lifetime. A disconnect removes it
    // immediately and can never leave a dialog over the next room.
    return Stack(
      fit: StackFit.expand,
      children: [
        CallbackShortcuts(bindings:{
          for(final (i,space) in _order.ordered(lobby.spaces).take(9).indexed)
            SingleActivator(const [LogicalKeyboardKey.digit1,LogicalKeyboardKey.digit2,LogicalKeyboardKey.digit3,
              LogicalKeyboardKey.digit4,LogicalKeyboardKey.digit5,LogicalKeyboardKey.digit6,
              LogicalKeyboardKey.digit7,LogicalKeyboardKey.digit8,LogicalKeyboardKey.digit9][i],control:true):()=>_browse(space),
        },child:Focus(autofocus:true,child:page)),
        if (live &&
            lobby.firstVoiceMuted &&
            room.connectionPhase == RoomConnectionPhase.connected) ...[
          const ModalBarrier(dismissible: false, color: Color(0xb3070d1c)),
          AlertDialog(
            key: const Key('first_voice_notice'),
            scrollable: true,
            icon: const Icon(Icons.mic_off_rounded, size: 38, color: dreamMint),
            title: const Text('首次进服，已为你闭麦'),
            content: Text(
              '你已进入「${lobby.activeSpace?.name ?? '服务器'}」。现在可以听到大家说话，其他人听不到你。准备好后，点下方的麦克风按钮解除静音。',
            ),
            actions: [
              FilledButton(
                onPressed: lobby.acknowledgeFirstVoice,
                child: const Text('知道了，保持闭麦'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _profilePanel() {
    final nickname = lobby.savedName ?? room.settings.nickname;
    return Material(
      color: channelBase,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(9, 7, 5, 7),
        child: Row(
          children: [
            _accountMenu(nickname),
            const SizedBox(width: 5),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    nickname,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                  ),
                  const Row(
                    children: [
                      Icon(Icons.circle, size: 9, color: voiceGreen),
                      SizedBox(width: 5),
                      Text(
                        '在线',
                        style: TextStyle(fontSize: 11, color: workspaceSubtle),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '语音设置',
              onPressed: _settings,
              icon: const Icon(
                Icons.tune_rounded,
                size: 19,
                color: workspaceSubtle,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _accountMenu(String name,{Widget? avatar}) => PopupMenuButton<String>(
    tooltip: '个人资料',
    enabled: !lobby.busy,
    onSelected: _accountAction,
    itemBuilder: (_) => [
      const PopupMenuItem(value: 'rename', child: Text('修改昵称与头像')),
      if (!room.isInRoom && lobby.deviceLogin) ...[
        const PopupMenuItem(value: 'recovery', child: Text('账号恢复码')),
        const PopupMenuItem(value: 'devices', child: Text('登录设备')),
        const PopupMenuItem(value: 'existing', child: Text('登录已有账号')),
        for (final (i, name) in lobby.savedAccounts.indexed)
          PopupMenuItem(
            value: 'back:$i',
            child: Text(
              '切回 $name',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      if (!room.isInRoom)
        const PopupMenuItem(value: 'logout', child: Text('退出登录'))
      else
        const PopupMenuItem(enabled:false, child: Text('离开语音后可切换或退出账号')),
    ],
    child: avatar ?? Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
      child: DreamAvatar(name, size: 33, photo: lobby.portrait),
    ),
  );

  Widget _dashboard(double width) {
    final wide = width >= 810;
    final busy = lobby.busy || room.isBusy || _checkingVoice;
    final name = lobby.savedName ?? room.settings.nickname;
    final live = room.isInRoom && room.isSpaceCall;
    return ColoredBox(
      color: conversationBase,
      child: Row(
        children: [
          _rail(small: width < 620),
          Expanded(
            child: Column(
              children: [
                Material(
                  color: channelBase,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(15, 4, 6, 4),
                    child: Row(
                      children: [
                        const Expanded(
                          child: Text(
                            '我的服务器',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: busy ? null : lobby.refreshMemberships,
                          icon: const Icon(Icons.refresh_rounded, size: 20),
                          tooltip: '刷新服务器',
                        ),
                        if (!live) IconButton(tooltip:'设置与更新',onPressed:_settings,icon:const Icon(Icons.settings_outlined,size:20)),
                        _accountMenu(name),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.symmetric(
                      horizontal: wide ? 27 : 12,
                      vertical: 17,
                    ),
                    children: [
                      ..._notices(),
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        runSpacing: 12,
                        spacing: 12,
                        children: [
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (lobby.accountSuffix != null)
                                Text(
                                  '账号尾号 ${lobby.accountSuffix}',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: workspaceSubtle,
                                  ),
                                ),
                            ],
                          ),
                          Wrap(
                            spacing: 7,
                            runSpacing: 7,
                            children: [
                              FilledButton.icon(
                                key: const Key('create_room_button'),
                                onPressed: busy ? null : _create,
                                icon: const Icon(Icons.add_rounded, size: 17),
                                label: const Text('创建服务器'),
                                style: FilledButton.styleFrom(
                                  backgroundColor: linkPurple,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 11,
                                  ),
                                  minimumSize: const Size(0, 38),
                                ),
                              ),
                              TextButton.icon(
                                key: const Key('join_room_button'),
                                onPressed: busy ? null : _join,
                                icon: const Icon(Icons.login_rounded, size: 17),
                                label: const Text('加入服务器'),
                                style: TextButton.styleFrom(
                                  backgroundColor: workspaceLine,
                                  foregroundColor: moonlight,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 11,
                                  ),
                                  minimumSize: const Size(0, 38),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                      if (lobby.pendingCode != null)
                        ListTile(
                          leading: const Icon(Icons.mail_outline),
                          title: const Text('你有一份待确认的邀请'),
                          onTap: busy ? null : _join,
                        ),
                      const SizedBox(height: 22),
                      for (final s in _order.ordered(lobby.spaces)) ...[
                        const Divider(height: 1, color: workspaceLine),
                        Material(
                          color: Colors.transparent,
                          child: InkWell(
                            onTap: () => _browse(s),
                            child: _space(s, wide, busy),
                          ),
                        ),
                      ],
                      if (lobby.spaces.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 45),
                          child: Column(
                            children: [
                              const Icon(
                                Icons.headphones_rounded,
                                size: 46,
                                color: dreamLilac,
                              ),
                              const SizedBox(height: 18),
                              const Text(
                                '还没有加入服务器',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                '创建一个服务器，或输入朋友给你的加入 ID。',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: workspaceSubtle),
                              ),
                              if (lobby.deviceLogin) _existingLoginButton(),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (live) _callDock(true),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _space(Space s, bool wide, bool busy) {
    void open() => _browse(s);
    final details = InkWell(
      onTap:busy ? null : open,
      borderRadius:BorderRadius.circular(8),
      child:Row(
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(30),
          onTap: busy ? null : open,
          child: ServerMark(
            space: s,
            size: wide ? 46 : 36,
            photo: lobby.serverPortrait(s),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                onTap: busy ? null : open,
                child: Row(
                  children: [
                    if (s.locked)
                      const Padding(
                        padding: EdgeInsets.only(right: 5),
                        child: Tooltip(
                          message: '加入需密码',
                          child: Icon(
                            Icons.lock_rounded,
                            size: 16,
                            color: dreamLilac,
                          ),
                        ),
                      ),
                    Flexible(
                      child: Text(
                        s.name,
                        maxLines: wide?1:2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 17,
                          color: moonlight,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${s.members} 位成员 · 累计 ${s.totalMembers} 人${s.owner
                    ? ' · 房主'
                    : s.admin
                    ? ' · 管理员'
                    : ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: starlight),
              ),
              if (wide && s.invite != null) _joinId(s, busy),
            ],
          ),
        ),
      ],
    ));
    final menu = PopupMenuButton<String>(
      tooltip: '服务器管理',
      enabled: !busy,
      onSelected: (v) => _spaceAction(s, v),
      /* Server grouping is local to the signed-in account. */
      icon: const Icon(Icons.more_horiz_rounded, color: starlight),
      itemBuilder: (_) => [
        const PopupMenuItem(value:'folder',child:Text('整理服务器分组')),
        if (s.invite != null) ...const [
          PopupMenuItem(value: 'code', child: Text('复制加入 ID')),
          PopupMenuItem(value: 'link', child: Text('复制邀请链接')),
        ],
        if (s.owner) ...[
          const PopupMenuItem(value: 'appearance', child: Text('服务器名称与头像')),
          const PopupMenuItem(value: 'rotate', child: Text('更换邀请码')),
          const PopupMenuItem(
            value: 'delete',
            child: Text('删除服务器', style: TextStyle(color: dreamCoral)),
          ),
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
                if (s.invite != null) ...[invite, const SizedBox(width: 12)],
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
                    menu,
                  ],
                ),
                if (s.invite != null)
                  Align(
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

  Widget _joinId(Space space,bool busy)=>Padding(padding:const EdgeInsets.only(top:7),
    child:SpaceJoinIdChip(space.invite!, actionKey:ValueKey('join-id-${space.id}'),
      onCopy:busy?null:()=>_copy(space.invite!,'加入 ID'),large:MediaQuery.sizeOf(context).width < 740));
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
