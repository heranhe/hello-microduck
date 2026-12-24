import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'robot_links.dart';

class RobotVideo extends StatefulWidget {
  const RobotVideo({
    super.key,
    required this.link,
    required this.host,
    required this.firmwareRotation,
  });

  final MediadLink link;
  final String host;
  final int firmwareRotation;

  @override
  State<RobotVideo> createState() => _RobotVideoState();
}

class _RobotVideoState extends State<RobotVideo> {
  final _renderer = RTCVideoRenderer();
  StreamSubscription<MediaStream?>? _video;
  late final Future<void> _initializing;
  Future<void> _binding = Future.value();
  int? _rotation;
  String? _error;
  String get _key => 'camera_rotation.${widget.host}';
  int get _angle => _rotation ?? widget.firmwareRotation;

  @override
  void initState() {
    super.initState();
    _initializing = _renderer.initialize();
    _video = widget.link.videoChanged.listen(_show);
    _show(widget.link.video);
    unawaited(_loadRotation());
  }

  Future<void> _loadRotation() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rotation = prefs.getInt(_key);
      if (mounted &&
          _rotation == null &&
          const [0, 90, 180, 270].contains(rotation)) {
        setState(() => _rotation = rotation);
      }
    } catch (_) {}
  }

  Future<void> _rotate() async {
    final next = (_angle + 90) % 360;
    setState(() => _rotation = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_key, next);
    } catch (_) {}
  }

  void _show(MediaStream? stream) {
    _binding = _binding.then((_) async {
      try {
        await _initializing;
        if (mounted) await _renderer.setSrcObject(stream: stream);
      } catch (_) {
        if (mounted) setState(() => _error = '无法显示视频');
      }
    });
  }

  @override
  void dispose() {
    unawaited(_video?.cancel());
    unawaited(
      _binding.then((_) => _renderer.dispose()).catchError((Object _) {}),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: ColoredBox(
        color: const Color(0xff202123),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ValueListenableBuilder<RTCVideoValue>(
              valueListenable: _renderer,
              builder: (context, frame, _) {
                if (_error != null || !frame.renderVideo) {
                  return Center(
                    child: Text(
                      _error ?? '等待摄像头画面…',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  );
                }
                return RotatedBox(
                  quarterTurns: _angle ~/ 90,
                  child: RTCVideoView(_renderer),
                );
              },
            ),
            Positioned(
              right: 6,
              bottom: 6,
              child: IconButton.filledTonal(
                key: const Key('video-rotate'),
                tooltip: '顺时针旋转 90°，当前 $_angle°',
                onPressed: _rotate,
                icon: const Icon(Icons.rotate_right_rounded, size: 20),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
