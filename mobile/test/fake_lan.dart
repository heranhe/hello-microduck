import 'dart:async';

import 'package:microduck_app/duck_ble.dart';
import 'package:microduck_app/robot_links.dart';

/// 假的局域网链路（代替 WebRTC）：记录调用，按方法回答，可推送通知。
class FakeLan implements LanLink {
  final calls = <String>[];

  /// hello 回报的协议版本、robot.mode 回报的驱动模式（测试可改）。
  int api = 40;
  String driveMode = 'walk';
  final told = <String>[];
  final _notes = StreamController<Map<String, dynamic>>.broadcast();
  final _closed = Completer<void>();

  void push(String method, Map<String, dynamic> params) =>
      _notes.add({'jsonrpc': '2.0', 'method': method, 'params': params});

  @override
  Stream<Map<String, dynamic>> get notifications => _notes.stream;

  @override
  void tell(String method, Map<String, dynamic> params) => told.add(method);

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) async {
    calls.add(method);
    switch (method) {
      case 'hello':
        return {'api_version': api};
      case 'robot.mode':
        return {'mode': driveMode};
      case 'robot.health':
        return {'healthy': true, 'battery': {'volts': 7.9, 'percent': 77.0}, 'cpu_temp_c': 49.0};
      case 'robot.skills':
        return {'skills': [{'name': 'roulade'}], 'built_in': ['sit_toggle']};
      case 'robot.subscribe':
      case 'tof.stream':
        return {'ok': true};
    }
    if (method.startsWith('robot.')) return {'accepted': true};
    throw DuckRpcError('METHOD_NOT_FOUND $method');
  }

  @override
  Future<void> get closed => _closed.future;

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete();
  }
}
