// MicroDuck 蓝牙通道（固件 btd + duck-ble）。
//
// 协议依据（kissqy/Microduck-kissqy 固件仓库）：
// - duck-ble/src/gatt.rs   服务 UUID 与唯一的读写特征值 UUID
// - duck-ble/src/adv.rs    广播：厂商数据（公司 ID 0xFFFF）里 4 字节 IPv4，未联网为 0.0.0.0；
//                          同一台机器会同时发传统广播和扩展广播（地址后多一个 0x01 标记）
// - duck-ble/src/framing.rs 一行一个 JSON（NDJSON），换行就是分隔符；发送按 MTU-3 且不超过 512 字节切片
// - docs/design/app-path-design.md / mobile-app.md：先 hello，再 system.authenticate（出厂 PIN 000000），
//   之后可以调用 net.* / robot.health / robot.init / robot.enable / robot.skills 等
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

const duckServiceUuid = '6f5d2a10-3b47-4c8e-9a1f-2d7e8c4b6019';
const duckRpcUuid = '6f5d2a11-3b47-4c8e-9a1f-2d7e8c4b6019';
const duckCompanyId = 0xFFFF;

/// 本 App 按哪个协议版本编写（duck-ipc-proto API_VERSION）。
const appApiVersion = 40;

/// 官方 App 的版本下限：低于它的机器人在握手时拒绝（mobile-app.md §6）。
const minRobotApiVersion = 31;

/// 出厂配对 PIN，公开在固件仓库里；官方 App 自动发送，不让用户输入（mobile-app.md §8）。
const factoryPin = '000000';

/// 客户端愿意拼接的最长回复行（framing.rs MAX_REPLY_LINE）。
const maxReplyLine = 64 * 1024;

/// 单个特征值最多 512 字节，不管 MTU 多大（framing.rs）。
const maxGattValue = 512;

// ── 广播 ─────────────────────────────────────────────────────────────────────

/// 扫描到的一只鸭子。
class DuckAdvert {
  final String id; // 系统给的外设标识（iOS 为随机 UUID，Android 为 MAC）
  final String name; // 由主板序列号生成，同一台机器不变
  final String? ip; // 当前 IPv4；null 表示未联网或固件太旧（见 [hasAddressField]）
  final bool hasAddressField;
  final int rssi;
  const DuckAdvert({
    required this.id,
    required this.name,
    required this.ip,
    required this.hasAddressField,
    required this.rssi,
  });

  /// 信号强度分成 0–3 格，给列表显示用。
  int get bars => rssi >= -60
      ? 3
      : rssi >= -72
      ? 2
      : rssi >= -85
      ? 1
      : 0;
}

/// 从厂商数据里读出 IP。[manufacturerData] 的前 2 字节是公司 ID（小端），后面是负载。
/// 返回 (是否带地址字段, IP 或 null)。
(bool, String?) parseDuckAddress(Uint8List manufacturerData) {
  if (manufacturerData.length < 6) return (false, null);
  final company = manufacturerData[0] | (manufacturerData[1] << 8);
  if (company != duckCompanyId) return (false, null);
  final a = manufacturerData.sublist(2, 6);
  if (a.every((b) => b == 0)) return (true, null);
  return (true, a.join('.'));
}

/// 同一台机器的传统广播和扩展广播是两个随机地址、同一个名字：按名字合并，
/// 优先保留带 IP 的、信号更强的那一个。
List<DuckAdvert> mergeTwins(Iterable<DuckAdvert> adverts) {
  final grouped = <(String, String?), DuckAdvert>{};
  for (final a in adverts) {
    final key = (a.name, a.name == unnamedDuck ? a.id : null);
    final seen = grouped[key];
    if (seen == null ||
        (seen.ip == null && a.ip != null) ||
        ((seen.ip == null) == (a.ip == null) && a.rssi > seen.rssi)) {
      grouped[key] = a;
    }
  }
  final list = grouped.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi));
  return list;
}

/// 不知道真实名字时用的占位名（广播没带名字，或手动输入 IP 连接）。
const unnamedDuck = 'MicroDuck';

/// 从扫描结果里选出可以自动填进连接页的 IP；拿不准就返回 null，不乱猜。
/// - 记得上次那只（[savedName]）：只认它，别的鸭子不会顶替它的地址；
/// - 没记过：附近只有一只已联网时才用它。
String? pickAddress(Iterable<DuckAdvert> ducks, {String? savedName}) {
  final online = ducks.where((d) => d.ip != null);
  final known = savedName != null && savedName != unnamedDuck;
  final matches = known ? online.where((d) => d.name == savedName) : online;
  return matches.length == 1 ? matches.first.ip : null;
}

// ── 分包 ─────────────────────────────────────────────────────────────────────

/// 把收到的通知片段拼成完整的行（以换行结束）。
class LineFramer {
  final _buffer = BytesBuilder(copy: false);

  List<String> feed(List<int> bytes) {
    final lines = <String>[];
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] != 0x0A) continue;
      _buffer.add(bytes.sublist(start, i));
      final line = utf8.decode(_buffer.takeBytes(), allowMalformed: true).trim();
      if (line.isNotEmpty) lines.add(line);
      start = i + 1;
    }
    if (start < bytes.length) _buffer.add(bytes.sublist(start));
    if (_buffer.length > maxReplyLine) {
      _buffer.clear();
      throw const FormatException('机器人回复过长，已丢弃');
    }
    return lines;
  }
}

/// 把一条 JSON 编成带换行的字节，并按每片 [payload] 字节切开（不超过 512，不少于 20）。
List<List<int>> chunkLine(String json, int payload) {
  final bytes = utf8.encode('$json\n');
  final size = payload.clamp(20, maxGattValue);
  return [
    for (var i = 0; i < bytes.length; i += size)
      bytes.sublist(i, math.min(i + size, bytes.length)),
  ];
}

// ── JSON-RPC ────────────────────────────────────────────────────────────────

class DuckRpcError implements Exception {
  final int? code;
  final String message;
  const DuckRpcError(this.message, [this.code]);
  @override
  String toString() => message;
}

/// PIN 被机器人拒绝：配对向导据此显示 PIN 输入框。
class DuckAuthError extends DuckRpcError {
  const DuckAuthError(super.message, [super.code]);
}

/// 一条到机器人的 JSON-RPC 通道（与传输无关：蓝牙、测试替身都实现它）。
abstract class DuckLink {
  Future<dynamic> call(String method, [Map<String, dynamic>? params]);

  /// 连接断开时完成。
  Future<void> get closed;
  Future<void> close();
}

/// 在任意字节通道上跑 NDJSON 形式的 JSON-RPC：按 id 对应请求与回复。
class NdjsonRpc {
  final Future<void> Function(List<int> chunk) write;
  final int Function() payloadSize;
  final _framer = LineFramer();
  final _pending = <int, Completer<dynamic>>{};
  var _nextId = 1;

  NdjsonRpc({required this.write, required this.payloadSize});

  void onBytes(List<int> bytes) {
    for (final line in _framer.feed(bytes)) {
      final Object? message;
      try {
        message = jsonDecode(line);
      } catch (_) {
        continue;
      }
      if (message is! Map) continue;
      final id = message['id'];
      final waiter = id is int ? _pending.remove(id) : null;
      if (waiter == null) continue; // 通知或迟到的回复
      final error = message['error'];
      if (error is Map) {
        waiter.completeError(
          DuckRpcError(
            '${error['message'] ?? '机器人拒绝了请求'}',
            error['code'] as int?,
          ),
        );
      } else {
        waiter.complete(message['result']);
      }
    }
  }

  Future<dynamic> call(
    String method,
    Map<String, dynamic>? params, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final id = _nextId++;
    final waiter = Completer<dynamic>();
    // 回复可能比我们开始等待还早到（写完最后一片之前就回来了），先挂上错误处理，
    // 免得被当成未处理的异常；下面 await 时照样能拿到错误。
    unawaited(waiter.future.then<void>((_) {}, onError: (_) {}));
    _pending[id] = waiter;
    final line = jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    });
    try {
      for (final chunk in chunkLine(line, payloadSize())) {
        await write(chunk);
      }
      return await waiter.future.timeout(timeout);
    } on TimeoutException {
      throw DuckRpcError('机器人没有回应（$method）');
    } finally {
      _pending.remove(id);
    }
  }

  void failAll(Object error) {
    for (final w in _pending.values) {
      if (!w.isCompleted) w.completeError(error);
    }
    _pending.clear();
  }
}

// ── 配对与配网（与传输无关，便于测试）────────────────────────────────────────

class WifiNetwork {
  final String ssid;
  final int signal; // 0–100
  final String security; // open / wep / wpa_psk / wpa3_sae / enterprise
  final bool saved;
  const WifiNetwork(this.ssid, this.signal, this.security, this.saved);
  bool get needsPassword => security != 'open';
}

class NetStatus {
  final String state; // connected / connecting / disconnected / unavailable
  final String? ssid;
  final String? ip4;
  const NetStatus(this.state, this.ssid, this.ip4);
  bool get online => state == 'connected' && ip4 != null && ip4!.isNotEmpty;
}

/// 配对后的会话：握手、认证、读网络、配网。
class DuckSession {
  final DuckLink link;
  DuckSession(this.link);

  /// 握手 + 认证。协议版本低于下限时抛出带中文原因的错误。
  Future<int> pair({String pin = factoryPin}) async {
    final hello = await link.call('hello', {'api_version': appApiVersion});
    final api = (hello is Map ? hello['api_version'] : null) as int? ?? 0;
    if (api < minRobotApiVersion) {
      throw DuckRpcError(
        '这只 MicroDuck 的固件太旧（协议 v$api，需要 v$minRobotApiVersion 以上），请先用电脑中控升级',
      );
    }
    final dynamic result;
    try {
      result = await link.call('system.authenticate', {'pin': pin});
    } on DuckRpcError catch (e) {
      if (e.code != 14) rethrow;
      throw DuckAuthError(
        pin == factoryPin
            ? '配对失败：${e.message}。这只 MicroDuck 可能改过 PIN，请输入它的 PIN'
            : '配对失败：${e.message}。PIN 不对，请重新输入',
        e.code,
      );
    }
    if (result is! Map || result['authenticated'] is! bool) {
      throw const DuckRpcError('无法读取蓝牙配对结果，请重新连接');
    }
    if (result['authenticated'] != true) {
      throw const DuckAuthError('配对失败：PIN 不对，请输入这只 MicroDuck 的 PIN');
    }
    return api;
  }

  Future<NetStatus> netStatus() async {
    final r = await link.call('net.status') as Map;
    return NetStatus(
      r['state'] as String? ?? 'unavailable',
      r['ssid'] as String?,
      r['ip4'] as String?,
    );
  }

  Future<List<WifiNetwork>> scanWifi() async {
    final r = await link.call('net.scan', null) as Map;
    final list = [
      for (final n in (r['networks'] as List? ?? const []))
        if (n is Map && (n['ssid'] as String? ?? '').isNotEmpty)
          WifiNetwork(
            n['ssid'] as String,
            (n['signal'] as num?)?.toInt() ?? 0,
            n['security'] as String? ?? 'wpa_psk',
            n['saved'] == true,
          ),
    ];
    list.sort((a, b) => b.signal.compareTo(a.signal));
    return list;
  }

  /// 让机器人连到某个 Wi-Fi（家里的或手机热点）。成功返回 IP（可能还没分到，为 null）。
  Future<String?> joinWifi(String ssid, String? password) async {
    final r = await link.call('net.connect', {
      'ssid': ssid,
      if (password != null && password.isNotEmpty) 'psk': password,
    }, ) as Map;
    if (r['outcome'] == 'connected') return r['ip4'] as String?;
    throw DuckRpcError(switch (r['reason']) {
      'bad_key' => '密码不对，请重新输入',
      'not_found' => '找不到这个网络，请确认机器人在信号范围内',
      'timeout' => '连接超时，请靠近路由器或手机后再试',
      'unsupported' => '机器人不支持这种加密方式（企业网络等）',
      _ => '连接失败${r['detail'] == null ? '' : '：${r['detail']}'}',
    });
  }

  /// 轮询直到拿到 IP（机器人约 10 秒刷新一次网络状态）。
  Future<NetStatus> waitForAddress({
    Duration budget = const Duration(seconds: 45),
    Duration every = const Duration(milliseconds: 1500),
  }) async {
    final deadline = DateTime.now().add(budget);
    var last = await netStatus();
    while (!last.online && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(every);
      last = await netStatus();
    }
    return last;
  }
}

/// 手机能不能连到这个 IP：IP 是机器人通过蓝牙告诉我们的，只能说明它联网了，
/// 不能说明手机和它在同一网络。试连它的 SSH 端口（22）——任何应答都说明网络可达。
Future<bool> probeReachable(String ip, {int port = 22}) async {
  try {
    final socket = await Socket.connect(
      ip,
      port,
      timeout: const Duration(seconds: 3),
    );
    socket.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

// ── 蓝牙实现（flutter_reactive_ble，BSD 许可，可商用）────────────────────────

enum DuckRadioState { ready, off, unauthorized, unsupported, locationOff, unknown }

/// 扫描与连接的抽象：真机走蓝牙，测试和演示用替身。
abstract class DuckRadio {
  Stream<DuckRadioState> get state;
  Stream<List<DuckAdvert>> scan();
  Future<DuckLink> connect(DuckAdvert duck);

  /// 手机能否连到这个局域网地址（见 [probeReachable]）。
  Future<bool> reachable(String ip) => probeReachable(ip);
}

/// 当前平台的蓝牙：真机用 [BleDuckRadio]；在 flutter test 里没有蓝牙插件，返回“不支持”的替身。
DuckRadio platformDuckRadio() =>
    Platform.environment.containsKey('FLUTTER_TEST') ? _NoRadio() : BleDuckRadio();

class _NoRadio extends DuckRadio {
  @override
  Stream<DuckRadioState> get state => Stream.value(DuckRadioState.unsupported);
  @override
  Stream<List<DuckAdvert>> scan() => const Stream.empty();
  @override
  Future<DuckLink> connect(DuckAdvert duck) =>
      Future.error(const DuckRpcError('这台设备不支持蓝牙'));
}

class BleDuckRadio extends DuckRadio {
  final FlutterReactiveBle _ble;
  BleDuckRadio([FlutterReactiveBle? ble]) : _ble = ble ?? FlutterReactiveBle();

  static final _service = Uuid.parse(duckServiceUuid);
  static final _rpc = Uuid.parse(duckRpcUuid);

  @override
  Stream<DuckRadioState> get state => _ble.statusStream.map(
    (s) => switch (s) {
      BleStatus.ready => DuckRadioState.ready,
      BleStatus.poweredOff => DuckRadioState.off,
      BleStatus.unauthorized => DuckRadioState.unauthorized,
      BleStatus.unsupported => DuckRadioState.unsupported,
      BleStatus.locationServicesDisabled => DuckRadioState.locationOff,
      _ => DuckRadioState.unknown,
    },
  );

  @override
  Stream<List<DuckAdvert>> scan() {
    final seen = <String, DuckAdvert>{};
    return _ble
        .scanForDevices(
          withServices: [_service],
          scanMode: ScanMode.lowLatency,
          requireLocationServicesEnabled: false,
        )
        .map((d) {
          final (hasField, ip) = parseDuckAddress(d.manufacturerData);
          seen[d.id] = DuckAdvert(
            id: d.id,
            name: d.name.isEmpty ? unnamedDuck : d.name,
            ip: ip,
            hasAddressField: hasField,
            rssi: d.rssi,
          );
          return mergeTwins(seen.values);
        });
  }

  @override
  Future<DuckLink> connect(DuckAdvert duck) async {
    final ready = Completer<void>();
    final closed = Completer<void>();
    late final StreamSubscription<ConnectionStateUpdate> connection;
    connection = _ble
        .connectToDevice(
          id: duck.id,
          servicesWithCharacteristicsToDiscover: {
            _service: [_rpc],
          },
          connectionTimeout: const Duration(seconds: 15),
        )
        .listen(
          (u) {
            if (u.connectionState == DeviceConnectionState.connected &&
                !ready.isCompleted) {
              ready.complete();
            }
            if (u.connectionState == DeviceConnectionState.disconnected) {
              if (!ready.isCompleted) {
                ready.completeError(
                  const DuckRpcError('蓝牙连接失败，请靠近一点再试'),
                );
              }
              if (!closed.isCompleted) closed.complete();
            }
          },
          onError: (Object e) {
            if (!ready.isCompleted) ready.completeError(e);
            if (!closed.isCompleted) closed.complete();
          },
        );
    try {
      await ready.future.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      await connection.cancel();
      throw const DuckRpcError('蓝牙连接超时，请靠近一点再试');
    } catch (_) {
      await connection.cancel();
      rethrow;
    }
    var payload = 20;
    try {
      // iOS 自动协商 MTU；Android 需要主动请求。回复片段最多 512 字节。
      payload = (await _ble.requestMtu(deviceId: duck.id, mtu: 517)) - 3;
    } catch (_) {}
    final characteristic = QualifiedCharacteristic(
      serviceId: _service,
      characteristicId: _rpc,
      deviceId: duck.id,
    );
    late final NdjsonRpc rpc;
    rpc = NdjsonRpc(
      payloadSize: () => payload,
      write: (chunk) =>
          _ble.writeCharacteristicWithResponse(characteristic, value: chunk),
    );
    final notifications = _ble
        .subscribeToCharacteristic(characteristic)
        .listen(rpc.onBytes, onError: (Object _) {});
    closed.future.then((_) {
      rpc.failAll(const DuckRpcError('蓝牙连接已断开'));
      notifications.cancel();
    });
    return _BleLink(rpc, closed.future, () async {
      await notifications.cancel();
      await connection.cancel();
      if (!closed.isCompleted) closed.complete();
    });
  }
}

class _BleLink implements DuckLink {
  final NdjsonRpc _rpc;
  @override
  final Future<void> closed;
  final Future<void> Function() _close;
  _BleLink(this._rpc, this.closed, this._close);

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) =>
      _rpc.call(method, params);

  @override
  Future<void> close() => _close();
}
