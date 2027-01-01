import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../secret_toggle.dart';
import '../dream_ui.dart';

class EntryDialog extends StatefulWidget {
  const EntryDialog({
    super.key,
    required this.action,
    required this.submit,
    required this.label,
    required this.fieldKey,
    required this.initial,
    required this.secret,
    required this.paste,
    this.private = false,
    this.serverPassword = false,
    this.hint,
  });
  final Future<String?> Function(String value, String secret, String password)
  submit;
  final String action, label, fieldKey, initial;
  final String? hint;
  final bool secret, paste, private, serverPassword;
  @override
  State<EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<EntryDialog> {
  late final _value = TextEditingController(text: widget.initial);
  final _secret = TextEditingController();
  final _password = TextEditingController();
  bool _missing = false,
      _busy = false,
      _hide = true,
      _hidePassword = true,
      _hideSecret = true;
  String? _error;
  @override
  void dispose() {
    _value.dispose();
    _secret.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy ||
        [_value, _secret, _password].any((v) => !v.value.composing.isCollapsed)) {
      return;
    }
    if (_value.text.trim().isEmpty) {
      setState(() => _missing = true);
      return;
    }
    setState(() {
      _busy = true;
      _missing = false;
      _error = null;
    });
    String? error;
    try {
      error = await widget.submit(
        _value.text.trim(),
        _secret.text,
        _password.text,
      );
    } on Exception {
      error = '暂时没能完成，请稍后再试。';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_busy,
    child: AlertDialog(
      title: Text(widget.action),
      scrollable: true,
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: Key(widget.fieldKey),
              enabled: !_busy,
              maxLength: widget.fieldKey == 'room_name_field' ? 40 : null,
              obscureText: widget.private && _hide,
              autocorrect: !widget.private,
              enableSuggestions: !widget.private,
              enableIMEPersonalizedLearning: !widget.private,
              controller: _value,
              autofocus: true,
              textInputAction: widget.secret || widget.serverPassword
                  ? TextInputAction.next
                  : TextInputAction.done,
              onSubmitted: widget.secret || widget.serverPassword
                  ? null
                  : (_) => _submit(),
              decoration: InputDecoration(
                labelText: widget.label,
                hintText: widget.hint,
                errorText: _missing ? '请填写${widget.label}' : null,
                suffixIcon: widget.paste || widget.private
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (widget.private)
                            SecretToggle(
                              hidden: _hide,
                              toggle: () => setState(() => _hide = !_hide),
                            ),
                          if (widget.paste)
                            IconButton(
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
                            ),
                        ],
                      )
                    : null,
              ),
            ),
            if (widget.fieldKey == 'recovery_code') ...[
              const SizedBox(height: 12),
              const Text('在已登录的设备上点头像，选“账号恢复码”。恢复码仅供本人登录，请勿分享。'),
            ],
            if (widget.secret) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _secret,
                enabled: !_busy,
                obscureText: _hideSecret,
                textInputAction: widget.serverPassword
                    ? TextInputAction.next
                    : TextInputAction.done,
                onSubmitted: widget.serverPassword ? null : (_) => _submit(),
                decoration: InputDecoration(
                  labelText: '创建口令',
                  suffixIcon: SecretToggle(
                    hidden: _hideSecret,
                    toggle: () => setState(() => _hideSecret = !_hideSecret),
                  ),
                ),
              ),
            ],
            if (widget.serverPassword) ...[
              const SizedBox(height: 14),
              TextField(
                key: const Key('server_password_field'),
                controller: _password,
                enabled: !_busy,
                obscureText: _hidePassword,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                maxLength: 64,
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  labelText: '服务器密码（选填）',
                  suffixIcon: SecretToggle(
                    hidden: _hidePassword,
                    toggle: () =>
                        setState(() => _hidePassword = !_hidePassword),
                  ),
                  hintText: widget.paste ? '未加密的服务器请留空' : '留空即可凭邀请加入',
                  counterText: '',
                  prefixIcon: const Icon(Icons.lock_outline_rounded),
                ),
              ),
            ],
            if (_error != null && _error!.isNotEmpty) ...[
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: Text(_error!, style: const TextStyle(color: dreamCoral)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('confirm_entry'),
          onPressed: _busy ? null : _submit,
          child: _busy ? const Text('提交中…') : const Text('确定'),
        ),
      ],
    ),
  );
}
