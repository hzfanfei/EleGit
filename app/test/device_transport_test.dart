import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import '../lib/device_transport.dart';
import '../lib/transport_identity.dart';

void main() {
  test('untrusted relay gets only a TLS handshake, never a fallback request',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = Uri.parse('http://127.0.0.1:${server.port}');
    DeviceTransport.protectLan(root);
    final client = DeviceTransport().createHttpClient(null);
    var attempts = 0;
    final relay = server.listen((request) async {
      attempts++;
      expect(request.uri.toString(), tunnelPath);
      expect(request.headers.value('authorization'), isNull);
      expect(request.headers.value('x-wenxiang-key'), isNull);
      final ws = await WebSocketTransformer.upgrade(request);
      final bytes = await ws.first as List<int>;
      expect(bytes.first, 22); // TLS handshake
      expect(latin1.decode(bytes), isNot(contains('private-marker')));
      await ws.close();
    });
    try {
      await expectLater(() async {
        final req = await client.getUrl(root.resolve('/private-marker'));
        req.headers.set('Authorization', 'Bearer private-marker');
        await req.close();
      }(), throwsA(anything));
      expect(attempts, 1);
    } finally {
      client.close(force: true);
      await server.close(force: true);
      await relay.cancel();
    }
  });
}
