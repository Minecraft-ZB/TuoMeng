import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models.dart';
import '../../core/room_controller.dart';
import '../../platform/platform_bridge.dart';
import '../dream_ui.dart';

const _audio = MethodChannel('tuomeng/windows_audio');

// Keep the room lock until the native device streams and both copies of the
// recording have been released. A stale dialog must never stop a later test.
Future<void> _discard() async {
  try {
    while (await _audio.invokeMethod<bool>('stopEchoTest') == false) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  } on MissingPluginException {
    // The host window has already gone away.
  } on PlatformException {
    // OnDestroy also stops the native worker.
  }
}

class EchoTestButton extends StatelessWidget {
  const EchoTestButton(this.room, {super.key});
  final VoiceRoomController room;

  Future<void> _open(BuildContext context) async {
    if (!room.beginLocalTest()) return;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _EchoDialog(room),
      );
    } finally {
      await _discard();
      room.endLocalTest();
    }
  }

  @override
  Widget build(BuildContext context) {
    final message = room.isInRoom
        ? '请先退出语音频道，回听只在本机进行。'
        : null;
    return ListTile(
      key: const Key('local_echo_test'),
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.spatial_audio_outlined, color: dreamMint),
      title: const Text('单人回听测试'),
      subtitle: Text(message ?? '用 10 秒试听麦克风。外放时也可测试回声和同时说话。'),
      trailing: const Icon(Icons.chevron_right),
      enabled: message == null && !room.isBusy,
      onTap: () => _open(context),
    );
  }
}

class _EchoDialog extends StatefulWidget {
  const _EchoDialog(this.room);
  final VoiceRoomController room;
  @override
  State<_EchoDialog> createState() => _EchoDialogState();
}

class _EchoDialogState extends State<_EchoDialog> with WidgetsBindingObserver {
  String _state = 'check';
  String _devices = '';
  String? _input;
  String? _output;
  int _elapsed = 0;
  int _level = 0;
  bool _micOnly = false;
  int _revision = 0;
  Timer? _timer;
  String _summary = '';
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_checkDevices());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _close();
    }
  }

  @override
  void dispose() {
    _invalidate();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _invalidate() {
    _closing = true;
    ++_revision;
    _timer?.cancel();
  }

  void _close() {
    if (_closing || !mounted) return;
    _invalidate();
    Navigator.of(context).pop();
  }

  bool _current(int revision) => mounted && !_closing && _revision == revision;

  Future<void> _checkDevices() async {
    final room = widget.room;
    final revision = ++_revision;
    _timer?.cancel();
    if (_state != 'check') {
      setState(() => _state = 'check');
      await _discard();
      if (!_current(revision)) return;
    }
    await room.refreshAudioDevices();
    if (!_current(revision)) return;
    PlatformAudioDevice? select(List<PlatformAudioDevice> choices, String? id) {
      final follow = id == null || id.isEmpty || id == 'default';
      return choices
          .where(
            (d) =>
                d.id.isNotEmpty &&
                d.id != 'default' &&
                (follow ? d.isDefault : d.id == id),
          )
          .firstOrNull;
    }

    final mic = select(room.inputDevices, room.settings.selectedInputDeviceId);
    final speaker = select(
      room.outputDevices,
      room.settings.selectedOutputDeviceId,
    );
    _input = mic?.id;
    _output = speaker?.id;
    setState(() {
      _devices = mic != null && speaker != null
          ? '${mic.label}  →  ${speaker.label}'
          : '';
      _state = _devices.isEmpty ? 'device' : 'intro';
      _elapsed = 0;
      _level = 0;
      _micOnly = room.settings.playbackMode == PlaybackMode.headphones ||
          !room.settings.playbackSuppressionEnabled ||
          !room.settings.audioProcessing.echoCancellation;
    });
  }

  Future<void> _start() async {
    if (_state != 'intro' || _closing || widget.room.isInRoom) return;
    final revision = ++_revision;
    setState(() => _state = 'preparing');
    try {
      final settings = widget.room.settings;
      final profile = settings.audioProcessing;
      final flags = (profile.echoCancellation ? 1 : 0) |
          (profile.noiseSuppression ? 2 : 0) |
          (profile.autoGainControl ? 4 : 0);
      final ok = await _audio.invokeMethod<bool>('startEchoTest', {
        'input': _input,
        'output': _output,
        'mode': _micOnly ? 'headphones' : settings.playbackMode.name,
        'flags': flags,
        'gain': settings.microphoneGainPercent,
      });
      if (!_current(revision)) return;
      if (ok == true) {
        await _poll(revision);
        return;
      }
    } catch (_) {
      if (!_current(revision)) return;
    }
    setState(() => _state = 'device');
    await _discard();
  }

  Future<void> _play(bool filtered) async {
    if (_state != 'ready' || _closing) return;
    final revision = ++_revision;
    _timer?.cancel();
    setState(() {
      _elapsed = 0;
      _state = filtered ? 'filtered' : 'raw';
    });
    try {
      final ok = await _audio.invokeMethod<bool>('playEchoTest', filtered);
      if (!_current(revision)) return;
      if (ok == true) {
        _schedule(revision);
        return;
      }
    } catch (_) {
      if (!_current(revision)) return;
    }
    setState(() => _state = 'device');
    await _discard();
  }

  void _schedule(int revision) {
    _timer = Timer(const Duration(milliseconds: 125), () => _poll(revision));
  }

  Future<void> _poll(int revision) async {
    if (!_current(revision)) return;
    try {
      final info = await _audio.invokeMapMethod<String, dynamic>(
        'echoTestInfo',
      );
      if (!_current(revision)) return;
      final state = info?['state'] as String? ?? 'device';
      final elapsed = info?['elapsed'] as int? ?? 0;
      final db = info?['reduction'] as int? ?? -1;
      final matched = info?['matchedMs'] as int?;
      final delay = info?['delayMs'] as int? ?? -1;
      final mode = info?['bluetooth'] == true ? '蓝牙音箱' : '普通音箱';
      final detail = matched == null
          ? ''
          : '\n匹配到 ${(matched / 1000).toStringAsFixed(2)} 秒回声'
              '${matched >= 200 && delay >= 0 ? '，延迟约 $delay 毫秒' : ''}。';
      final tip = matched != null && matched < 200
          ? '匹配时间太短。请核对音箱和麦克风，蓝牙外放可手选「蓝牙音箱」。'
          : db <= 2
          ? '这次几乎没压下去。请暂停其他声音，让麦克风离音箱远一点再试。'
          : '数值也包含环境声，请以回听为准。';
      if (_state != state || _elapsed != elapsed) {
        setState(() {
          _state = state;
          _elapsed = elapsed;
          _micOnly = info?['micOnly'] == true || _micOnly;
          _level = info?['level'] as int? ?? 0;
          _summary = widget.room.settings.microphoneGainPercent == 0
              ? '麦克风音量是 0%，处理后会是静音。请调高后再试。'
              : info?['clipped'] == true
              ? '录音有爆音，请调低外放音量或把麦克风移远再测。'
              : info?['quiet'] == true
              ? '几乎没录到声音，请检查麦克风和音箱后再测。'
              : _micOnly
              ? '本次只试听麦克风。使用音箱时可手选对应的外放模式再测回声。'
              : info?['weakReference'] == true
              ? '音箱声太轻或没有读到播放参照，无法判断消回声效果。先听原声，再核对输出设备。'
              : db < 0
              ? '没有稳定识别到回声。先听处理前，确认音箱声有没有被录进去。'
              : '$mode · 前 5 秒整体声音降低约 $db dB。$detail\n$tip';
        });
      }
      if (const [
        'preparing',
        'recording',
        'processing',
        'ready',
        'raw',
        'filtered',
      ].contains(state)) {
        _schedule(revision);
      }
    } catch (_) {
      if (!_current(revision)) return;
      setState(() => _state = 'device');
      await _discard();
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress =
        _state == 'recording' || _state == 'raw' || _state == 'filtered';
    final title = switch (_state) {
      'check' => '正在确认设备…',
      'intro' when _micOnly => '试麦时请正常说话',
      'intro' => '先听 5 秒，再一起说 5 秒',
      'preparing' => '正在准备测试人声，请先保持安静',
      'recording' when _micOnly => '请按平时的音量说话',
      'recording' when _elapsed < 5000 => '先别说话，让音箱自己响',
      'recording' => '现在跟着说「一、二、三、四、五」',
      'processing' => '录音已停止，正在处理…',
      'ready' => '录音已停止，可以对比了',
      'raw' => '正在播放处理前的原声',
      'filtered' => '正在播放处理后的声音',
      'headphones' => '识别为耳机。使用音箱时，请手选对应的外放模式。',
      'speech' => '无法生成测试人声，请检查 Windows 的语音包。',
      'idle' || 'expired' => '录音已清空',
      _ => '无法使用所选设备，请检查麦克风权限、音箱和设备连接。',
    };
    return PopScope(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _invalidate();
      },
      child: AlertDialog(
        backgroundColor: nightPanel,
        title: const Row(
          children: [
            SoundGlyph(),
            SizedBox(width: 12),
            Expanded(child: Text('单人回听测试')),
          ],
        ),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_devices.isNotEmpty) ...[
                Text(_devices, style: const TextStyle(color: starlight)),
                const SizedBox(height: 14),
              ],
              Text(
                title,
                style: const TextStyle(
                  color: dreamMint,
                  fontWeight: FontWeight.bold,
                  fontSize: 18,
                ),
              ),
              const SizedBox(height: 12),
              if (_state == 'recording') ...[
                Text('麦克风输入'),
                LinearProgressIndicator(
                  value: (_level / 6000).clamp(0.0, 1.0),
                  color: _level > 22000 ? Colors.amber : dreamMint,
                ),
                const SizedBox(height: 12),
              ],
              if (progress) ...[
                LinearProgressIndicator(
                  value: (_elapsed / 10000).clamp(0.0, 1.0),
                  color: dreamMint,
                ),
                const SizedBox(height: 6),
                Text('${(10 - _elapsed ~/ 1000).clamp(0, 10)} 秒后结束'),
              ],
              if (_state == 'intro') ...[
                const Text('用平时的外放音量，暂停其他播放。点开始后会临时使用麦克风约 10 秒，频道里的闭麦选择不变。'),
                const SizedBox(height: 12),
                const Text('沿用通话的麦克风音量和声音处理设置。耳机只试麦克风，音箱还会测试回声。这里不测试网络和语音编码。'),
              ],
              if (_state == 'ready') ...[
                Text(_summary),
                const SizedBox(height: 12),
                if (!_micOnly)
                  const Text('前半段听音箱声是否变轻，后半段听自己说话是否清晰、连贯。'),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _play(false),
                      icon: const Icon(Icons.play_arrow),
                      label: const Text('听处理前'),
                    ),
                    FilledButton.icon(
                      onPressed: () => _play(true),
                      icon: const Icon(Icons.play_arrow),
                      label: const Text('听处理后'),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 18),
              const Text(
                '只留在本机内存，不上传。关闭窗口或等待 3 分钟后清空。',
                style: TextStyle(color: starlight, fontSize: 13),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _close,
            child: Text(progress || _state == 'preparing' ? '停止并清空' : '关闭并清空'),
          ),
          if (_state == 'intro')
            FilledButton(onPressed: _start, child: const Text('开始测试'))
          else if (const [
            'ready',
            'device',
            'speech',
            'expired',
            'idle',
          ].contains(_state))
            TextButton(onPressed: _checkDevices, child: const Text('重新测试')),
        ],
      ),
    );
  }
}
