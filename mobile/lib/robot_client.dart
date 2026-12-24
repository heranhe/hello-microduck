import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'device_profile.dart';
import 'duck_ble.dart';
import 'robot_links.dart';

import 'package:flutter/foundation.dart';

/// 机器人上能执行的一个动作（robot.skills）：技能表里的条目（含用户导入的 .onnx）或固件内置动作。
class RobotSkill {
  final String name;
  final String? path;
  final double? duration;
  final bool builtIn;
  const RobotSkill(this.name, {this.path, this.duration, this.builtIn = false});

  factory RobotSkill.fromJson(Map<String, dynamic> j) => RobotSkill(
    j['name'] as String,
    path: j['path'] as String?,
    duration: (j['duration'] as num?)?.toDouble(),
    builtIn: j['built_in'] == true,
  );
}

/// 演示设备的动作表：官方固件默认带的 5 个动作。
const demoSkills = [
  RobotSkill('roulade'),
  RobotSkill('kick_left'),
  RobotSkill('kick_right'),
  RobotSkill('ground_pick', builtIn: true),
  RobotSkill('sit_toggle', builtIn: true),
];

/// Old firmware can omit target counts. A valid range still needs an ST
/// ranging status when the producer supplies status bytes.
List<int?> tofRanges(Map frame) {
  final distances = frame['distance_mm'];
  if (distances is! List) return const [];
  final status = frame['status'];
  final counts = frame['target_count'];
  return [
    for (var i = 0; i < distances.length; i++)
      if (distances[i] is int && distances[i] > 0 &&
          (status is! List || status.isEmpty ||
              (status.length == distances.length && (status[i] == 5 || status[i] == 9))) &&
          (counts is! List || counts.length != distances.length || counts[i] != 0))
        distances[i] as int
      else
        null,
  ];
}

enum DuckBehavior {
  explore('robot.autonomous'),
  laser('robot.laserTrack');

  const DuckBehavior(this.method);
  final String method;
}

class RobotClient extends ChangeNotifier {
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3);
  String address = '', token = '', session = '', message = '';
  bool demo = false, busy = false, _polling = false, _disposed = false;
  int _seq = 0, _generation = 0, _holdGeneration = 0;
  DateTime? received;
  Map<String, dynamic> snapshot = {};
  Timer? _pollTimer, _holdTimer, _quackTimer;
  bool holding = false;
  // 头部 / 姿态是连续目标：同一时间只有一个请求在途，期间只保留最新值，避免乱序被网关按序号丢弃
  final Map<String, Map<String, dynamic>> _latest = {};
  final Set<String> _inFlight = {};

  /// 网关 /stream 推来的实时关节角（弧度，MJCF 约定）；超过 500 ms 没有新帧就置空，
  /// 3D 模型直接监听它（不重建整页），置空时退回快照里的关节角。
  final ValueNotifier<Map<String, double>?> pushedJoints = ValueNotifier(null);
  WebSocket? _ws;
  Timer? _wsRetry, _pushWatch;
  DateTime? _pushAt;
  bool _streamWanted = false;

  /// 机器人上报的动作列表；null 表示还没读到（不能当成“没有动作”）。
  List<RobotSkill>? skills;
  bool loadingSkills = false;

  // 官方双摇杆状态与三大摇杆模式：
  // 'drive': 行走移动（左摇杆前后 vx + 左右横移 vy，右摇杆左右转向 vyaw）
  // 'head' : Y · 头部模式（左摇杆俯仰/转头，右摇杆颈部俯仰/头部侧倾）
  // 'pose' : B · 身体姿态（左摇杆蹲起高度 z，右摇杆机身俯仰 pitch / 侧倾 roll）
  String stickMode = 'drive';
  double headLimitRad = 1.0; // 官方三档头部幅度：2.5 / 1.0 / 0.5 rad
  String driveSubMode = 'walk'; // 'walk' 行走 | 'roller' 轮滑
  double stickLx = 0.0, stickLy = 0.0, stickRx = 0.0, stickRy = 0.0;
  double _holdVx = 0.0, _holdVy = 0.0, _holdVyaw = 0.0;

  bool get connected => session.isNotEmpty;
  bool get fresh =>
      received != null &&
      // 蓝牙约 1.5 秒读一次状态，放宽到 4 秒
      DateTime.now().difference(received!).inMilliseconds <
          (viaBle ? 4000 : 1500) &&
      snapshot['fresh'] == true;

  // ── 蓝牙模式（固件 btd）──────────────────────────────────────────────────
  // 只做固件允许走蓝牙的事：状态 / 电量、站起、启动或停用策略、读动作表和执行动作、重启舵机。
  // 摇杆、叫声、卸力、停止、关机、行走/轮滑切换、标定被 btd 的路由表拒绝，见 [bleRefusal]。
  DuckLink? ble;
  String? bleName;
  DateTime? _blePolledAt;

  /// 蓝牙上拿不到 robot.state，策略状态由 App 按回执记录（与手柄 padd 的做法一致）：
  /// 第一次 Start 是站起（robot.init），之后每次切换策略。
  bool bleHomed = false, bleRunning = false;
  /// 只有蓝牙（没有局域网通道）时为 true；两条都连着时局域网优先。
  bool get viaBle => ble != null && rtc == null;

  // ── 局域网模式（kissqy 固件自带：WebRTC + SSH，不需要部署网关）────────────────
  LanLink? rtc;

  /// 建立局域网链路的方式；默认 WebRTC（mediad），测试可替换。
  static Future<LanLink> Function(String host) lanConnector = MediadLink.connect;
  RobotSsh? ssh;
  Future<RobotSsh>? _sshConnecting;
  String? lanHost;

  /// SSH 主机指纹的存取；测试可换成内存版。
  HostKeyStore hostKeys = const PrefsHostKeyStore();

  /// 机器人上报的协议版本（hello）；没握手成功时为 null。
  int? firmwareApi;

  /// 用户希望保持局域网连接（连上过且没主动断开）：断线时据此自动重连。
  bool _wantLan = false;
  int _lanRequest = 0;
  int? _reconnectingRequest;

  /// 局域网断了、正在后台重连：界面留在主页（控制被禁用），而不是跳回连接页。
  bool reconnecting = false;
  /// Zero 的 SSH 密码（radxa 用户；sudo 也用它）。只在内存里，标定 / 切模式 / 轮滑切换时才用。
  String? sshPassword;
  int sshPort = defaultSshPort;
  Map<String, dynamic>? _rtcState, _rtcHealth, _rtcTof, _sshBus;
  DateTime? _rtcStateAt, _rtcHealthAt, _rtcTofAt, _sshBusAt;
  StreamSubscription<Map<String, dynamic>>? _rtcNotes;
  bool get viaLan => rtc != null;
  bool get supportsV360 => viaLan && (firmwareApi ?? 0) >= 67;
  int? videoRotation;
  Map<String, dynamic>? _headImu;
  DateTime? _headImuAt;
  Map<String, dynamic>? get headImu =>
      viaLan && _headImuAt != null &&
          DateTime.now().difference(_headImuAt!).inMilliseconds < 1500
      ? _headImu : null;

  DuckBehavior? get activeBehavior => !viaLan ? null
      : robotState?['autonomous'] == true ? DuckBehavior.explore
      : robotState?['laser'] is Map ? DuckBehavior.laser : null;
  bool get pickedUp => (robotState?['safety'] as Map?)?['picked_up'] == true;
  bool behaviorPending = false;
  int _behaviorRequest = 0;
  bool get canStartBehavior => supportsV360 && canDrive && !behaviorPending &&
      driveSubMode == 'walk' && activeBehavior == null &&
      robotState?['soccer'] == null && !pickedUp &&
      (robotState?['safety'] as Map?)?['fallen'] != true;

  Future<void> setBehavior(DuckBehavior? behavior) async {
    final link = rtc;
    if (link == null || !supportsV360) return;
    if (behavior != null && (!canStartBehavior ||
        (behavior == DuckBehavior.laser && (!policyRunning || limp != false)))) {
      return;
    }
    final request = ++_behaviorRequest;
    release();
    behaviorPending = true;
    changed();
    bool stillCurrent() => rtc == link && request == _behaviorRequest;
    try {
      final targets = behavior == null ? DuckBehavior.values : [behavior];
      await Future.wait(targets.map((item) async {
        final result = await link.call(item.method, {'active': behavior != null});
        if (result is! Map || result['accepted'] != true) {
          throw DuckRpcError(result is Map
              ? '${result['reason'] ?? '固件未确认指令'}' : '固件未确认指令');
        }
      }));
      if (stillCurrent()) message = '指令已确认，等待运行状态更新';
    } catch (error) {
      if (stillCurrent()) report(error);
    } finally {
      if (stillCurrent()) {
        behaviorPending = false;
        changed();
      }
    }
  }

  Future<void> setFlashlight(bool on, String color, double brightness) async {
    final link = rtc;
    if (link == null || !supportsV360) throw const DuckRpcError('请重新连接机器人');
    // Direct local IPC also works while robotd is in commissioning mode.
    final shell = ssh;
    if (shell == null) throw const DuckRpcError('读取 M4 需要 SSH 连接');
    final result = await shell.robotd('robot.flashlight', {
      'on': on,
      if (on) 'color': color,
      if (on) 'brightness': brightness,
    });
    if (rtc != link || result is! Map || result['accepted'] != true) {
      throw DuckRpcError(result is Map
          ? '${result['reason'] ?? '固件未确认补光指令'}' : '固件未确认补光指令');
    }
  }

  bool get needsSshPassword => ssh == null && (sshPassword ?? '').isEmpty;

  /// 用户选择别的连接方式后，丢弃还在等待的局域网连接结果。
  void cancelPendingLanConnection() {
    _lanRequest++;
    _wantLan = false;
  }

  bool _isCurrentLanRequest(int request) => !_disposed && request == _lanRequest;

  /// 通过 WebRTC 连接机器人（mediad，`ws://<ip>:8443`）。已有蓝牙连接时保留它作为后备。
  Future<void> connectLan(String host, {String? sshPassword, int? sshPort}) async {
    final h = normalizeHost(host);
    if (h.isEmpty) {
      throw Exception('请输入 MicroDuck 的 IP，例如 192.168.1.123');
    }
    final request = ++_lanRequest;
    _wantLan = false;
    try {
      final saved = sshPort == null ? await DeviceProfiles.load() : null;
      if (!_isCurrentLanRequest(request)) return;
      final port = sshPort ??
          (saved != null && saved.ip == h ? saved.sshPort : defaultSshPort);
      final (link, api) = await _openLan(h);
      if (!_isCurrentLanRequest(request)) {
        await link.close();
        return;
      }
      if (lanHost != h || this.sshPort != port || sshPassword?.isNotEmpty == true) {
        this.sshPassword = sshPassword?.isNotEmpty == true ? sshPassword : null;
      }
      this.sshPort = port;
      _wantLan = true;
      unawaited(DeviceProfiles.remember(ip: h, sshPort: port));
      await _attachLan(link, h, api);
    } catch (_) {
      if (_isCurrentLanRequest(request)) rethrow;
    }
  }

  /// 连上 mediad 并握手：固件协议太旧就拒绝（局域网也要检查，和蓝牙一致）。
  Future<(LanLink, int?)> _openLan(String host) async {
    final link = await lanConnector(host);
    int? api;
    try {
      final hello = await link.call('hello', {'api_version': appApiVersion});
      if (hello is Map && hello['api_version'] is int) api = hello['api_version'] as int;
    } catch (_) {
      // 握手失败不影响使用：只在明确读到旧版本时才拒绝
    }
    if (api != null && api < minRobotApiVersion) {
      await link.close();
      throw DuckRpcError('这只 MicroDuck 的固件太旧（协议 v$api，需要 v$minRobotApiVersion 以上），请先用电脑中控升级');
    }
    return (link, api);
  }

  void _closeSsh() {
    ssh?.close();
    ssh = null;
    _sshConnecting = null;
  }

  void _closeLan({LanLink? keep}) {
    final link = rtc;
    rtc = null;
    unawaited(_rtcNotes?.cancel());
    _rtcNotes = null;
    if (link != null && link != keep) {
      unawaited(link.close().catchError((Object _) {}));
    }
    _closeSsh();
  }

  void _leaveLan() {
    cancelPendingLanConnection();
    _closeLan();
    reconnecting = false;
    lanHost = null;
    sshPort = defaultSshPort;
    sshPassword = null;
    firmwareApi = null;
    pushedJoints.value = null;
  }

  Future<void> _attachLan(LanLink link, String h, int? api) async {
    _generation++;
    _closeLan(keep: link);
    rtc = link;
    lanHost = h;
    firmwareApi = api;
    videoRotation = null;
    _headImu = null;
    _headImuAt = null;
    behaviorPending = false;
    demo = false;
    reconnecting = false;
    session = 'lan';
    snapshot = {};
    received = null;
    pushedJoints.value = null;
    _rtcState = _rtcHealth = _rtcTof = null;
    _rtcStateAt = _rtcHealthAt = _rtcTofAt = null;
    message = '已通过 WebRTC 连接 $h（局域网直连，不经过网关）';
    _rtcNotes = link.notifications.listen(_onRtcNote);
    link.closed.then((_) {
      if (rtc != link) return;
      _closeSsh();
      rtc = null;
      unawaited(_rtcNotes?.cancel());
      _rtcNotes = null;
      pushedJoints.value = null;
      if (_wantLan && lanHost != null) {
        // 非主动断开：留在主页，后台重连（iOS 把 App 挂起后连接常会断）
        if (ble == null) {
          reconnecting = true;
          message = '连接中断，正在重连…';
        } else {
          session = 'ble';
          message = 'WebRTC 断开，已退回蓝牙模式，正在后台重连…';
        }
        changed();
        unawaited(_reconnectLan());
        return;
      }
      session = ble != null ? 'ble' : '';
      if (session.isEmpty) _pollTimer?.cancel();
      message = ble != null ? 'WebRTC 断开，已退回蓝牙模式' : 'WebRTC 连接已断开';
      changed();
    });
    _startPushWatch();
    // 20 Hz：3D 模型跟随实时关节角；降频在机器人端按订阅者单独做，不拖慢控制环
    unawaited(link.call('robot.subscribe', {'hz': 20}).catchError((_) => null));
    unawaited(link.call('tof.stream', {}).catchError((_) => null));
    if (supportsV360) {
      unawaited(link.call('head_imu.stream', {}).catchError((_) => null));
    }
    unawaited(link.call('media.video').then<void>((result) {
      if (rtc == link && result is Map) _readVideoRotation(result);
    }, onError: (Object _) {}));
    if (sshPassword != null) {
      final generation = _generation;
      unawaited(connectSsh().then<void>((_) {}, onError: (Object error) {
        if (generation != _generation || rtc != link || _disposed) return;
        sshPassword = null;
        report(error);
      }));
    }
    _startPolling();
    await poll();
    unawaited(loadSkills());
    unawaited(refreshDriveMode());
  }

  /// 断线后按 1、2、4、8、8、8 秒间隔重连；全部失败才回到连接页（或退回蓝牙）。
  Future<void> _reconnectLan() async {
    final request = _lanRequest;
    final host = lanHost;
    if (!_wantLan || host == null || rtc != null || _reconnectingRequest == request) return;
    _reconnectingRequest = request;
    try {
      for (var attempt = 0; attempt < 6; attempt++) {
        await Future<void>.delayed(Duration(seconds: math.min(1 << attempt, 8)));
        if (!_isCurrentLanRequest(request) || !_wantLan || rtc != null) return;
        try {
          final (link, api) = await _openLan(host);
          if (!_isCurrentLanRequest(request) || !_wantLan || rtc != null) {
            await link.close();
            return;
          }
          await _attachLan(link, host, api);
          return;
        } catch (_) {}
      }
      if (_isCurrentLanRequest(request) && _wantLan && rtc == null) {
        reconnecting = false;
        if (ble != null) {
          session = 'ble';
          message = '局域网连不上，先用蓝牙';
        } else {
          session = '';
          _pollTimer?.cancel();
          snapshot = {};
          received = null;
          message = '连接已断开：确认手机和 MicroDuck 在同一网络后重新连接';
        }
        changed();
      }
    } finally {
      if (_reconnectingRequest == request) _reconnectingRequest = null;
    }
  }

  /// 读机器人当前的驱动模式（walk / roller），让界面和确认弹窗跟实际一致。
  Future<void> refreshDriveMode() async {
    final r = rtc;
    if (r == null) return;
    try {
      final result = await r.call('robot.mode');
      final m = result is Map ? result['mode'] : null;
      if (rtc == r && (m == 'walk' || m == 'roller') && driveSubMode != m) {
        driveSubMode = m as String;
        changed();
      }
    } catch (_) {}
  }

  void _startPushWatch() {
    _pushWatch?.cancel();
    _pushWatch = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final at = _pushAt;
      if (pushedJoints.value != null &&
          (at == null || DateTime.now().difference(at).inMilliseconds > 500)) {
        pushedJoints.value = null;
      }
    });
  }

  void _readVideoRotation(Map video) {
    final rotate = video['rotate'];
    if (rotate is int && const [0, 90, 180, 270].contains(rotate) && videoRotation != rotate) {
      videoRotation = rotate;
      changed();
    }
  }

  void _onRtcNote(Map<String, dynamic> note) {
    final params = (note['params'] as Map?)?.cast<String, dynamic>();
    if (params == null) return;
    switch (note['method']) {
      case 'robot.state':
        _rtcState = params;
        _rtcStateAt = DateTime.now();
        final joints = params['joints'];
        if (joints is List && joints.length == robotJointNames.length) {
          _pushAt = DateTime.now();
          pushedJoints.value = {
            for (var i = 0; i < joints.length; i++)
              if (robotJointNames[i] != 'mouth' && joints[i] is num)
                robotJointNames[i]: (joints[i] as num).toDouble(),
          };
        }
      case 'media.video':
        _readVideoRotation(params);
      case 'head_imu.frame':
        _headImu = params;
        _headImuAt = DateTime.now();
      case 'tof.frame':
        _rtcTof = params;
        _rtcTofAt = DateTime.now();
    }
  }

  /// 标定、切换模式、行走/轮滑切换需要 SSH（与 kissqy 中控相同）。
  Future<RobotSsh> connectSsh() async {
    final existing = ssh;
    if (existing != null) return existing;
    final host = lanHost;
    if (host == null) throw Exception('请先通过局域网连接 MicroDuck');
    if ((sshPassword ?? '').isEmpty) throw Exception('需要 Zero 的 SSH 密码');
    final pending = _sshConnecting;
    if (pending != null) return pending;
    final attempt = _openSsh(host, sshPassword!, _generation);
    _sshConnecting = attempt;
    try {
      return await attempt;
    } finally {
      if (identical(_sshConnecting, attempt)) _sshConnecting = null;
    }
  }

  Future<RobotSsh> _openSsh(String host, String password, int generation) async {
    final client = await RobotSsh.connect(host, password, port: sshPort, hostKeys: hostKeys);
    if (_disposed || generation != _generation || rtc == null) {
      client.close();
      throw const DuckRpcError('局域网连接已结束');
    }
    ssh = client;
    changed();
    return client;
  }

  static bool _busFresh(Map<String, dynamic> bus) {
    final now = bus['updated_at_us'], at = (bus['last_sample'] as Map?)?['at_us'];
    return now is num && at is num && now - at >= 0 && now - at <= 500000;
  }

  /// 把 WebRTC / SSH 拿到的数据整理成和原网关快照一样的结构，界面无需区分来源。
  Future<Map<String, dynamic>> _lanSnapshot() async {
    final now = DateTime.now();
    int? age(DateTime? t) => t == null ? null : now.difference(t).inMilliseconds;
    if (rtc != null && (age(_rtcHealthAt) ?? 99999) > 2000) {
      try {
        _rtcHealth = (await rtc!.call('robot.health') as Map).cast<String, dynamic>();
        _rtcHealthAt = DateTime.now();
      } catch (_) {}
    }
    // robot.state 在推送说明 robotd 正在运动模式运行，不需要再经 SSH 读总线（标定页才需要）；
    // 状态帧停了（标定模式或刚切换）才每 400 ms 读一次总线状态
    final stateAge = age(_rtcStateAt);
    final stateLive = stateAge != null && stateAge < 1500;
    if (stateLive) {
      _sshBus = null;
    } else if (ssh != null && (age(_sshBusAt) ?? 99999) > 400) {
      try {
        _sshBus = (await ssh!.robotd('robot.busStatus') as Map).cast<String, dynamic>();
        _sshBusAt = DateTime.now();
      } catch (_) {
        _sshBus = null;
      }
    }
    final bus = <String, dynamic>{...?_sshBus};
    bus['mode'] ??= stateLive ? 'motion' : (mode.isEmpty ? 'motion' : mode);
    return {
      'fresh': stateLive || (_sshBus != null && _busFresh(_sshBus!)),
      'bus': bus,
      'channels': {
        if (_rtcState != null) 'state': {'data': _rtcState, 'age_ms': stateAge},
        if (_rtcHealth != null) 'health': {'data': _rtcHealth, 'age_ms': age(_rtcHealthAt)},
        if (_rtcTof != null) 'tof': {'data': _rtcTof, 'age_ms': age(_rtcTofAt)},
      },
    };
  }

  Future<dynamic> _sendLan(String action, Map<String, dynamic> p) async {
    final r = rtc!;
    Map<String, dynamic> pick(List<String> keys) => {
      for (final k in keys)
        if (p.containsKey(k)) k: p[k],
    };
    final dynamic result;
    switch (action) {
      // 连续意图：只发不等（机器人自带死人开关，指令一断就停）
      case 'move':
        r.tell('robot.move', pick(['vx', 'vy', 'vyaw']));
        return null;
      case 'head':
        r.tell('robot.head', pick(['neck_pitch', 'head_pitch', 'head_yaw', 'head_roll']));
        return null;
      case 'pose':
        r.tell('robot.pose', pick(['z', 'pitch', 'roll', 'active']));
        return null;
      case 'mouth':
        r.tell('robot.mouth', pick(['open']));
        return null;
      case 'sound':
        result = await r.call('robot.sound', pick(['tag', 'hold']));
      case 'do':
        result = await r.call('robot.do', pick(['skill']));
      case 'init':
        result = await r.call('robot.init');
      case 'enable':
        result = await r.call(
          'robot.enable',
          p['toggle'] == true ? {'on': false, 'toggle': true} : {'on': true},
        );
      case 'relax':
        result = await r.call('robot.relax');
      case 'stop':
        result = await r.call('robot.stop');
      case 'shutdown':
        result = await r.call('robot.shutdown');
      case 'reboot_motors':
        result = await r.call('robot.rebootMotors', {'ids': <int>[]});
      case 'load_policy':
        result = await r.call('robot.loadPolicy', pick(['slot', 'path']));
      // WebRTC 不放行的：经 SSH 直接访问 robotd（与 kissqy 中控相同）
      case 'drive_mode':
        result = await (await connectSsh()).robotd('robot.setMode', pick(['mode']));
      case 'joint':
        result = await (await connectSsh()).robotd('robot.busCommand', {
          'action': 'move',
          'id': p['id'],
          'position': p['position'],
          'duration_ms': 2000,
        });
      case 'capture':
        result = await (await connectSsh()).robotd('robot.busCommand', {
          'action': 'capture',
          ...pick(['id', 'angle_deg', 'min_deg', 'max_deg', 'direction']),
        });
      case 'mode':
        result = await _switchModeSsh(p['target'] as String);
      default:
        throw Exception('不支持的操作：$action');
    }
    if (result is Map && result['accepted'] == false) {
      throw Exception(result['reason'] ?? '固件拒绝操作');
    }
    return result;
  }

  /// 切换运动 / 标定模式：先卸力并确认扭矩已断开，再以 sudo 执行固件自带的 service.sh，
  /// 最后等新模式的总线反馈（与原网关、kissqy 中控的顺序一致）。
  Future<Map<String, dynamic>> _switchModeSsh(String target) async {
    final s = await connectSsh();
    try {
      await s.robotd('robot.relax');
    } catch (_) {
      // 标定模式下 robotd 也接 relax；失败时仍以总线反馈判断是否已卸力
    }
    var off = false;
    for (var i = 0; i < 20 && !off; i++) {
      try {
        final bus = (await s.robotd('robot.busStatus') as Map);
        off = bus['torque_state'] == 'off' && bus['torque_off_pending'] != true;
      } catch (_) {}
      if (!off) await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!off) throw Exception('未确认卸力，模式未切换');
    await s.manage([target == 'motion' ? 'enable' : 'disable']);
    for (var i = 0; i < 40; i++) {
      try {
        final bus = (await s.robotd('robot.busStatus') as Map).cast<String, dynamic>();
        if (bus['mode'] == target && _busFresh(bus)) {
          _sshBus = bus;
          _sshBusAt = DateTime.now();
          return {'mode': target, 'verified': true};
        }
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    throw Exception('切换命令已完成，但还没收到新模式的反馈');
  }

  /// 摇杆等连续控制只在局域网连接（网关 / 之后的 WebRTC）下可用。
  bool get canTeleop => canDrive && !viaBle;

  /// 通过蓝牙进入主页：沿用配对时已认证的连接。
  Future<void> connectBle(DuckLink link, String name, String? ip) async {
    _leaveLan();
    _generation++;
    ble = link;
    bleName = name;
    demo = false;
    session = 'ble';
    token = '';
    snapshot = {};
    received = null;
    skills = null;
    bleHomed = false;
    bleRunning = false;
    _blePolledAt = null;
    message = '已通过蓝牙连接 $name：可以站起、启动策略、做动作；摇杆、卸力和标定需要同一网络';
    link.closed.then((_) {
      if (ble != link) return;
      ble = null;
      if (rtc != null) {
        changed(); // 局域网还连着，照常使用
        return;
      }
      session = '';
      _pollTimer?.cancel();
      snapshot = {};
      received = null;
      message = '蓝牙连接已断开，请靠近 MicroDuck 后重新连接';
      changed();
    });
    changed();
    _startPolling();
    await poll();
    unawaited(loadSkills());
  }

  /// 蓝牙上被固件拒绝的操作，说明原因和替代做法。
  static String bleRefusal(String action) => switch (action) {
    'move' || 'head' || 'pose' =>
      '摇杆遥控需要手机和 MicroDuck 在同一网络；现在可以用实体手柄行走',
    'sound' || 'mouth' => '叫声需要同一网络连接',
    'relax' => '固件规定卸力不能通过蓝牙执行：请用手柄短按 Select，或连到同一网络',
    'shutdown' => '蓝牙不支持关机：请用手柄长按 Select 2 秒',
    'drive_mode' => '行走 / 轮滑切换请用手柄：长按 ↑ 3 秒',
    'mode' || 'joint' || 'capture' => '标定需要同一网络连接（SSH）',
    'load_policy' => '加载策略请在同一网络下操作',
    _ => '蓝牙模式下不支持这个操作',
  };

  Future<dynamic> _sendBle(String action, Map<String, dynamic> params) async {
    if (action == 'stop') return null; // 蓝牙上没有 stop；蓝牙模式本来就不发移动指令
    final (method, args) = switch (action) {
      'init' => ('robot.init', null),
      'enable' => (
        'robot.enable',
        params['toggle'] == true
            ? {'on': false, 'toggle': true}
            : {'on': true},
      ),
      'do' => ('robot.do', {'skill': params['skill']}),
      'reboot_motors' => ('robot.rebootMotors', {'ids': <int>[]}),
      _ => throw Exception(bleRefusal(action)),
    };
    final result = await ble!.call(method, args);
    if (result is Map && result['accepted'] == false) {
      throw Exception(result['reason'] ?? '固件拒绝操作');
    }
    if (action == 'init') {
      bleHomed = true;
      bleRunning = false;
    }
    if (action == 'enable') bleRunning = params['toggle'] == true ? !bleRunning : true;
    if (action == 'reboot_motors') {
      bleHomed = false; // 重启舵机会先卸力
      bleRunning = false;
    }
    return result;
  }
  Map<String, dynamic> get bus =>
      (snapshot['bus'] as Map?)?.cast<String, dynamic>() ?? {};
  String get mode => bus['mode'] ?? '';
  bool get canDrive => connected && fresh && mode == 'motion' && !busy;

  /// 运动模式下 robot.state 帧（10 Hz）；超过 1 秒未更新视为没有数据。
  Map<String, dynamic>? get robotState {
    final state = (snapshot['channels'] as Map?)?['state'] as Map?;
    if (state == null || state['age_ms'] is! num || state['age_ms'] >= 1000) {
      return null;
    }
    return (state['data'] as Map?)?.cast<String, dynamic>();
  }

  /// 本帧由哪个策略驱动：walk / stand 表示策略在运行，held 表示没有策略；未知时为 null。
  String? get policy => robotState?['policy'] as String?;
  bool? get limp => (robotState?['safety'] as Map?)?['limp'] as bool?;
  bool get policyRunning => policy == 'walk' || policy == 'stand';

  /// robot.health（网关每 2 秒读一次）：超过 6 秒没更新视为未知。
  Map<String, dynamic>? get health {
    final row = (snapshot['channels'] as Map?)?['health'] as Map?;
    if (row == null || row['age_ms'] is! num || row['age_ms'] > 6000) return null;
    return (row['data'] as Map?)?.cast<String, dynamic>();
  }

  /// 电量百分比，由固件按电池包换算；没读到时为 null（不能当成 0%）。
  double? get batteryPercent =>
      ((health?['battery'] as Map?)?['percent'] as num?)?.toDouble();
  double? get batteryVolts =>
      ((health?['battery'] as Map?)?['volts'] as num?)?.toDouble();

  /// 主控板（Radxa ZERO 3W，RK3566）SoC 温度 °C：各温区里最高的一个。
  double? get boardTempC => (health?['cpu_temp_c'] as num?)?.toDouble();

  /// 内核温控是否已在给 CPU 降频（固件 cpu_throttle：level > 0 或频率上限低于硬件最高）。
  /// 用它判断“过热”，而不是写死某个温度——阈值因主板和散热而异。
  bool get boardThrottled {
    final t = health?['cpu_throttle'];
    if (t is! Map) return false;
    final level = (t['level'] as num?) ?? 0;
    final khz = (t['khz'] as num?) ?? 0, maxKhz = (t['max_khz'] as num?) ?? 0;
    return level > 0 || (maxKhz > 0 && khz < maxKhz);
  }
  void changed() {
    if (!_disposed) notifyListeners();
  }

  void report(Object error) {
    message = error.toString().replaceFirst('Exception: ', '');
    changed();
  }

  Future<dynamic> _request(String path, {Map<String, dynamic>? data}) async {
    final request = await _http
        .openUrl(data == null ? 'GET' : 'POST', Uri.parse('$address$path'))
        .timeout(const Duration(seconds: 4));
    request.headers.set('Authorization', 'Bearer $token');
    request.headers.set('X-Session', session);
    if (data != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(data));
    }
    final response = await request.close().timeout(
      Duration(seconds: path == '/command' ? 65 : 4),
    );
    final body = await utf8.decoder
        .bind(response)
        .join()
        .timeout(const Duration(seconds: 4));
    final result = jsonDecode(body);
    if (response.statusCode >= 400) {
      throw Exception(result['error'] ?? '连接失败 ${response.statusCode}');
    }
    return result;
  }

  Future<void> connect(String host, String key) async {
    final uri = Uri.parse(host.contains('://') ? host : 'http://$host');
    if (!['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.path.isNotEmpty && uri.path != '/') {
      throw Exception('请输入有效网关地址');
    }
    address = uri.origin;
    token = key.trim();
    if (token.length < 32) throw Exception('配对密钥至少 32 个字符');
    final result = await _request('/session', data: {});
    session = result['session'];
    demo = false;
    _seq = 0;
    _generation++;
    received = null;
    _startPolling();
    await poll();
    _streamWanted = true;
    unawaited(_openStream());
    unawaited(loadSkills());
  }

  /// 读取机器人上的动作表（包括在主控上新导入的 .onnx 动作）。失败时保留上一次的列表。
  Future<void> loadSkills() async {
    if (!connected || loadingSkills) return;
    if (demo) {
      skills = demoSkills;
      changed();
      return;
    }
    loadingSkills = true;
    changed();
    try {
      final result = viaLan
          ? _normalizeSkills(await rtc!.call('robot.skills') as Map)
          : (viaBle ? await _bleSkills() : await _request('/skills'));
      skills = [
        for (final row in (result['skills'] as List? ?? const []))
          if (row is Map) RobotSkill.fromJson(row.cast<String, dynamic>()),
      ];
    } catch (error) {
      report(error);
    } finally {
      loadingSkills = false;
      changed();
    }
  }

  /// 订阅网关推送。断开后 1 秒重连；退后台、断开连接或演示模式下不连。
  Future<void> _openStream() async {
    if (!_streamWanted || demo || !connected || _ws != null) return;
    _wsRetry?.cancel();
    final generation = _generation;
    try {
      final uri = Uri.parse(address);
      final ws = await WebSocket.connect(
        uri.replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws', path: '/stream').toString(),
        headers: {'Authorization': 'Bearer $token', 'X-Session': session},
      ).timeout(const Duration(seconds: 4));
      if (generation != _generation || !_streamWanted) {
        await ws.close();
        return;
      }
      _ws = ws;
      _startPushWatch();
      ws.listen(
        (message) {
          if (message is! String) return;
          final frame = jsonDecode(message);
          final joints = frame is Map ? frame['joints'] : null;
          if (joints is! Map) return;
          _pushAt = DateTime.now();
          pushedJoints.value = {
            for (final e in joints.entries)
              if (e.key != 'mouth' && e.value is num) e.key as String: (e.value as num).toDouble(),
          };
        },
        onDone: () => _streamClosed(ws),
        onError: (_) => _streamClosed(ws),
        cancelOnError: true,
      );
    } catch (_) {
      _scheduleStreamRetry();
    }
  }

  void _streamClosed(WebSocket ws) {
    if (_ws == ws) _ws = null;
    pushedJoints.value = null;
    _scheduleStreamRetry();
  }

  void _scheduleStreamRetry() {
    _wsRetry?.cancel();
    if (_streamWanted && !demo && connected) {
      _wsRetry = Timer(const Duration(seconds: 1), () => unawaited(_openStream()));
    }
  }

  void _closeStream() {
    _wsRetry?.cancel();
    _pushWatch?.cancel();
    final ws = _ws;
    _ws = null;
    if (ws != null) unawaited(ws.close());
    pushedJoints.value = null;
  }

  void startDemo() {
    _leaveLan();
    final previousBle = ble;
    ble = null;
    if (previousBle != null) unawaited(previousBle.close().catchError((Object _) {}));
    demo = true;
    session = 'demo';
    _seq = 0;
    _generation++;
    snapshot = {
      'fresh': true,
      'bus': {
        'mode': 'motion',
        'phase': 'control',
        'torque_state': 'on',
        'last_sample': {
          'servos': [
            for (final id in jointNames.keys)
              {
                'id': id,
                'joint': jointNames[id],
                'position_raw': 2048,
                'position_rad': 0.0,
                'temperature_c': 32.0,
                'voltage_v': 7.7,
              },
          ],
          'imu': {
            'gyro_rad_s': [.02, .01, 0.0],
            'quaternion_wxyz': [1.0, 0.0, 0.0, 0.0],
          },
        },
      },
      'channels': {
        'state': {
          'age_ms': 0,
          'data': {
            'imu': {
              'gyro': [.02, .01, 0.0],
              'quat': [1.0, 0.0, 0.0, 0.0],
            },
            'policy': 'walk',
            'safety': {'limp': false, 'fallen': false},
            // 与固件 JOINT_NAMES 同序的关节角（弧度）；演示用官网查看器的站姿
            'joints': [for (final name in robotJointNames) demoStandPose[name] ?? 0.0],
          },
        },
        'health': {
          'age_ms': 0,
          'data': {
            'healthy': true,
            'battery': {'volts': 7.9, 'percent': 82.0},
            'cpu_temp_c': 47.5,
          },
        },
        'tof': {
          'age_ms': 0,
          'data': {
            'rows': 8,
            'cols': 8,
            'distance_mm': [for (int i = 0; i < 64; i++) 300 + (i % 8) * 120],
            'status': List.filled(64, 5),
          },
        },
      },
    };
    received = DateTime.now();
    message = '演示设备 · 运动就绪';
    skills = demoSkills;
    _startPolling();
    changed();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    // 关节角走 /stream 推送；快照只负责模式、反馈新鲜度、电量等，250 ms 足够
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => poll(),
    );
  }

  /// robot.skills 原样结果整理成和网关 /skills 一样的格式。
  Future<Map<String, dynamic>> _bleSkills() async =>
      _normalizeSkills(await ble!.call('robot.skills') as Map);

  Map<String, dynamic> _normalizeSkills(Map r) {
    final rows = <Map<String, dynamic>>[
      for (final s in (r['skills'] as List? ?? const []))
        if (s is Map && s['name'] is String)
          {'name': s['name'], 'path': s['path'], 'duration': s['duration'], 'built_in': false},
    ];
    for (final name in (r['built_in'] as List? ?? const [])) {
      if (name is String && rows.every((x) => x['name'] != name)) {
        rows.add({'name': name, 'built_in': true});
      }
    }
    return {'skills': rows};
  }

  Future<void> poll() async {
    if (!connected || _polling || reconnecting) return;
    if (viaBle &&
        _blePolledAt != null &&
        DateTime.now().difference(_blePolledAt!).inMilliseconds < 1500) {
      return; // 蓝牙慢，约 1.5 秒读一次状态
    }
    _polling = true;
    final generation = _generation;
    try {
      final dynamic result;
      if (viaLan) {
        result = await _lanSnapshot();
      } else if (viaBle) {
        _blePolledAt = DateTime.now();
        final health = await ble!.call('robot.health');
        // 能回答 robot.health 说明 robotd 在运动模式下运行；整理成和网关快照一样的结构
        result = {
          'fresh': true,
          'bus': {'mode': 'motion'},
          'channels': {
            'health': {'age_ms': 0, 'data': health},
          },
        };
      } else {
        result = demo ? snapshot : await _request('/snapshot');
      }
      if (generation != _generation) return;
      snapshot = Map<String, dynamic>.from(result);
      received = DateTime.now();
    } catch (error) {
      if (generation == _generation) {
        received = null;
        release();
        report(error);
      }
    } finally {
      _polling = false;
      changed();
    }
  }

  Future<dynamic> send(
    String action, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (!connected) throw Exception('请先连接设备');
    if (reconnecting) throw Exception('正在重连，请稍候');
    if (viaLan) return _sendLan(action, params);
    if (viaBle) return _sendBle(action, params);
    if (demo) {
      if (action == 'mode') bus['mode'] = params['target'];
      if (action == 'joint') {
        final servos = bus['last_sample']?['servos'] as List?;
        final row = servos?.where((r) => r['id'] == params['id']).firstOrNull;
        if (row is Map && params['position'] is num) {
          row['position_raw'] = (params['position'] as num).round();
          // 演示设备假定零位在 2048、方向 +1
          row['position_rad'] = ((params['position'] as num) - 2048) * 2 * math.pi / 4096;
        }
      }
      if (action == 'init') {
        final servos = bus['last_sample']?['servos'] as List?;
        if (servos != null) {
          for (final r in servos) {
            if (r is Map) {
              r['position_raw'] = 2048;
              r['position_rad'] = 0.0;
            }
          }
        }
      }
      final demoJoints =
          (snapshot['channels'] as Map?)?['state']?['data']?['joints'] as List?;
      if (action == 'head' && demoJoints != null) {
        for (final name in const ['neck_pitch', 'head_pitch', 'head_yaw', 'head_roll']) {
          demoJoints[robotJointNames.indexOf(name)] =
              (demoStandPose[name] ?? 0.0) + ((params[name] as num?)?.toDouble() ?? 0.0);
        }
      }
      // 演示设备模拟固件的策略 / 扭矩状态，让界面能展示真实机器人上的状态变化
      final state =
          (snapshot['channels'] as Map?)?['state']?['data'] as Map<String, dynamic>?;
      if (state != null) {
        final safety = state['safety'] as Map;
        switch (action) {
          case 'relax' || 'mode':
            state['policy'] = 'held';
            safety['limp'] = true;
          case 'init':
            state['policy'] = 'held';
            safety['limp'] = false;
          case 'enable':
            final on = params['toggle'] == true
                ? state['policy'] == 'held'
                : true;
            state['policy'] = on ? 'walk' : 'held';
            safety['limp'] = false;
        }
      }
      return {'accepted': true, 'demo': true};
    }
    return _request(
      '/command',
      data: {'session': session, 'seq': ++_seq, 'action': action, ...params},
    );
  }

  /// 发送一次离散操作。[confirmed] 表示用户刚在确认弹窗里确认过“机身已扶好 / 已放平”，
  /// 网关要求 relax、mode、init、enable、reboot_motors 以及标定指令带上它。
  /// 返回是否收到成功回执。
  Future<bool> action(
    String name, [
    Map<String, dynamic> params = const {},
    bool confirmed = false,
  ]) async {
    release();
    if (busy) return false;
    busy = true;
    changed();
    try {
      await send(name, {'supported': confirmed, ...params});
      message = demo ? '演示操作完成' : '已收到请求回执，请核对设备反馈';
      return true;
    } catch (error) {
      report(error);
      return false;
    } finally {
      busy = false;
      changed();
    }
  }

  /// 立即停止移动：不受 busy 限制，也不走确认，任何时候按下都会发出。
  void stopNow() {
    centerSticks();
    unawaited(
      send('stop').then((_) {
        message = '已停止移动';
        changed();
      }).catchError((Object e) {
        report(e);
      }),
    );
  }

  /// 启动 / 停用行走策略（等同手柄 Start）：由机器人自己翻转状态，避免 App 记错。
  /// 停用时机器人回到 Home 站姿，仍保持扭矩。
  Future<bool> togglePolicy() async {
    final wasRunning = policyRunning;
    final ok = await action('enable', {'toggle': true}, true);
    if (ok) message = wasRunning ? '已停用策略，机器人回到站姿' : '已启动策略';
    changed();
    return ok;
  }

  /// 切换服务模式（运动 / 标定）。网关会先卸力并确认扭矩已断开，再切换并等待新模式的反馈。
  Future<bool> switchMode(String target) async {
    centerSticks();
    final ok = await action('mode', {'target': target}, true);
    if (ok) {
      message = target == 'commissioning' ? '已进入标定模式' : '已回到运动模式';
      if (!demo) await poll();
    }
    changed();
    return ok && (demo || mode == target);
  }

  /// 连续目标（头部 / 姿态）：在途时只记最新值，回执后再发，保证序号递增不乱序。
  void _sendLatest(String action, Map<String, dynamic> params) {
    _latest[action] = params;
    if (_inFlight.contains(action)) return;
    Future<void> pump() async {
      final next = _latest.remove(action);
      if (next == null) {
        _inFlight.remove(action);
        return;
      }
      _inFlight.add(action);
      try {
        await send(action, next);
      } catch (e) {
        report(e);
      }
      // 局域网是“只发不等”，没有回执来限速：最多 25 Hz，够平滑又不灌满机器人
      if (viaLan) await Future<void>.delayed(const Duration(milliseconds: 40));
      await pump();
    }

    unawaited(pump());
  }

  void hold(double vx, double vyaw, [double vy = 0.0]) {
    _holdVx = vx;
    _holdVy = vy;
    _holdVyaw = vyaw;
    if (holding) return;
    if (!canTeleop) return;
    holding = true;
    final generation = ++_holdGeneration;
    Future<void> tick() async {
      if (!holding || generation != _holdGeneration) return;
      if (!canTeleop) {
        release();
        return;
      }
      try {
        await send('move', {'vx': _holdVx, 'vy': _holdVy, 'vyaw': _holdVyaw});
      } catch (error) {
        if (generation == _holdGeneration) {
          release();
          report(error);
        }
        return;
      }
      if (holding && generation == _holdGeneration) {
        _holdTimer = Timer(const Duration(milliseconds: 100), tick);
      }
    }

    unawaited(tick());
    changed();
  }

  // 切换官方三种双摇杆控制模式（行走移动 / Y·头部姿态 / B·身体姿态）
  void setStickMode(String mode) {
    if (stickMode == mode) return;
    final prev = stickMode;
    stickMode = mode;
    stickLx = 0;
    stickLy = 0;
    stickRx = 0;
    stickRy = 0;
    release();
    if (prev == 'pose' && canTeleop) {
      _sendLatest('pose', {
          'z': 0.0,
          'pitch': 0.0,
          'roll': 0.0,
          'active': false,
        });
    }
    message = switch (mode) {
      'head' => '已切至 Y · 头部模式（左摇杆俯仰/转头，右摇杆颈部/侧歪）',
      'pose' => '已切至 B · 身体姿态（左摇杆蹲起高度，右摇杆俯仰/侧倾）',
      _ => '已切至行走模式（左摇杆前后/横移，右摇杆转向）',
    };
    changed();
  }

  // 更新左/右摇杆输入（范围 -1.0 ~ 1.0），自动按当前摇杆模式分发官方 RPC 指令
  void updateDualSticks({double? lx, double? ly, double? rx, double? ry}) {
    if (lx != null) stickLx = lx.clamp(-1.0, 1.0);
    if (ly != null) stickLy = ly.clamp(-1.0, 1.0);
    if (rx != null) stickRx = rx.clamp(-1.0, 1.0);
    if (ry != null) stickRy = ry.clamp(-1.0, 1.0);
    if (!canTeleop) {
      changed();
      return;
    }
    final active =
        stickLx.abs() > 0.05 ||
        stickLy.abs() > 0.05 ||
        stickRx.abs() > 0.05 ||
        stickRy.abs() > 0.05;

    if (demo) {
      final p = (stickMode == 'pose' ? stickRy : stickLy) * 0.25;
      final r = (stickMode == 'pose' ? stickRx : stickLx) * 0.25;
      final stateImu =
          (snapshot['channels'] as Map?)?['state']?['data']?['imu'] as Map?;
      if (stateImu != null) {
        stateImu['gyro'] = [p * 2.0, r * 2.0, -stickRx * 0.6];
        stateImu['quat'] = [1.0, r * 0.5, p * 0.5, 0.0];
      }
      final busImu = bus['last_sample']?['imu'] as Map?;
      if (busImu != null) {
        busImu['gyro_rad_s'] = [p * 2.0, r * 2.0, -stickRx * 0.6];
        busImu['quaternion_wxyz'] = [1.0, r * 0.5, p * 0.5, 0.0];
      }
    }

    if (stickMode == 'drive') {
      if (!active) {
        release();
        return;
      }
      final vx = (stickLy * 0.15).clamp(-0.15, 0.15);
      final vy = (-stickLx * 0.15).clamp(-0.15, 0.15);
      final vyaw = (-stickRx * 0.6).clamp(-0.6, 0.6);
      hold(vx, vyaw, vy);
      changed();
    } else if (stickMode == 'head') {
      final headPitch = (-stickLy * headLimitRad).clamp(-2.5, 2.5);
      final headYaw = (-stickLx * headLimitRad).clamp(-2.5, 2.5);
      final neckPitch = (stickRy * headLimitRad).clamp(-2.5, 2.5);
      final headRoll = (stickRx * headLimitRad).clamp(-2.5, 2.5);
      _sendLatest('head', {
          'neck_pitch': neckPitch,
          'head_pitch': headPitch,
          'head_yaw': headYaw,
          'head_roll': headRoll,
        });
      changed();
    } else if (stickMode == 'pose') {
      final z = stickLy >= 0
          ? (stickLy * 0.015).clamp(-0.025, 0.015)
          : (stickLy * 0.025).clamp(-0.025, 0.015);
      final pitch = (stickRy * 0.26).clamp(-0.3, 0.3);
      final roll = (stickRx * 0.26).clamp(-0.3, 0.3);
      _sendLatest('pose', {
          'z': z,
          'pitch': pitch,
          'roll': roll,
          'active': true,
        });
      changed();
    }
  }

  // 双摇杆回中复位
  void centerSticks() {
    stickLx = 0;
    stickLy = 0;
    stickRx = 0;
    stickRy = 0;
    release();
    if (demo) {
      final stateImu =
          (snapshot['channels'] as Map?)?['state']?['data']?['imu'] as Map?;
      if (stateImu != null) {
        stateImu['gyro'] = [.02, .01, 0.0];
        stateImu['quat'] = [1.0, 0.0, 0.0, 0.0];
      }
      final busImu = bus['last_sample']?['imu'] as Map?;
      if (busImu != null) {
        busImu['gyro_rad_s'] = [.02, .01, 0.0];
        busImu['quaternion_wxyz'] = [1.0, 0.0, 0.0, 0.0];
      }
    }
    if (canTeleop && stickMode == 'head') {
      _sendLatest('head', {
          'neck_pitch': 0.0,
          'head_pitch': 0.0,
          'head_yaw': 0.0,
          'head_roll': 0.0,
        });
    } else if (canTeleop && stickMode == 'pose') {
      _sendLatest('pose', {
          'z': 0.0,
          'pitch': 0.0,
          'roll': 0.0,
          'active': false,
        });
    }
    message = '双摇杆已回中';
    changed();
  }

  // 触发官方一次性动作技能（sit_toggle / ground_pick / roulade / kick_left / kick_right）
  Future<void> triggerSkill(String skill, String label) async {
    release();
    try {
      if (connected) await send('do', {'skill': skill});
      message = '已执行动作：$label';
    } catch (e) {
      report(e);
      return;
    }
    changed();
  }

  // 加载预存槽位或自定义导入的 ONNX 策略模型
  Future<void> loadPolicySlot(
    String slot,
    String label, {
    String? path,
  }) async {
    release();
    try {
      if (connected) {
        await send('load_policy', {
          'slot': slot,
          if (path != null && path.isNotEmpty) 'path': path,
        });
      }
      message = path != null ? '已加载 ONNX 策略：$label' : '已切换动作策略：$label';
    } catch (e) {
      report(e);
      return;
    }
    changed();
  }

  // RT · 短叫声：张嘴、叫一声、0.3 秒后合嘴
  Future<void> triggerShortQuack() async {
    try {
      if (connected) {
        await send('sound', {'tag': 'chirp'});
        await send('mouth', {'open': 0.8});
        Timer(const Duration(milliseconds: 300), () {
          if (connected) unawaited(send('mouth', {'open': 0.0}).catchError((_) => null));
        });
      }
      message = '短叫声';
      changed();
    } catch (e) {
      report(e);
    }
  }

  bool longQuacking = false;

  // LT · 长叫声：按住期间每 150 ms 续发一次 hold:true（固件收不到续发会自行收尾），松手发 hold:false 并合嘴
  void startLongQuack() {
    if (longQuacking || !connected) return;
    longQuacking = true;
    message = '长叫声（按住持续）';
    Future<void> tick() async {
      if (!longQuacking) return;
      try {
        await send('sound', {'tag': 'wheee', 'hold': true});
        await send('mouth', {'open': 0.95});
      } catch (e) {
        longQuacking = false;
        report(e);
        return;
      }
      if (longQuacking) {
        _quackTimer = Timer(const Duration(milliseconds: 150), tick);
      }
    }

    unawaited(tick());
    changed();
  }

  void stopLongQuack() {
    if (!longQuacking) return;
    longQuacking = false;
    _quackTimer?.cancel();
    if (connected) {
      unawaited(() async {
        try {
          await send('sound', {'tag': 'wheee', 'hold': false});
          await send('mouth', {'open': 0.0});
        } catch (e) {
          report(e);
        }
      }());
    }
    changed();
  }

  // 切换行走 (walk) / 轮滑 (roller) 驱动模式
  Future<void> toggleDriveSubMode() async {
    final next = driveSubMode == 'walk' ? 'roller' : 'walk';
    try {
      if (connected) await send('drive_mode', {'mode': next});
      driveSubMode = next;
      message = next == 'roller' ? '已切到轮滑模式' : '已切到行走模式';
      changed();
    } catch (e) {
      report(e);
    }
  }

  void release() {
    final active = holding;
    holding = false;
    _holdGeneration++;
    _holdTimer?.cancel();
    if (active) {
      unawaited(
        send('stop').catchError((Object e) {
          report(e);
          return null;
        }),
      );
    }
    changed();
  }

  void background() {
    release();
    stopLongQuack();
    _closeStream();
    _pollTimer?.cancel();
    received = null;
    if (connected && !reconnecting) {
      unawaited(
        send('stop').catchError((Object e) {
          report(e);
          return null;
        }),
      );
    }
    changed();
  }

  void resume() {
    if (connected) {
      _startPolling();
      poll();
      unawaited(_openStream());
      if (viaLan) _startPushWatch();
      // 退到后台时连接可能已经断了：回来立刻重连，不等下一轮定时
      if (_wantLan && rtc == null) unawaited(_reconnectLan());
    }
  }

  Future<void> disconnect() async {
    cancelPendingLanConnection();
    reconnecting = false;
    release();
    _streamWanted = false;
    _closeStream();
    final link = ble, lan = rtc, shell = ssh;
    _sshConnecting = null;
    rtc = null;
    ssh = null;
    await _rtcNotes?.cancel();
    shell?.close();
    if (lan != null) await lan.close();
    if (link != null) {
      ble = null;
      await link.close();
    } else if (!demo && lan == null && token.isNotEmpty) {
      await _request('/disconnect', data: {});
    }
    _generation++;
    lanHost = null;
    sshPassword = null; // SSH 密码只在连接期间留在内存里
    sshPort = defaultSshPort;
    firmwareApi = null;
    _pollTimer?.cancel();
    session = '';
    token = '';
    snapshot = {};
    received = null;
    skills = null;
    demo = false;
    message = '';
    changed();
  }

  @override
  void dispose() {
    cancelPendingLanConnection();
    background();
    _disposed = true;
    _closeLan();
    _pollTimer?.cancel();
    _holdTimer?.cancel();
    _quackTimer?.cancel();
    _streamWanted = false;
    _closeStream();
    pushedJoints.dispose();
    _http.close(force: true);
    super.dispose();
  }
}

const jointNames = <int, String>{
  20: '左髋 · 转向',
  21: '左髋 · 侧摆',
  22: '左髋 · 前后',
  23: '左膝',
  24: '左踝',
  10: '右髋 · 转向',
  11: '右髋 · 侧摆',
  12: '右髋 · 前后',
  13: '右膝',
  14: '右踝',
  30: '脖子',
  31: '头部 · 点头',
  32: '头部 · 转向',
  33: '头部 · 侧歪',
  34: '嘴部',
};
String number(dynamic value, [int digits = 1]) =>
    value is num && value.isFinite ? value.toStringAsFixed(digits) : '—';

/// 固件 duck-ipc-proto 的 JOINT_NAMES：robot.state 里 joints / targets 数组的顺序。
const robotJointNames = <String>[
  'left_hip_yaw',
  'left_hip_roll',
  'left_hip_pitch',
  'left_knee',
  'left_ankle',
  'neck_pitch',
  'head_pitch',
  'head_yaw',
  'head_roll',
  'mouth',
  'right_hip_yaw',
  'right_hip_roll',
  'right_hip_pitch',
  'right_knee',
  'right_ankle',
];

/// 官网 3D 查看器的站姿（与 tool/convert_model.py 的 OFFICIAL_POSE 一致），仅供演示设备使用。
const demoStandPose = <String, double>{
  'left_hip_pitch': -0.5236,
  'left_knee': 1.0472,
  'neck_pitch': 1.02,
  'head_pitch': 0.9,
  'right_hip_pitch': 0.5236,
  'right_knee': -1.0472,
};
