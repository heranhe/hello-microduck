import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:microduck_app/duck_ble.dart';

/// 固件 adv.rs 测试里的同一组数据：公司 ID 0xFFFF（小端）+ 192.168.1.42。
Uint8List advData(List<int> ip, {int company = 0xFFFF, bool extended = false}) =>
    Uint8List.fromList([company & 0xff, company >> 8, ...ip, if (extended) 0x01]);

class _ScriptedLink implements DuckLink {
  final Map<String, dynamic Function(Map<String, dynamic>?)> answers;
  final calls = <String>[];
  _ScriptedLink(this.answers);
  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? params]) async {
    calls.add(method);
    final answer = answers[method];
    if (answer == null) throw DuckRpcError('METHOD_NOT_FOUND $method', -32601);
    return answer(params);
  }

  @override
  Future<void> get closed => Future<void>.value();
  @override
  Future<void> close() async {}
}

void main() {
  test('advertisement carries the robot IPv4, zero means not online', () {
    expect(parseDuckAddress(advData([192, 168, 1, 42])), (true, '192.168.1.42'));
    expect(parseDuckAddress(advData([192, 168, 1, 42], extended: true)), (true, '192.168.1.42'));
    expect(parseDuckAddress(advData([0, 0, 0, 0])), (true, null));
    expect(parseDuckAddress(advData([10, 0, 0, 1], company: 0x004C)), (false, null));
    expect(parseDuckAddress(Uint8List(0)), (false, null));
  });

  test('legacy and extended twins merge into one robot', () {
    const a = DuckAdvert(id: 'a', name: 'duck-10e4', ip: null, hasAddressField: true, rssi: -50);
    const b = DuckAdvert(id: 'b', name: 'duck-10e4', ip: '192.168.1.42', hasAddressField: true, rssi: -70);
    const c = DuckAdvert(id: 'c', name: 'duck-2201', ip: null, hasAddressField: true, rssi: -40);
    final merged = mergeTwins([a, b, c]);
    expect(merged.map((d) => d.name), ['duck-2201', 'duck-10e4']);
    expect(merged.last.ip, '192.168.1.42');
  });

  test('two unnamed advertisers remain ambiguous after merging', () {
    const a = DuckAdvert(id: 'a', name: unnamedDuck, ip: '192.168.6.20', hasAddressField: true, rssi: -50);
    const b = DuckAdvert(id: 'b', name: unnamedDuck, ip: '192.168.6.21', hasAddressField: true, rssi: -60);
    final merged = mergeTwins([a, b]);
    expect(merged.map((duck) => duck.id), ['a', 'b']);
    expect(pickAddress(merged), isNull);
  });

  test('lines reassemble across notification chunks', () {
    final framer = LineFramer();
    expect(framer.feed(utf8.encode('{"id":1,"res')), isEmpty);
    expect(framer.feed(utf8.encode('ult":true}\n{"id":2')), ['{"id":1,"result":true}']);
    expect(framer.feed(utf8.encode(',"result":2}\n')), ['{"id":2,"result":2}']);
    expect(() => framer.feed(List.filled(maxReplyLine + 1, 0x61)), throwsFormatException);
  });

  test('writes split at MTU-3, never above 512, newline-terminated', () {
    final chunks = chunkLine('x' * 1000, 514);
    expect(chunks.map((c) => c.length), [512, 489]);
    expect(chunks.last.last, 0x0A);
    expect(chunkLine('{}', 5).first.length, 3); // 至少 20 字节一片，短消息一片发完
  });

  test('JSON-RPC matches replies by id, errors surface as DuckRpcError', () async {
    final sent = <int>[];
    late NdjsonRpc rpc;
    rpc = NdjsonRpc(
      payloadSize: () => 20,
      write: (chunk) async {
        sent.addAll(chunk);
        if (chunk.last == 0x0A) {
          final request = jsonDecode(utf8.decode(sent)) as Map;
          sent.clear();
          final reply = request['method'] == 'boom'
              ? {'jsonrpc': '2.0', 'id': request['id'], 'error': {'code': -32000, 'message': '不行'}}
              : {'jsonrpc': '2.0', 'id': request['id'], 'result': {'ok': request['method']}};
          final bytes = utf8.encode('${jsonEncode(reply)}\n');
          // 回复也分两片到达
          rpc.onBytes(bytes.sublist(0, 7));
          rpc.onBytes(bytes.sublist(7));
        }
      },
    );
    expect(await rpc.call('net.status', null), {'ok': 'net.status'});
    expect(() => rpc.call('boom', null), throwsA(isA<DuckRpcError>()));
  });

  test('pairing refuses old firmware and authenticates with the factory PIN', () async {
    final old = DuckSession(_ScriptedLink({'hello': (_) => {'api_version': 20}}));
    expect(() => old.pair(), throwsA(isA<DuckRpcError>()));

    String? pin;
    final link = _ScriptedLink({
      'hello': (_) => {'api_version': 40},
      'system.authenticate': (p) {
        pin = p!['pin'] as String;
        return {'authenticated': true};
      },
    });
    expect(await DuckSession(link).pair(), 40);
    expect(pin, '000000');
    expect(link.calls, ['hello', 'system.authenticate']);
  });

  test('a rejected PIN comes back as an auth error that asks for the right PIN', () async {
    final session = DuckSession(_ScriptedLink({
      'hello': (_) => {'api_version': 40},
      'system.authenticate': (_) => throw const DuckRpcError('pin rejected', 14),
    }));
    await expectLater(session.pair(), throwsA(isA<DuckAuthError>()));
    await expectLater(session.pair(pin: '123456'), throwsA(predicate((e) => '$e'.contains('PIN 不对'))));
  });

  test('joining Wi-Fi reports a wrong password in plain words', () async {
    final session = DuckSession(_ScriptedLink({
      'net.connect': (p) => p!['psk'] == 'right'
          ? {'outcome': 'connected', 'ssid': p['ssid'], 'ip4': '172.20.10.3'}
          : {'outcome': 'failed', 'reason': 'bad_key'},
    }));
    expect(
      () => session.joinWifi('iPhone', 'wrong'),
      throwsA(predicate((e) => '$e'.contains('密码不对'))),
    );
    expect(await session.joinWifi('iPhone', 'right'), '172.20.10.3');
  });

  test('pickAddress never guesses between ducks', () {
    DuckAdvert duck(String name, String? ip) =>
        DuckAdvert(id: name, name: name, ip: ip, hasAddressField: true, rssi: -60);
    final a = duck('duck-a', '192.168.6.20'), b = duck('duck-b', '192.168.6.21');
    expect(pickAddress([]), isNull);
    expect(pickAddress([duck('duck-a', null)]), isNull);
    expect(pickAddress([a]), '192.168.6.20');
    expect(pickAddress([a, b]), isNull);
    expect(pickAddress([a, b], savedName: 'duck-b'), '192.168.6.21');
    expect(pickAddress([a], savedName: 'duck-b'), isNull);
    expect(pickAddress([a], savedName: unnamedDuck), '192.168.6.20');
  });
}
