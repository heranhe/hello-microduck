// kissqy/Microduck-kissqy 固件自带的两条局域网通道（不需要在机器人上部署任何东西）：
//
// 1. WebRTC（mediad）：信令服务器在机器人上 ws://<ip>:8443，局域网内不需要外网。
//    流程照固件自带网页客户端 mediad/webclient/index.html：
//    welcome → list → startSession(peerId) → sessionStarted → 机器人发 offer，我们回 answer → 交换 ICE；
//    `control` 数据通道由机器人创建（我们只接收），每条消息是一个 JSON-RPC 对象。
//    摇杆等连续意图用“只发不等”的方式（照样带 id，回复直接丢弃），robot.state 以通知推送。
// 2. SSH（与 kissqy 中控相同）：radxa@<ip>，
//    - robotd 的 unix socket（/run/robotd.sock）：每次连接一个请求一行 JSON，读一行回复——标定 busCommand / busStatus、
//      行走/轮滑 setMode 这类 WebRTC 不放行的方法走这里；
//    - 切换运动 / 标定模式：sudo -S -p '' -- /bin/bash /opt/robot/feetech-ft5-r5/service.sh enable|disable，
//      sudo 密码走标准输入（console/service_control.py 的做法）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'device_profile.dart';
import 'duck_ble.dart' show DuckLink, DuckRpcError;

const mediadSignallingPort = 8443;
const robotdSocket = '/run/robotd.sock';
const serviceScript = '/opt/robot/feetech-ft5-r5/service.sh';
const defaultSshUser = 'radxa';

/// 把用户填的地址整理成主机名：去掉 http://、端口和路径。
String normalizeHost(String input) {
  var s = input.trim();
  final scheme = s.indexOf('://');
  if (scheme >= 0) s = s.substring(scheme + 3);
  if (s.contains('@')) s = s.substring(s.lastIndexOf('@') + 1);
  s = s.split('/').first;
  if (s.startsWith('[')) return s; // IPv6 原样
  return s.split(':').first;
}

// ── 控制通道上的 JSON-RPC（与传输无关，可单测）────────────────────────────────

class ControlRpc {
  final void Function(String text) send;
  final _pending = <int, Completer<dynamic>>{};
  final _notifications = StreamController<Map<String, dynamic>>.broadcast();
  var _nextId = 1;
  ControlRpc(this.send);

  /// 机器人推来的通知（robot.state、tof.frame、media.video …）。
  Stream<Map<String, dynamic>> get notifications => _notifications.stream;

  void onMessage(String text) {
    final Object? msg;
    try {
      msg = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (msg is! Map) return;
    final id = msg['id'];
    if (id == null) {
      _notifications.add(msg.cast<String, dynamic>());
      return;
    }
    final waiter = id is int ? _pending.remove(id) : null;
    if (waiter == null) return; // “只发不等”的回复
    final error = msg['error'];
    if (error is Map) {
      waiter.completeError(
        DuckRpcError('${error['message'] ?? '机器人拒绝了请求'}', error['code'] as int?),
      );
    } else {
      waiter.complete(msg['result']);
    }
  }

  Future<dynamic> call(String method, [Map<String, dynamic>? params]) async {
    final id = _nextId++;
    final waiter = Completer<dynamic>();
    unawaited(waiter.future.then<void>((_) {}, onError: (_) {}));
    _pending[id] = waiter;
    send(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params ?? {}}));
    try {
      return await waiter.future.timeout(const Duration(seconds: 10));
    } on TimeoutException {
      throw DuckRpcError('机器人没有回应（$method）');
    } finally {
      _pending.remove(id);
    }
  }

  /// 连续意图（摇杆、头部、姿态、嘴）：只发不等。
  void tell(String method, Map<String, dynamic> params) {
    send(jsonEncode({'jsonrpc': '2.0', 'id': _nextId++, 'method': method, 'params': params}));
  }

  void failAll(Object error) {
    for (final w in _pending.values) {
      if (!w.isCompleted) w.completeError(error);
    }
    _pending.clear();
  }

  Future<void> dispose() => _notifications.close();
}

// ── mediad 信令状态机（与 WebRTC 实现无关，可单测）────────────────────────────

/// 信令里需要 WebRTC 去做的事。
abstract class PeerActions {
  /// 收到机器人的 offer：设置远端描述并生成 answer 的 SDP。
  Future<String> answer(String offerSdp);
  Future<void> addIce(String candidate, int? sdpMLineIndex, String? sdpMid);
}

class SignallingMachine {
  final void Function(Map<String, dynamic> msg) send;
  final PeerActions peer;
  String? sessionId;
  String? producerMeta;
  bool _starting = false;
  final _failure = Completer<String>();
  SignallingMachine(this.send, this.peer);

  /// 信令层面无法继续时给出原因（没有生产者、会话被结束等）。
  Future<String> get failure => _failure.future;

  void _fail(String why) {
    if (!_failure.isCompleted) _failure.complete(why);
  }

  Future<void> onMessage(Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case 'welcome':
        send({'type': 'list'});
      case 'list':
        if (sessionId != null || _starting) return;
        final producers = (msg['producers'] as List? ?? const []).whereType<Map>().toList();
        if (producers.isEmpty) {
          _fail('机器人的视频服务（mediad）还没就绪：开机约 1 分钟后再试');
          return;
        }
        _starting = true;
        producerMeta = jsonEncode(producers.first['meta'] ?? {});
        // 不带 offer：由机器人发 offer，我们回 answer（webrtcsink 的方向）
        send({'type': 'startSession', 'peerId': producers.first['id']});
      case 'sessionStarted':
        sessionId = msg['sessionId'] as String?;
      case 'peer':
        if (msg['sessionId'] != sessionId) return;
        final sdp = msg['sdp'];
        if (sdp is Map && sdp['type'] == 'offer') {
          final answer = await peer.answer(sdp['sdp'] as String);
          send({
            'type': 'peer',
            'sessionId': sessionId,
            'sdp': {'type': 'answer', 'sdp': answer},
          });
        }
        final ice = msg['ice'];
        if (ice is Map && ice['candidate'] is String) {
          await peer.addIce(
            ice['candidate'] as String,
            (ice['sdpMLineIndex'] as num?)?.toInt(),
            ice['sdpMid'] as String?,
          );
        }
      case 'endSession':
        sessionId = null;
        _starting = false;
        _fail('机器人结束了会话（可能另一台设备正在控制它）');
      case 'error':
        _fail('信令错误：${msg['details'] ?? msg['message'] ?? msg}');
    }
  }

  /// 本地 ICE 候选发给机器人。
  void localIce(String candidate, int? sdpMLineIndex) {
    if (sessionId == null) return;
    send({
      'type': 'peer',
      'sessionId': sessionId,
      'ice': {'candidate': candidate, 'sdpMLineIndex': sdpMLineIndex},
    });
  }
}

// ── 局域网链路接口（WebRTC 实现它；测试可注入替身）──────────────────────────

abstract class LanLink implements DuckLink {
  /// 机器人推来的通知（robot.state、tof.frame …）。
  Stream<Map<String, dynamic>> get notifications;

  /// 连续意图：只发不等。
  void tell(String method, Map<String, dynamic> params);
}

// ── WebRTC 实现 ───────────────────────────────────────────────────────────────

class MediadLink implements LanLink, PeerActions {
  final WebSocket _ws;
  final RTCPeerConnection _pc;
  late final SignallingMachine _signalling;
  late final ControlRpc rpc;
  RTCDataChannel? _control;
  final _closed = Completer<void>();
  final _ready = Completer<void>();

  /// 机器人摄像头的视频流（有的话）。
  MediaStream? video;
  final _videoChanged = StreamController<MediaStream?>.broadcast();
  Stream<MediaStream?> get videoChanged => _videoChanged.stream;

  MediadLink._(this._ws, this._pc) {
    rpc = ControlRpc((text) {
      final dc = _control;
      if (dc != null && dc.state == RTCDataChannelState.RTCDataChannelOpen) {
        dc.send(RTCDataChannelMessage(text));
      }
    });
    _signalling = SignallingMachine((m) => _ws.add(jsonEncode(m)), this);
  }

  /// 连接机器人的 mediad：WebSocket 信令 → WebRTC → 等 `control` 数据通道打开。
  static Future<MediadLink> connect(String host, {Duration timeout = const Duration(seconds: 15)}) async {
    final WebSocket ws;
    try {
      ws = await WebSocket.connect('ws://$host:$mediadSignallingPort')
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      throw DuckRpcError('连不上 $host 的 $mediadSignallingPort 端口：确认 IP 正确、手机和 MicroDuck 在同一网络');
    }
    // 局域网直连：不需要 STUN / TURN
    final pc = await createPeerConnection({'iceServers': <Map<String, dynamic>>[], 'sdpSemantics': 'unified-plan'});
    final link = MediadLink._(ws, pc);
    link._wire();
    try {
      await Future.any([
        link._ready.future,
        link._signalling.failure.then((why) => throw DuckRpcError(why)),
      ]).timeout(timeout);
    } on TimeoutException {
      await link.close();
      throw const DuckRpcError('WebRTC 连接超时：确认手机和 MicroDuck 在同一网络');
    } catch (_) {
      await link.close();
      rethrow;
    }
    return link;
  }

  void _wire() {
    _ws.listen(
      (data) {
        if (data is! String) return;
        final Object? msg;
        try {
          msg = jsonDecode(data);
        } catch (_) {
          return;
        }
        if (msg is Map) unawaited(_signalling.onMessage(msg.cast<String, dynamic>()));
      },
      onDone: _shutdown,
      onError: (_) => _shutdown(),
    );
    _pc.onIceCandidate = (c) {
      if (c.candidate != null) _signalling.localIce(c.candidate!, c.sdpMLineIndex);
    };
    _pc.onTrack = (event) {
      if (event.track.kind == 'video' && event.streams.isNotEmpty) {
        video = event.streams.first;
        _videoChanged.add(video);
      }
    };
    _pc.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _shutdown();
      }
    };
    // 机器人创建数据通道，我们接收；自己开的通道不会被路由
    _pc.onDataChannel = (channel) {
      if (channel.label != 'control') return;
      _control = channel;
      channel.onMessage = (m) {
        if (!m.isBinary) rpc.onMessage(m.text);
      };
      channel.onDataChannelState = (s) {
        if (s == RTCDataChannelState.RTCDataChannelOpen && !_ready.isCompleted) _ready.complete();
        if (s == RTCDataChannelState.RTCDataChannelClosed) _shutdown();
      };
      if (channel.state == RTCDataChannelState.RTCDataChannelOpen && !_ready.isCompleted) {
        _ready.complete();
      }
    };
  }

  @override
  Future<String> answer(String offerSdp) async {
    await _pc.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
    final answer = await _pc.createAnswer({});
    await _pc.setLocalDescription(answer);
    return answer.sdp!;
  }

  @override
  Future<void> addIce(String candidate, int? sdpMLineIndex, String? sdpMid) =>
      _pc.addCandidate(RTCIceCandidate(candidate, sdpMid ?? '', sdpMLineIndex));

  @override
  Stream<Map<String, dynamic>> get notifications => rpc.notifications;

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) => rpc.call(method, params);

  @override
  void tell(String method, Map<String, dynamic> params) => rpc.tell(method, params);

  @override
  Future<void> get closed => _closed.future;

  void _shutdown() {
    if (_closed.isCompleted) return;
    rpc.failAll(const DuckRpcError('WebRTC 连接已断开'));
    _closed.complete();
  }

  @override
  Future<void> close() async {
    final sessionId = _signalling.sessionId;
    try {
      if (sessionId != null) _ws.add(jsonEncode({'type': 'endSession', 'sessionId': sessionId}));
      await _ws.close();
    } catch (_) {}
    try {
      await _control?.close();
      await _pc.close();
    } catch (_) {}
    _shutdown();
    await _videoChanged.close();
  }
}

// ── SSH（与 kissqy 中控相同的方式）──────────────────────────────────────────

/// robotd 单次请求：发一行 JSON（id 固定为 1），读一行回复。与传输无关，可单测。
Future<dynamic> robotdRequest(
  Stream<Uint8List> incoming,
  void Function(List<int> bytes) write,
  String method,
  Map<String, dynamic>? params,
) async {
  write(utf8.encode('${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params ?? {}})}\n'));
  final buffer = BytesBuilder(copy: false);
  await for (final chunk in incoming) {
    final newline = chunk.indexOf(0x0A);
    if (newline < 0) {
      buffer.add(chunk);
      if (buffer.length > 262144) throw const DuckRpcError('robotd 回复过长');
      continue;
    }
    buffer.add(chunk.sublist(0, newline));
    break;
  }
  final line = utf8.decode(buffer.takeBytes());
  if (line.isEmpty) throw const DuckRpcError('robotd 没有回复（可能正在重启）');
  final reply = jsonDecode(line) as Map;
  if (reply['id'] != 1) throw const DuckRpcError('robotd 回执无效');
  final error = reply['error'];
  if (error is Map) {
    if (error['code'] == -32601) {
      throw DuckRpcError('这台机器人的固件没有「$method」接口：标定和切模式只支持 kissqy 固件', -32601);
    }
    throw DuckRpcError('${error['message'] ?? '固件拒绝操作'}', error['code'] as int?);
  }
  final result = reply['result'];
  if (result is Map && result['accepted'] == false) {
    throw DuckRpcError('${result['reason'] ?? '固件拒绝操作'}');
  }
  return result;
}

/// sudo 失败时的人话（console/service_control.py 同样的判断）。
String? sudoFailure(int exitCode, String output, {required bool passwordGiven}) {
  if (exitCode == 0) return null;
  final lower = output.toLowerCase();
  if (lower.contains('no such file') && lower.contains('service.sh')) {
    return '机器人上没有 $serviceScript：标定和切模式只支持 kissqy 固件';
  }
  if (lower.contains('password is required') || lower.contains('a terminal is required')) {
    return '需要 Zero 的 sudo 密码';
  }
  if (passwordGiven && (lower.contains('incorrect password') || lower.contains('sorry, try again'))) {
    return 'Zero 的 sudo 密码不正确，请重新输入';
  }
  final detail = output.trim();
  return '服务操作失败：${detail.isEmpty ? '未返回原因' : detail.substring(detail.length > 600 ? detail.length - 600 : 0)}';
}

/// 机器人的 SSH 指纹和上次记住的不一样：可能重装过系统，也可能有人冒充这个 IP。
class HostKeyChanged extends DuckRpcError {
  final String endpoint;
  HostKeyChanged(this.endpoint)
    : super('$endpoint 的 SSH 指纹变了：如果你刚重装过它的系统可以信任新指纹，否则可能有人在冒充它，请不要输入密码');
}

/// 主机密钥校验：没记过就接受并记下，记过且一致就接受，不一致就拒绝。
class HostKeyCheck {
  final String? known;
  String? seen;
  bool changed = false;
  HostKeyCheck(this.known);

  bool verify(String type, Uint8List fingerprint) {
    seen = '$type ${fingerprint.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':')}';
    if (known == null || known == seen) return true;
    changed = true;
    return false;
  }
}

class RobotSsh {
  final SSHClient _client;
  final String password;
  RobotSsh._(this._client, this.password);

  /// 首次连接记住机器人的主机指纹；之后指纹不一致就在发送密码之前拒绝（抛出 [HostKeyChanged]）。
  static Future<RobotSsh> connect(
    String host,
    String password, {
    String user = defaultSshUser,
    int port = defaultSshPort,
    HostKeyStore hostKeys = const PrefsHostKeyStore(),
  }) async {
    final endpoint = port == defaultSshPort ? host : '$host:$port';
    final SSHSocket socket;
    try {
      socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 6));
    } catch (_) {
      throw DuckRpcError('连不上 $host 的 SSH（$port 端口）：请检查 IP、端口和网络连接');
    }
    final check = HostKeyCheck(await hostKeys.read(endpoint));
    final client = SSHClient(
      socket,
      username: user,
      onPasswordRequest: () => password,
      onVerifyHostKey: check.verify,
    );
    try {
      await client.authenticated.timeout(const Duration(seconds: 10));
    } catch (_) {
      client.close();
      if (check.changed) throw HostKeyChanged(endpoint);
      throw DuckRpcError('SSH 登录失败：请检查 $user 的密码');
    }
    if (check.known == null && check.seen != null) await hostKeys.write(endpoint, check.seen!);
    return RobotSsh._(client, password);
  }

  /// 通过 SSH 转发直接访问 robotd 的 unix socket（每次一个请求）。
  Future<dynamic> robotd(String method, [Map<String, dynamic>? params]) async {
    final channel = await _client.forwardLocalUnix(robotdSocket);
    try {
      return await robotdRequest(channel.stream, channel.sink.add, method, params)
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw DuckRpcError('robotd 没有回应（$method）');
    } finally {
      channel.close();
    }
  }

  /// 以 sudo 执行固件自带的管理脚本（切换运动 / 标定模式等）。
  Future<String> manage(List<String> args, {String? sudoPassword}) async {
    final pass = sudoPassword ?? password;
    final command = ["sudo", "-S", "-p", "''", "--", "/bin/bash", serviceScript, ...args].join(' ');
    final session = await _client.execute(command);
    session.stdin.add(utf8.encode('$pass\n'));
    await session.stdin.close();
    final out = StringBuffer();
    await Future.wait([
      session.stdout.cast<List<int>>().transform(utf8.decoder).forEach(out.write),
      session.stderr.cast<List<int>>().transform(utf8.decoder).forEach(out.write),
    ]).timeout(const Duration(seconds: 150));
    await session.done;
    final why = sudoFailure(session.exitCode ?? 1, '$out'.replaceAll(pass, '[已隐藏]'), passwordGiven: true);
    if (why != null) throw DuckRpcError(why);
    return '$out';
  }

  /// M4 uses Linux LED-class channels. Reading through SSH keeps the status
  /// available on cards with the native driver and no companion web service.
  Future<FaceLights?> readFaceLights() async {
    final output = await _client.run(_faceStatusCommand)
        .timeout(const Duration(seconds: 4));
    final value = jsonDecode(utf8.decode(output));
    if (value is! Map || value['installed'] != true) return null;
    return FaceLights(value['lights'] as List);
  }

  void close() => _client.close();
}

class FaceLights {
  FaceLights(List lights) : lamps = [
    for (final lamp in lights)
      (state: lamp['state'] as String, color: lamp['color'] as String?,
       level: (lamp['level'] as num?)?.toDouble()),
  ];

  final List<({String state, String? color, double? level})> lamps;
}

// Fixed read-only command. No address, password or value from the user enters the shell.
const _faceStatusCommand = r"""python3 - <<'PY_M4'
from pathlib import Path
import json
import re

root = Path('/sys/class/leds')
channels = (
    ('gr1:red', 'gr1:green'), ('green2:green',), ('green1:green',),
    ('cam:red',), ('gr2:red', 'gr2:green'), ('gb:green', 'gb:blue'),
    ('rgb:red', 'rgb:green', 'rgb:blue'),
)
colors = (None, 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white')
bits = {'red': 1, 'green': 2, 'blue': 4}

def lamp(names):
    states, levels, mask = set(), [], 0
    for name in names:
        node = root / ('face:' + name)
        try:
            maximum = int((node / 'max_brightness').read_text())
            value = int((node / 'brightness').read_text())
            trigger = re.search(r'\[([^\]]+)\]', (node / 'trigger').read_text())
            if not 0 <= value <= maximum or not maximum or not trigger:
                raise ValueError()
            selected = trigger[1]
            if selected not in ('timer', 'heartbeat', 'none', 'default-on'):
                raise ValueError()
        except (OSError, ValueError):
            return {'state': 'unknown'}
        levels.append(value / maximum)
        if selected in ('timer', 'heartbeat') or value:
            states.add('blink' if selected in ('timer', 'heartbeat') else 'steady')
            mask |= bits[name.rsplit(':', 1)[1]]
    if len(states) > 1:
        return {'state': 'unknown'}
    return {'state': next(iter(states), 'off'), 'color': colors[mask], 'level': max(levels)}

print(json.dumps({
    'installed': any((root / ('face:' + channel) / 'brightness').is_file()
                     for group in channels[:6] for channel in group),
    'lights': [lamp(group) for group in channels],
}))
PY_M4
""";
