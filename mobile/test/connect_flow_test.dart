import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microduck_app/duck_ble.dart';
import 'package:microduck_app/main.dart';
import 'package:microduck_app/robot_client.dart';
import 'package:microduck_app/robot_links.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_lan.dart';

/// 一只模拟的鸭子：刚开机、没联网；连上手机热点（密码 right）后分到 172.20.10.3。
class FakeRadio extends DuckRadio {
  final bool online;
  /// 不为 null 时模拟“改过 PIN”的机器人：只认这个 PIN。
  final String? requiredPin;
  FakeRadio({this.online = false, this.requiredPin});
  bool joined = false;
  int statusReads = 0;
  Completer<Map<String, dynamic>>? pendingNetworkStatus;
  final calls = <String>[];

  @override
  Stream<DuckRadioState> get state => Stream.value(DuckRadioState.ready);

  @override
  Stream<List<DuckAdvert>> scan() => Stream.value([
    DuckAdvert(
      id: 'x',
      name: 'duck-10e4',
      ip: online ? '192.168.6.151' : null,
      hasAddressField: true,
      rssi: -55,
    ),
  ]);

  @override
  Future<DuckLink> connect(DuckAdvert duck) async => _Link(this);

  @override
  Future<bool> reachable(String ip) async => true;
}

/// 可以随时推送新广播的替身。
class _StreamRadio extends FakeRadio {
  final _adverts = StreamController<List<DuckAdvert>>.broadcast();
  void advertise(String ip, {bool secondDuck = false}) => _adverts.add([
    DuckAdvert(id: 'x', name: 'duck-10e4', ip: ip, hasAddressField: true, rssi: -55),
    if (secondDuck)
      const DuckAdvert(
        id: 'y', name: 'duck-second', ip: '192.168.6.30', hasAddressField: true, rssi: -48,
      ),
  ]);
  @override
  Stream<List<DuckAdvert>> scan() => _adverts.stream;
}

class _Link implements DuckLink {
  final FakeRadio radio;
  _Link(this.radio);
  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) async {
    radio.calls.add(method);
    switch (method) {
      case 'hello':
        return {'api_version': 40};
      case 'system.authenticate':
        if (radio.requiredPin != null && params!['pin'] != radio.requiredPin) {
          return {'authenticated': false, 'attempts_remaining': 2};
        }
        return {'authenticated': true};
      case 'net.status':
        radio.statusReads++;
        if (radio.pendingNetworkStatus case final pending?) return pending.future;
        if (radio.online) {
          return {'state': 'connected', 'ssid': 'Home', 'ip4': '192.168.6.151'};
        }
        return radio.joined
            ? {'state': 'connected', 'ssid': 'iPhone', 'ip4': '172.20.10.3'}
            : {'state': 'disconnected'};
      case 'net.scan':
        return {
          'networks': [
            {'ssid': 'Office', 'signal': 70, 'security': 'wpa_psk', 'saved': false},
          ],
        };
      case 'robot.health':
        return {'healthy': true, 'battery': {'volts': 7.6, 'percent': 64.0}, 'cpu_temp_c': 51.0};
      case 'robot.skills':
        return {
          'skills': [
            {'name': 'roulade'},
            {'name': 'moonwalk', 'path': '/home/radxa/moonwalk.onnx', 'duration': 3.5},
          ],
          'built_in': ['ground_pick', 'sit_toggle'],
        };
      case 'robot.init':
      case 'robot.enable':
      case 'robot.do':
        return {'accepted': true};
      case 'net.connect':
        if (params!['psk'] != 'right') return {'outcome': 'failed', 'reason': 'bad_key'};
        radio.joined = true;
        return {'outcome': 'connected', 'ssid': params['ssid'], 'ip4': '172.20.10.3'};
    }
    throw DuckRpcError('METHOD_NOT_FOUND');
  }

  @override
  Future<void> get closed => Completer<void>().future;
  @override
  Future<void> close() async {}
}

class _RecordingClient extends RobotClient {
  (String, int?, String?)? login;

  @override
  Future<void> connectLan(String host, {String? sshPassword, int? sshPort}) async {
    login = (host, sshPort, sshPassword);
  }
}

Future<RobotClient> _pump(WidgetTester tester, FakeRadio radio, {RobotClient? injected}) async {
  tester.view.physicalSize = const Size(390, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = injected ?? RobotClient();
  await tester.pumpWidget(
    MaterialApp(home: ControlScreen(client: client, radio: radio)),
  );
  await _settle(tester);
  return client;
}

Future<void> _dispose(WidgetTester tester, RobotClient client) async {
  await tester.pumpWidget(const SizedBox());
  client.dispose();
}

/// 扫描指示圈是无限动画，不能 pumpAndSettle；按帧推进一段时间即可。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  late FakeLan lan;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    lan = FakeLan();
    RobotClient.lanConnector = (host) async => lan;
  });
  tearDown(() => RobotClient.lanConnector = MediadLink.connect);

  testWidgets('A duck with a changed PIN asks for it', (tester) async {
    final radio = FakeRadio(requiredPin: '123456');
    final client = await _pump(tester, radio);
    await tester.tap(find.byKey(const Key('duck-duck-10e4')));
    await _settle(tester);
    // 出厂 PIN 被拒绝：出现 PIN 输入框
    expect(find.byKey(const Key('pairing-pin')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('pairing-pin')), '123456');
    await tester.tap(find.byKey(const Key('pairing-retry')));
    await _settle(tester);
    expect(find.byKey(const Key('pairing-pin')), findsNothing);
    expect(find.byKey(const Key('pairing-done')), findsOneWidget);
    await _dispose(tester, client);
  });

  testWidgets('Offline duck: pair over BLE, join the phone hotspot, get an IP', (tester) async {
    final radio = FakeRadio();
    final client = await _pump(tester, radio);
    // 连接页：蓝牙列表在上，“暂不连接蓝牙 · 直接调试连接”保留在下
    expect(find.byKey(const Key('nearby-ducks')), findsOneWidget);
    expect(find.byKey(const Key('debug-connect-section')), findsOneWidget);
    expect(find.text('未联网'), findsOneWidget);

    await tester.tap(find.byKey(const Key('duck-duck-10e4')));
    await _settle(tester);
    // 配对成功后可以直接控制，也可以主动设置网络。
    expect(radio.calls.take(3), ['hello', 'system.authenticate', 'net.status']);
    expect(find.text('蓝牙已连接'), findsOneWidget);
    expect(radio.calls, isNot(contains('net.scan')));
    await tester.tap(find.byKey(const Key('pairing-change-wifi')));
    await _settle(tester);
    expect(find.byKey(const Key('wifi-Office')), findsOneWidget);

    await tester.tap(find.byKey(const Key('use-hotspot')));
    await _settle(tester);
    await tester.enterText(find.byKey(const Key('hotspot-name')), 'iPhone');
    await tester.enterText(find.byKey(const Key('wifi-password')), 'wrong');
    await tester.tap(find.byKey(const Key('wifi-join')));
    await _settle(tester);
    expect(find.textContaining('密码不对'), findsOneWidget);

    // “再试一次”回到输入密码这一步，而不是从头开始
    await tester.tap(find.byKey(const Key('pairing-retry')));
    await _settle(tester);
    expect(find.byKey(const Key('wifi-password')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('wifi-password')), 'right');
    await tester.tap(find.byKey(const Key('wifi-join')));
    await _settle(tester);
    expect(find.textContaining('172.20.10.3 · 手机可以连到它'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pairing-done')));
    await _settle(tester);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('last_duck'), ['duck-10e4', '172.20.10.3']);

    // 蓝牙进入主页后，手机能连到它的 IP → 后台自动连上 WebRTC：全部功能解锁
    expect(client.viaLan, isTrue);
    expect(find.byKey(const Key('ble-teleop-hint')), findsNothing);
    expect(find.text('77%'), findsOneWidget);
    final relax = tester.widget<OutlinedButton>(
      find.ancestor(of: find.text('卸力'), matching: find.byType(OutlinedButton)),
    );
    expect(relax.onPressed, isNotNull);
    expect(find.byKey(const Key('action-roulade')), findsOneWidget);

    // 机器人推来实时状态 → 反馈新鲜，摇杆解锁
    lan.push('robot.state', {
      'joints': List<double>.filled(15, 0),
      'policy': 'walk',
      'safety': {'limp': false},
    });
    await _settle(tester);
    // 摇杆走 WebRTC（只发不等）
    final pad = tester.getCenter(find.byKey(const Key('left-joystick')));
    final gesture = await tester.startGesture(pad);
    await gesture.moveBy(const Offset(0, -40));
    lan.push('robot.state', {'joints': List<double>.filled(15, 0), 'policy': 'walk', 'safety': {'limp': false}});
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await _settle(tester);
    expect(lan.told, contains('robot.move'));
    await _dispose(tester, client);
  });

  testWidgets('No network at all: pair and use Bluetooth only', (tester) async {
    final status = Completer<Map<String, dynamic>>();
    final radio = FakeRadio()..pendingNetworkStatus = status;
    final client = await _pump(tester, radio);
    await tester.tap(find.byKey(const Key('duck-duck-10e4')));
    await _settle(tester);
    expect(find.text('蓝牙已连接'), findsOneWidget);
    expect(find.textContaining('可以查看电量和状态'), findsOneWidget);
    await tester.tap(find.text('进入机器人控制'));
    await _settle(tester);
    status.complete({'state': 'disconnected'});
    await tester.pump();
    expect(client.viaBle, isTrue);
    expect(find.byKey(const Key('ble-teleop-hint')), findsOneWidget);
    expect(find.text('64%'), findsOneWidget);
    expect(radio.calls, contains('robot.health'));
    expect(radio.calls, isNot(contains('net.scan')));
    await _dispose(tester, client);
  });

  testWidgets('Already-online duck takes the fast path', (tester) async {
    final radio = FakeRadio(online: true);
    final client = await _pump(tester, radio);
    expect(find.text('已联网 · 192.168.6.151'), findsOneWidget);
    await tester.tap(find.byKey(const Key('duck-duck-10e4')));
    await _settle(tester);
    expect(radio.calls.contains('net.scan'), isFalse);
    expect(find.textContaining('已连接 Wi-Fi「Home」'), findsOneWidget);
    expect(find.byKey(const Key('pairing-done')), findsOneWidget);
    await _dispose(tester, client);
  });

  testWidgets('Direct LAN connection does not send an SSH password', (tester) async {
    final client = _RecordingClient();
    await _pump(tester, FakeRadio(online: true), injected: client);
    final connect = find.text('连接设备');
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await _settle(tester);
    expect(client.login, ('192.168.6.151', 22, null));
    expect(find.byKey(const Key('direct-ssh-password')), findsNothing);
    await _dispose(tester, client);
  });

  testWidgets('Choosing Bluetooth discards a late startup LAN connection', (tester) async {
    const previousHost = '192.168.6.20';
    SharedPreferences.setMockInitialValues({
      'last_duck': <String>['previous-duck', previousHost],
    });
    final pending = Completer<LanLink>();
    final oldLan = FakeLan();
    var closed = false;
    unawaited(oldLan.closed.then<void>((_) => closed = true));
    final attempted = <String>[];
    RobotClient.lanConnector = (host) {
      attempted.add(host);
      return pending.future;
    };
    final radio = FakeRadio();
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: ControlScreen(radio: radio)));
    await _settle(tester);
    expect(attempted, [previousHost]);

    await tester.tap(find.byKey(const Key('duck-duck-10e4')));
    await _settle(tester);
    pending.complete(oldLan);
    await _settle(tester);
    expect(closed, isTrue);
    expect(oldLan.calls, isNot(contains('robot.subscribe')));

    await tester.tap(find.text('进入机器人控制'));
    await _settle(tester);
    expect(find.byKey(const Key('ble-teleop-hint')), findsOneWidget);
    expect(radio.calls, contains('robot.health'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Ambiguous discovery clears only a scan-filled address', (tester) async {
    final radio = _StreamRadio();
    final client = await _pump(tester, radio);
    final host = find.byKey(const Key('direct-host'));
    String shown() => tester.widget<TextField>(host).controller!.text;

    radio.advertise('192.168.6.20');
    await _settle(tester);
    expect(shown(), '192.168.6.20');
    radio.advertise('192.168.6.20', secondDuck: true);
    await _settle(tester);
    expect(shown(), isEmpty);

    await tester.enterText(host, '10.0.0.5');
    radio.advertise('192.168.6.20', secondDuck: true);
    await _settle(tester);
    expect(shown(), '10.0.0.5');
    await _dispose(tester, client);
    await radio._adverts.close();
  });

  testWidgets('A typed IP is not overwritten by later scan results', (tester) async {
    final radio = _StreamRadio();
    final client = await _pump(tester, radio);
    String shown() =>
        tester.widget<TextField>(find.byKey(const Key('direct-host'))).controller!.text;
    radio.advertise('192.168.6.20');
    await _settle(tester);
    expect(shown(), '192.168.6.20');
    radio.advertise('192.168.6.21'); // 路由器换了 IP：跟着更新
    await _settle(tester);
    expect(shown(), '192.168.6.21');
    await tester.enterText(find.byKey(const Key('direct-host')), '10.0.0.5');
    radio.advertise('192.168.6.22');
    await _settle(tester);
    expect(shown(), '10.0.0.5');
    await _dispose(tester, client);
  });

  testWidgets('Direct connection prefills and saves the selected SSH port', (tester) async {
    final client = await _pump(tester, FakeRadio(online: true));
    final port = find.byKey(const Key('direct-ssh-port'));
    final connect = find.text('连接设备');
    expect(tester.widget<TextField>(port).controller!.text, '22');
    await tester.enterText(port, '65536');
    await tester.ensureVisible(connect);
    await tester.tap(connect);
    await _settle(tester);
    expect(find.textContaining('SSH 端口须为 1–65535'), findsOneWidget);
    expect(client.connected, isFalse);
    await tester.enterText(port, '2222');
    await tester.tap(connect);
    await _settle(tester);
    expect(client.viaLan, isTrue);
    expect(client.sshPort, 2222);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('last_duck')?.last, '2222');

    await tester.tap(find.byKey(const Key('open-calibration')));
    await _settle(tester);
    final loginPort = find.byKey(const Key('ssh-port'));
    expect(tester.widget<TextFormField>(loginPort).initialValue, '2222');
    final password = find.byKey(const Key('ssh-password'));
    final field = tester.widget<EditableText>(
      find.descendant(of: password, matching: find.byType(EditableText)),
    );
    expect(field.controller.text, isEmpty);
    expect(field.obscureText, isTrue);
    await tester.tap(find.byKey(const Key('ssh-password-ok')));
    await _settle(tester);
    expect(find.text('请输入密码'), findsOneWidget);

    await tester.enterText(loginPort, '0');
    await tester.tap(find.byKey(const Key('ssh-password-ok')));
    await _settle(tester);
    expect(find.text('请输入 1–65535'), findsOneWidget);
    expect(find.byKey(const Key('ssh-password-ok')), findsOneWidget);
    await _dispose(tester, client);
  });
}
