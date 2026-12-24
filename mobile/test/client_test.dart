import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:microduck_app/robot_client.dart';

void main() {
  test(
    'Native HTTP preserves gateway session, auth and command order',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final commands = <Map<String, dynamic>>[];
      server.listen((request) async {
        expect(request.headers.value('Authorization'), 'Bearer ${'x' * 32}');
        dynamic reply;
        if (request.uri.path == '/session') {
          reply = {'session': 'test-session'};
        } else {
          expect(request.headers.value('X-Session'), 'test-session');
          if (request.uri.path == '/snapshot') {
            reply = {
              'fresh': true,
              'bus': {'mode': 'motion'},
              'channels': {},
            };
          } else if (request.uri.path == '/command') {
            commands.add(jsonDecode(await utf8.decoder.bind(request).join()));
            reply = {'accepted': true};
          } else {
            reply = {'disconnected': true};
          }
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(reply));
        await request.response.close();
      });
      final client = RobotClient();
      try {
        await client.connect('http://127.0.0.1:${server.port}', 'x' * 32);
        expect(client.fresh, true);
        await client.send('move', {'vx': .08, 'vy': 0, 'vyaw': 0});
        await client.send('stop');
        expect(commands.map((c) => c['action']), ['move', 'stop']);
        expect(commands.map((c) => c['seq']), [1, 2]);
        await client.disconnect();
        expect(client.connected, false);
        expect(client.token, '');
      } finally {
        client.dispose();
        await server.close(force: true);
      }
    },
  );
}
