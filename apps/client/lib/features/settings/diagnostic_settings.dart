import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/diagnostics.dart';
import '../dream_ui.dart';

class DiagnosticSettings extends StatefulWidget {
  const DiagnosticSettings(this.log, {super.key});
  final Diagnostics log;

  @override
  State<DiagnosticSettings> createState() => _DiagnosticSettingsState();
}

class _DiagnosticSettingsState extends State<DiagnosticSettings> {
  bool _opening = false;

  Future<void> _open() async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      final uri = await widget.log.monitorUri();
      if (mounted &&
          uri != null &&
          await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        return;
      }
    } catch (_) {
      // The one-time link and the launcher's exception must stay out of logs.
    } finally {
      if (mounted) setState(() => _opening = false);
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('监控暂时打不开，请检查网络和账号权限后重试。')));
    }
  }

  String _status(Diagnostics d) {
    if (!d.ready) return '本机诊断暂不可用';
    if (!d.enabled) return '已关闭，不再记录或上传';
    if (d.retrying) return '暂时传不上，稍后自动补传';
    final t = d.lastUpload;
    if (t == null) return '登录后自动同步';
    String n(int v) => v.toString().padLeft(2, '0');
    return '上次同步 ${n(t.hour)}:${n(t.minute)}:${n(t.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.log;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('自动同步运行日志'),
            subtitle: const Text(
              '登录后向当前服务同步设备类型、网络质量、通话状态、收音与回声处理的数值和故障记录，帮助定位掉线和声音异常。不会记录聊天正文、录音或密码。关闭会清空本机诊断缓存。',
            ),
            value: d.enabled && d.ready,
            onChanged: d.ready ? d.setEnabled : null,
          ),
          const SizedBox(height: 6),
          SelectableText(
            '本机诊断编号  ${d.device}',
            style: const TextStyle(color: dreamMint),
          ),
          const SizedBox(height: 4),
          Text(
            _status(d),
            style: const TextStyle(color: starlight, fontSize: 13),
          ),
          if (d.monitor) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _opening ? null : _open,
              icon: const Icon(Icons.monitor_heart_outlined, size: 18),
              label: Text(_opening ? '正在打开…' : '运行监控'),
            ),
          ],
        ],
      ),
    );
  }
}
