import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:microduck_app/device_profile.dart';
import 'package:microduck_app/duck_ble.dart';
import 'package:microduck_app/robot_client.dart';
import 'package:microduck_app/robot_links.dart';

import 'fake_lan.dart';

class _Peer implements PeerActions {
  final ice = <String>[];
  @override
  Future<String> answer(String offerSdp) async => 'ANSWER-for-$offerSdp';
  @override
  Future<void> addIce(String candidate, int? sdpMLineIndex, String? sdpMid) async => ice.add(candidate);
}

void main() {
  test('ToF ignores empty or failed zones and preserves legacy distances', () {
    expect(tofRanges({
      'distance_mm': [24, 850, 661, 90, -1],
      'status': [255, 5, 9, 6, 5],
      'target_count': [0, 1, 0, 1, 1],
    }), [null, 850, null, null, null]);
    expect(tofRanges({'distance_mm': [24, 850], 'status': [255, 5]}), [null, 850]);
    expect(tofRanges({'distance_mm': [200, -1]}), [200, null]);
  });

  test('V360 uses native behavior commands and reads the active mode from feedback', () async {
    final previous = RobotClient.lanConnector;
    final old = FakeLan();
    final current = FakeLan()..api = 67;
    RobotClient.lanConnector = (host) async => host == 'old.local' ? old : current;
    final client = RobotClient();
    addTearDown(() async {
      await client.disconnect();
      client.dispose();
      RobotClient.lanConnector = previous;
    });
    await client.connectLan('old.local', sshPort: 22);
    expect(client.supportsV360, isFalse);
    await client.setBehavior(DuckBehavior.explore);
    expect(old.calls, isNot(contains('robot.autonomous')));

    await client.connectLan('new.local', sshPort: 22);
    current.push('robot.state', {'policy': 'held', 'safety': {'limp': false}});
    await Future<void>.delayed(Duration.zero);
    await client.poll();
    expect(client.supportsV360, isTrue);
    await client.setBehavior(DuckBehavior.laser);
    expect(current.calls, isNot(contains('robot.laserTrack')));
    await client.setBehavior(DuckBehavior.explore);
    expect(current.calls.last, 'robot.autonomous');

    current.push('robot.state', {'autonomous': true, 'laser': {}, 'policy': 'walk',
      'safety': {'limp': false, 'picked_up': true}});
    await Future<void>.delayed(Duration.zero);
    await client.poll();
    expect(client.activeBehavior, DuckBehavior.explore);
    expect(client.pickedUp, isTrue);
    await client.setBehavior(null);
    expect(current.calls.sublist(current.calls.length - 2),
        ['robot.autonomous', 'robot.laserTrack']);
  });

  test('host input is normalised to a bare address', () {
    expect(normalizeHost('http://192.168.6.151:8099/'), '192.168.6.151');
    expect(normalizeHost(' radxa@duck.local '), 'duck.local');
    expect(normalizeHost('10.0.0.5'), '10.0.0.5');
  });

  test('signalling follows mediad: welcome → list → startSession → answer the offer', () async {
    final sent = <Map<String, dynamic>>[];
    final peer = _Peer();
    final m = SignallingMachine(sent.add, peer);
    await m.onMessage({'type': 'welcome', 'peerId': 'me'});
    expect(sent.last, {'type': 'list'});
    await m.onMessage({'type': 'list', 'producers': [{'id': 'robot-1', 'meta': {}}]});
    expect(sent.last, {'type': 'startSession', 'peerId': 'robot-1'});
    await m.onMessage({'type': 'sessionStarted', 'sessionId': 's1'});
    await m.onMessage({'type': 'peer', 'sessionId': 's1', 'sdp': {'type': 'offer', 'sdp': 'OFFER'}});
    expect(sent.last, {'type': 'peer', 'sessionId': 's1', 'sdp': {'type': 'answer', 'sdp': 'ANSWER-for-OFFER'}});
    await m.onMessage({'type': 'peer', 'sessionId': 's1', 'ice': {'candidate': 'c1', 'sdpMLineIndex': 0}});
    expect(peer.ice, ['c1']);
    // 另一个会话的消息不处理
    await m.onMessage({'type': 'peer', 'sessionId': 'other', 'ice': {'candidate': 'c2'}});
    expect(peer.ice, ['c1']);
    m.localIce('mine', 0);
    expect(sent.last['ice'], {'candidate': 'mine', 'sdpMLineIndex': 0});
  });

  test('no producer yet is reported in plain words', () async {
    final m = SignallingMachine((_) {}, _Peer());
    await m.onMessage({'type': 'list', 'producers': []});
    expect(await m.failure, contains('mediad'));
  });

  test('control channel: replies by id, tell does not wait, notifications stream', () async {
    final out = <String>[];
    late ControlRpc rpc;
    rpc = ControlRpc((text) {
      out.add(text);
      final req = jsonDecode(text) as Map;
      if (req['method'] == 'robot.health') {
        rpc.onMessage(jsonEncode({'jsonrpc': '2.0', 'id': req['id'], 'result': {'healthy': true}}));
      }
      if (req['method'] == 'robot.relax') {
        rpc.onMessage(jsonEncode({'jsonrpc': '2.0', 'id': req['id'], 'error': {'code': -1, 'message': '不行'}}));
      }
    });
    final notes = <String>[];
    rpc.notifications.listen((n) => notes.add(n['method'] as String));
    expect(await rpc.call('robot.health'), {'healthy': true});
    expect(() => rpc.call('robot.relax'), throwsA(isA<DuckRpcError>()));
    rpc.tell('robot.move', {'vx': .1, 'vy': 0, 'vyaw': 0});
    expect(jsonDecode(out.last)['method'], 'robot.move');
    rpc.onMessage(jsonEncode({'jsonrpc': '2.0', 'method': 'robot.state', 'params': {}}));
    await Future<void>.delayed(Duration.zero);
    expect(notes, ['robot.state']);
  });

  test('robotd over SSH: one line out, one line back, refusals surface', () async {
    Future<dynamic> run(List<String> chunks) {
      final c = StreamController<Uint8List>();
      final req = <int>[];
      final f = robotdRequest(c.stream, req.addAll, 'robot.busStatus', null);
      for (final x in chunks) {
        c.add(Uint8List.fromList(utf8.encode(x)));
      }
      c.close();
      return f;
    }

    expect(await run(['{"jsonrpc":"2.0","id":1,', '"result":{"mode":"commissioning"}}\n']), {'mode': 'commissioning'});
    expect(() => run(['{"jsonrpc":"2.0","id":1,"result":{"accepted":false,"reason":"扭矩未断开"}}\n']),
        throwsA(predicate((e) => '$e'.contains('扭矩未断开'))));
    expect(() => run(['{"jsonrpc":"2.0","id":1,"error":{"message":"bad"}}\n']), throwsA(isA<DuckRpcError>()));
  });

  test('sudo failures read like the kissqy console', () {
    expect(sudoFailure(0, '', passwordGiven: true), isNull);
    expect(sudoFailure(1, 'Sorry, try again.', passwordGiven: true), contains('密码不正确'));
    expect(sudoFailure(1, 'sudo: a password is required', passwordGiven: false), contains('sudo 密码'));
  });

  test('client over LAN: teleop is told, discrete calls answered, SSH-only actions ask for SSH', () async {
    final lan = FakeLan();
    RobotClient.lanConnector = (host) async {
      expect(host, '10.0.0.5');
      return lan;
    };
    final client = RobotClient();
    await client.connectLan('http://10.0.0.5:8099');
    expect(client.viaLan, isTrue);
    expect(lan.calls, containsAll(['robot.subscribe', 'tof.stream', 'robot.health']));

    lan.push('robot.state', {
      'joints': List<double>.generate(15, (i) => i / 10),
      'policy': 'walk',
      'safety': {'limp': false},
    });
    await Future<void>.delayed(Duration.zero);
    expect(client.pushedJoints.value?['left_knee'], closeTo(.3, 1e-9));
    await client.poll();
    expect(client.fresh, isTrue);
    expect(client.mode, 'motion');
    expect(client.policyRunning, isTrue);
    expect(client.batteryPercent, 77.0);
    expect(client.canTeleop, isTrue);

    await client.send('move', {'vx': .1, 'vy': 0.0, 'vyaw': 0.0});
    expect(lan.told, ['robot.move']);
    await client.send('relax');
    expect(lan.calls.last, 'robot.relax');
    expect(() => client.send('drive_mode', {'mode': 'roller'}), throwsA(predicate((e) => '$e'.contains('SSH'))));
    await client.disconnect();
    client.dispose();
    RobotClient.lanConnector = MediadLink.connect;
  });
  test('missing robotd method and missing service.sh say this is not a kissqy firmware', () async {
    final c = StreamController<Uint8List>();
    final f = robotdRequest(c.stream, (_) {}, 'robot.busCommand', null);
    c.add(Uint8List.fromList(utf8.encode('{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"x"}}\n')));
    await c.close();
    await expectLater(f, throwsA(predicate((e) => '$e'.contains('kissqy'))));
    expect(sudoFailure(127, 'bash: /opt/robot/feetech-ft5-r5/service.sh: No such file or directory', passwordGiven: true),
        contains('kissqy'));
  });

  test('SSH host key: first sight is remembered, a changed key is refused', () {
    final key = Uint8List.fromList([1, 2, 3]);
    final first = HostKeyCheck(null);
    expect(first.verify('ssh-ed25519', key), isTrue);
    expect(first.seen, 'ssh-ed25519 01:02:03');
    expect(HostKeyCheck(first.seen).verify('ssh-ed25519', key), isTrue);
    final spoof = HostKeyCheck(first.seen);
    expect(spoof.verify('ssh-ed25519', Uint8List.fromList([9, 9, 9])), isFalse);
    expect(spoof.changed, isTrue);
  });

  test('host key store forgets', () async {
    final store = MemoryHostKeyStore();
    await store.write('10.0.0.5', 'k');
    expect(await store.read('10.0.0.5'), 'k');
    await store.forget('10.0.0.5');
    expect(await store.read('10.0.0.5'), isNull);
  });

  test('LAN handshake refuses old firmware and reads the real drive mode', () async {
    final old = FakeLan()..api = 20;
    RobotClient.lanConnector = (host) async => old;
    final client = RobotClient();
    await expectLater(client.connectLan('10.0.0.5'), throwsA(predicate((e) => '$e'.contains('太旧'))));
    expect(client.connected, isFalse);

    final lan = FakeLan()..driveMode = 'roller';
    RobotClient.lanConnector = (host) async => lan;
    await client.connectLan('10.0.0.5');
    await Future<void>.delayed(Duration.zero);
    expect(client.firmwareApi, 40);
    expect(client.driveSubMode, 'roller'); // 不再默认“行走”
    await client.disconnect();
    client.dispose();
    RobotClient.lanConnector = MediadLink.connect;
  });

  test('LAN drop reconnects by itself and stays on the main page; a manual disconnect does not', () async {
    final first = FakeLan(), second = FakeLan();
    var opened = 0;
    RobotClient.lanConnector = (host) async => opened++ == 0 ? first : second;
    final client = RobotClient();
    await client.connectLan('10.0.0.5');
    expect(opened, 1);

    await first.close(); // 连接意外中断
    await Future<void>.delayed(Duration.zero);
    expect(client.reconnecting, isTrue);
    expect(client.connected, isTrue); // 留在主页，不跳回连接页
    expect(() => client.send('relax'), throwsA(predicate((e) => '$e'.contains('重连'))));

    for (var i = 0; i < 40 && client.rtc != second; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(client.rtc, same(second));
    expect(client.reconnecting, isFalse);
    expect(client.viaLan, isTrue);

    await client.disconnect(); // 主动断开：不再重连
    await second.close();
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(opened, 2);
    expect(client.connected, isFalse);
    expect(client.sshPassword, isNull);
    client.dispose();
    RobotClient.lanConnector = MediadLink.connect;
  });

  test('a late background retry cannot replace a newer LAN connection', () async {
    const oldHost = '10.0.0.5', newHost = '10.0.0.6';
    final old = FakeLan(), lateRetry = FakeLan(), next = FakeLan();
    final retryStarted = Completer<void>();
    final retry = Completer<LanLink>();
    var openedOld = false;
    RobotClient.lanConnector = (host) async {
      if (host == newHost) return next;
      if (!openedOld) {
        openedOld = true;
        return old;
      }
      retryStarted.complete();
      return retry.future;
    };
    addTearDown(() => RobotClient.lanConnector = MediadLink.connect);
    final client = RobotClient();
    addTearDown(client.dispose);
    await client.connectLan(oldHost);
    await old.close();
    await retryStarted.future;

    await client.connectLan(newHost);
    retry.complete(lateRetry);
    await lateRetry.closed.timeout(const Duration(seconds: 2));
    expect(client.lanHost, newHost);
    expect(client.rtc, same(next));
    expect(lateRetry.calls, isNot(contains('robot.subscribe')));
    await client.disconnect();
  });
}
