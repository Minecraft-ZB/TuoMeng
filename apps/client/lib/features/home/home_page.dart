import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/room_controller.dart';
import '../../core/update_service.dart';
import '../../platform/platform_bridge.dart';
import '../settings/settings_page.dart';
import '../update/update_dialog.dart';

/// 托梦首页（服务器配置、邀请链接智能解析、创建房间与邀请码进房）。
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.controller,
    required this.updateService,
  });

  final VoiceRoomController controller;
  final TuoMengUpdateService updateService;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _serverController = TextEditingController();
  final TextEditingController _nicknameController = TextEditingController();
  final TextEditingController _inviteController = TextEditingController();
  final TextEditingController _roomNameController = TextEditingController();
  final TextEditingController _createSecretController = TextEditingController();

  bool _hydratedFromStore = false;
  int _selectedModeIndex = 0; // 0 = 加入房间, 1 = 创建房间
  bool _showCreateSecret = false;

  @override
  void initState() {
    super.initState();
    _syncControllersFromSettings();
    widget.controller.addListener(_syncControllersFromSettings);
  }

  void _syncControllersFromSettings() {
    if (!widget.controller.initialized || _hydratedFromStore) {
      return;
    }
    _hydratedFromStore = true;
    final s = widget.controller.settings;
    _serverController.text = s.serverUrl;
    _nicknameController.text = s.nickname;
    _roomNameController.text = s.lastRoomName;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncControllersFromSettings);
    _serverController.dispose();
    _nicknameController.dispose();
    _inviteController.dispose();
    _roomNameController.dispose();
    _createSecretController.dispose();
    super.dispose();
  }

  Future<void> _pasteAndParseInvite() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('剪贴板为空，请先复制邀请链接或邀请码')),
        );
      }
      return;
    }
    await _handleInviteRawText(text);
  }

  Future<void> _handleInviteRawText(String raw) async {
    final parsed = await widget.controller.applyInviteLink(raw);
    if (parsed == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('未能识别邀请链接，请粘贴 tuomeng://join?... 或邀请码'),
          ),
        );
      }
      return;
    }
    setState(() {
      _selectedModeIndex = 0;
      _inviteController.text = parsed.inviteCode;
      if (parsed.serverUrl != null && parsed.serverUrl!.isNotEmpty) {
        _serverController.text = parsed.serverUrl!;
      }
    });
  }

  Future<void> _submitJoin() async {
    final rawInvite = _inviteController.text.trim();
    // 支持用户直接把整条 tuomeng:// 邀请链接贴进邀请码输入框。
    if (rawInvite.contains('://')) {
      final parsed = await widget.controller.applyInviteLink(rawInvite);
      if (parsed != null) {
        _inviteController.text = parsed.inviteCode;
        if (parsed.serverUrl != null && parsed.serverUrl!.isNotEmpty) {
          _serverController.text = parsed.serverUrl!;
        }
      }
    }
    await widget.controller.joinRoom(
      serverUrl: _serverController.text,
      inviteCode: _inviteController.text,
      nickname: _nicknameController.text,
    );
  }

  Future<void> _submitCreate() async {
    await widget.controller.createRoom(
      serverUrl: _serverController.text,
      nickname: _nicknameController.text,
      roomName: _roomNameController.text,
      createSecret: _createSecretController.text,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(
        <Listenable>[widget.controller, widget.updateService],
      ),
      builder: (context, _) {
        final ctrl = widget.controller;
        final updateState = widget.updateService.state;
        final showUpdateBanner = updateState.hasAvailableUpdate &&
            updateState.availableRelease!.buildNumber !=
                ctrl.settings.dismissedUpdateBuild;

        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: <Widget>[
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: const Color(0xFF10B981).withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: const Color(0xFF34D399).withValues(alpha: 0.6),
                    ),
                  ),
                  child: const Icon(
                    Icons.headset_mic_rounded,
                    size: 18,
                    color: Color(0xFF34D399),
                  ),
                ),
                const SizedBox(width: 10),
                const Text(
                  '托梦',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                const SizedBox(width: 8),
                Text(
                  'v${updateState.currentVersion}+${updateState.currentBuildNumber}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF94A3B8),
                  ),
                ),
                if (ctrl.bridge.profileId != 'default') ...<Widget>[
                  const SizedBox(width: 8),
                  Chip(
                    label: Text(
                      'Profile: ${ctrl.bridge.profileId}',
                      style: const TextStyle(fontSize: 11),
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                  ),
                ],
              ],
            ),
            actions: <Widget>[
              IconButton(
                tooltip: '粘贴邀请链接自动填入',
                onPressed: _pasteAndParseInvite,
                icon: const Icon(Icons.link),
              ),
              IconButton(
                tooltip: '设置与更新',
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SettingsPage(
                        controller: ctrl,
                        updateService: widget.updateService,
                      ),
                    ),
                  );
                },
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    const Icon(Icons.settings_outlined),
                    if (updateState.hasAvailableUpdate)
                      const Positioned(
                        right: -2,
                        top: -2,
                        child: CircleAvatar(
                          radius: 4,
                          backgroundColor: Color(0xFF34D399),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (showUpdateBanner) ...<Widget>[
                      _UpdateBanner(
                        versionLabel:
                            'v${updateState.availableRelease!.version}+${updateState.availableRelease!.buildNumber}',
                        onOpenDialog: () {
                          showDialog<void>(
                            context: context,
                            builder: (_) => UpdateDialog(
                              roomController: ctrl,
                              updateService: widget.updateService,
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (ctrl.micPermission ==
                        MicPermissionState.permanentlyDenied) ...<Widget>[
                      _PermissionAlertBanner(
                        onOpenSettings: ctrl.openSystemAppSettings,
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (ctrl.errorMessage != null) ...<Widget>[
                      _FeedbackBanner(
                        message: ctrl.errorMessage!,
                        isError: true,
                        onDismiss: ctrl.clearMessages,
                      ),
                      const SizedBox(height: 12),
                    ] else if (ctrl.statusMessage != null) ...<Widget>[
                      _FeedbackBanner(
                        message: ctrl.statusMessage!,
                        isError: false,
                        onDismiss: ctrl.clearMessages,
                      ),
                      const SizedBox(height: 12),
                    ],

                    // 服务器与身份配置卡片
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                const Expanded(
                                  child: Text(
                                    '服务器与玩家身份',
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: _pasteAndParseInvite,
                                  icon: const Icon(Icons.content_paste, size: 16),
                                  label: const Text('粘贴邀请链接'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Expanded(
                                  child: TextField(
                                    key: const Key('server_url_field'),
                                    controller: _serverController,
                                    decoration: const InputDecoration(
                                      labelText: '服务器地址',
                                      hintText:
                                          '例如 http://127.0.0.1:8780 或 https://voice.example.com',
                                      prefixIcon: Icon(Icons.dns_outlined),
                                    ),
                                    keyboardType: TextInputType.url,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: OutlinedButton(
                                    onPressed: ctrl.isBusy
                                        ? null
                                        : () => ctrl.testServerConnection(
                                              _serverController.text,
                                            ),
                                    child: const Text('测速连通'),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              key: const Key('nickname_field'),
                              controller: _nicknameController,
                              maxLength: 24,
                              decoration: const InputDecoration(
                                labelText: '我的昵称（1～24字）',
                                hintText: '输入开黑昵称',
                                prefixIcon: Icon(Icons.person_outline),
                                counterText: '',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),

                    // 加入房间 / 创建房间 切换卡片
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            SegmentedButton<int>(
                              segments: const <ButtonSegment<int>>[
                                ButtonSegment<int>(
                                  value: 0,
                                  icon: Icon(Icons.login),
                                  label: Text('邀请码进房'),
                                ),
                                ButtonSegment<int>(
                                  value: 1,
                                  icon: Icon(Icons.add_circle_outline),
                                  label: Text('新建私有房'),
                                ),
                              ],
                              selected: <int>{_selectedModeIndex},
                              onSelectionChanged: (v) {
                                if (v.isNotEmpty) {
                                  setState(() => _selectedModeIndex = v.first);
                                }
                              },
                            ),
                            const SizedBox(height: 16),
                            if (_selectedModeIndex == 0) ...<Widget>[
                              TextField(
                                key: const Key('invite_code_field'),
                                controller: _inviteController,
                                decoration: const InputDecoration(
                                  labelText: '邀请码或完整邀请链接',
                                  hintText: 'TM-XXXX-XXXX 或 tuomeng://join?...',
                                  prefixIcon: Icon(Icons.vpn_key_outlined),
                                ),
                                onChanged: (value) {
                                  if (value.trim().startsWith('tuomeng://') ||
                                      value.contains('#join?')) {
                                    _handleInviteRawText(value);
                                  }
                                },
                              ),
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                key: const Key('join_room_button'),
                                onPressed: ctrl.isBusy ? null : _submitJoin,
                                icon: ctrl.isBusy
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.headset_mic),
                                label: const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 12),
                                  child: Text('加入语音房'),
                                ),
                              ),
                            ] else ...<Widget>[
                              TextField(
                                key: const Key('room_name_field'),
                                controller: _roomNameController,
                                maxLength: 32,
                                decoration: const InputDecoration(
                                  labelText: '房间名称（可选，默认“托梦小队”）',
                                  hintText: '周五开黑',
                                  prefixIcon: Icon(Icons.meeting_room_outlined),
                                  counterText: '',
                                ),
                              ),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton(
                                  onPressed: () => setState(
                                    () => _showCreateSecret = !_showCreateSecret,
                                  ),
                                  child: Text(
                                    _showCreateSecret
                                        ? '收起建房口令（可选）'
                                        : '服务器启用了建房口令？点此填写',
                                  ),
                                ),
                              ),
                              if (_showCreateSecret) ...<Widget>[
                                TextField(
                                  controller: _createSecretController,
                                  obscureText: true,
                                  decoration: const InputDecoration(
                                    labelText: '建房口令（X-Create-Secret）',
                                    prefixIcon: Icon(Icons.lock_outline),
                                  ),
                                ),
                                const SizedBox(height: 12),
                              ],
                              const SizedBox(height: 8),
                              FilledButton.icon(
                                key: const Key('create_room_button'),
                                onPressed: ctrl.isBusy ? null : _submitCreate,
                                icon: ctrl.isBusy
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.add_call),
                                label: const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 12),
                                  child: Text('创建私有语音房'),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '私有邀请制 · 不公开房间列表 · 不录音 · 临时文字仅存内存',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({
    required this.versionLabel,
    required this.onOpenDialog,
  });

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
          TextButton(
            onPressed: onOpenDialog,
            child: const Text('查看详情'),
          ),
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
          TextButton(
            onPressed: onOpenSettings,
            child: const Text('去系统设置'),
          ),
        ],
      ),
    );
  }
}

class _FeedbackBanner extends StatelessWidget {
  const _FeedbackBanner({
    required this.message,
    required this.isError,
    required this.onDismiss,
  });

  final String message;
  final bool isError;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final color = isError ? const Color(0xFFEF4444) : const Color(0xFF38BDF8);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            isError ? Icons.error_outline : Icons.info_outline,
            color: color,
            size: 18,
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(message, style: const TextStyle(fontSize: 13))),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: const Icon(Icons.close, size: 16),
          ),
        ],
      ),
    );
  }
}
