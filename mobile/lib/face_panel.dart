import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'robot_client.dart';
import 'robot_links.dart';

class FacePanel extends StatefulWidget {
  const FacePanel({super.key, required this.client, required this.shell});
  final RobotClient client;
  final RobotSsh shell;

  @override
  State<FacePanel> createState() => _FacePanelState();
}

class _FacePanelState extends State<FacePanel> {
  static const _colors = {
    'white': (Colors.white, '白'),
    'red': (Colors.red, '红'),
    'green': (Colors.green, '绿'),
    'blue': (Colors.blue, '蓝'),
    'yellow': (Colors.yellow, '黄'),
    'cyan': (Colors.cyan, '青'),
    'magenta': (Colors.purpleAccent, '品红'),
  };
  FaceLights? _lights;
  late final Timer _timer;
  String _color = 'white';
  double _brightness = 0.6;
  bool _reading = false, _writing = false;
  String? _status = '正在读取 M4 脸板…';

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_reading || _writing) return;
    _reading = true;
    try {
      final lights = await widget.shell.readFaceLights();
      if (!mounted) return;
      setState(() {
        _lights = lights;
        _status = lights == null ? '未识别到 M4 脸板' : null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _lights = null;
          _status = '无法读取 M4 灯态，请检查 SSH 连接';
        });
      }
    } finally {
      _reading = false;
    }
  }

  Future<void> _flash(bool on) async {
    if (_writing || widget.client.ssh != widget.shell) return;
    setState(() => _writing = true);
    try {
      await widget.client.setFlashlight(on, _color, _brightness);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('$error')));
    } finally {
      if (mounted) setState(() => _writing = false);
    }
    if (mounted) await _refresh();
  }

  static String _headPose(Map<String, dynamic>? sample) {
    final q = sample?['quat'];
    if (q is! List || q.length != 4 || q.any((v) => v is! num || !v.isFinite)) {
      return '等待头部 IMU';
    }
    final [w, x, y, z] = q.cast<num>();
    final roll = math.atan2(2 * (w * x + y * z), 1 - 2 * (x * x + y * y));
    final pitch = math.asin((2 * (w * y - z * x)).clamp(-1, 1));
    final yaw = math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z));
    String degrees(double radians) => '${(radians * 180 / math.pi).round()}°';
    String vector(String key) =>
        (sample?[key] as List?)
            ?.whereType<num>()
            .map((v) => v.toStringAsFixed(1))
            .join(' / ') ??
        '—';
    return '横滚 ${degrees(roll)}  俯仰 ${degrees(pitch)}  相对偏航 ${degrees(yaw)}'
        '\n角速度 ${vector('gyro')} rad/s'
        '\n加速度 ${vector('accel')} m/s²';
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const labels = ['底段电量', '中段电量', '顶段电量', '视频', '运行', '网络和手柄', '补光'];
    final lamps = _lights?.lamps;
    final d7 = lamps != null && lamps.length == labels.length
        ? lamps.last
        : null;
    final available = d7 != null && d7.state != 'unknown' && !_writing;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('M4 脸板', style: Theme.of(context).textTheme.titleLarge),
            if (_status != null) Text(_status!),
            if (lamps != null)
              Wrap(
                spacing: 6,
                children: [
                  for (var i = 0; i < lamps.length && i < labels.length; i++)
                    Chip(
                      avatar: Icon(
                        Icons.circle,
                        size: 12,
                        color: _colors[lamps[i].color]?.$1 ?? Colors.grey,
                      ),
                      label: Text(
                        'D${i + 1} ${labels[i]} · ${switch (lamps[i].state) {
                          'steady' => '亮',
                          'blink' => '闪烁',
                          'off' => '灭',
                          _ => '未知',
                        }}',
                      ),
                    ),
                ],
              ),
            if (d7 != null && d7.state != 'unknown') ...[
              Row(
                children: [
                  DropdownButton<String>(
                    value: _color,
                    onChanged: !available
                        ? null
                        : (v) => setState(() => _color = v!),
                    items: [
                      for (final entry in _colors.entries)
                        DropdownMenuItem(
                          value: entry.key,
                          child: Text(entry.value.$2),
                        ),
                    ],
                  ),
                  Expanded(
                    child: Slider(
                      value: _brightness,
                      min: .01,
                      max: 1,
                      label: '${(_brightness * 100).round()}%',
                      onChanged: !available
                          ? null
                          : (v) => setState(() => _brightness = v),
                    ),
                  ),
                  Text('${(_brightness * 100).round()}%'),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: available ? () => _flash(true) : null,
                    child: const Text('点亮'),
                  ),
                  TextButton(
                    onPressed: available ? () => _flash(false) : null,
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ],
            const Divider(),
            ListenableBuilder(
              listenable: widget.client,
              builder: (context, _) => Text(_headPose(widget.client.headImu)),
            ),
          ],
        ),
      ),
    );
  }
}
