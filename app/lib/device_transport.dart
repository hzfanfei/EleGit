import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'transport_identity.dart';

/// The outer WebSocket transports only TLS records, never HTTP headers or URLs.
class DeviceTransport extends HttpOverrides {
  static final _lan = <String>{};
  static void install() => HttpOverrides.global = DeviceTransport();
  static bool protects(Uri uri) =>
      uri.host == protectedHost || _lan.contains(uri.authority);
  static void protectLan(Uri uri) => _lan.add(uri.authority);
  final _trust = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(serverCertificate));

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, _, __) async {
      if (!protects(uri)) {
        if (uri.isScheme('https')) {
          return SecureSocket.startConnect(uri.host, uri.port,
              context: context);
        }
        return Socket.startConnect(uri.host, uri.port);
      }
      final outer = super.createHttpClient(null)
        ..connectionTimeout = const Duration(seconds: 10);
      final bridge = _Bridge(outer);
      final endpoint = Uri(
        scheme:
            uri.host == protectedHost || uri.isScheme('https') ? 'wss' : 'ws',
        host: uri.host,
        port: uri.host == protectedHost ? 443 : uri.port,
        path: tunnelPath,
      );
      return ConnectionTask.fromSocket(
        bridge.open(endpoint, _trust).timeout(const Duration(seconds: 15),
            onTimeout: () {
          bridge.close();
          throw const SocketException('Device TLS timed out');
        }),
        bridge.close,
      );
    };
    return client;
  }
}

class _Bridge {
  _Bridge(this.outer);
  final HttpClient outer;
  Socket? peer;
  Socket? client;
  WebSocket? ws;
  bool closed = false;
  bool sending = false;

  void close() {
    if (closed) return;
    closed = true;
    peer?.destroy();
    client?.destroy();
    outer.close(force: true);
    ws?.pingInterval = null;
    if (!sending) ws?.close().ignore();
  }

  Future<SecureSocket> open(Uri endpoint, SecurityContext trust) async {
    try {
      final channel = await WebSocket.connect(endpoint.toString(),
          customClient: outer, compression: CompressionOptions.compressionOff);
      if (closed) {
        channel.close().ignore();
        throw const SocketException('Cancelled');
      }
      ws = channel..pingInterval = const Duration(seconds: 25);
      // dart:io upgrades a connected Socket. The short-lived loopback pair
      // passes ciphertext only. Reject any unrelated loopback connection.
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      try {
        final accepted = listener.first.timeout(const Duration(seconds: 3));
        final socket =
            client = await Socket.connect(listener.address, listener.port);
        final local = peer = await accepted;
        if (closed || local.remotePort != socket.port) {
          local.destroy();
          socket.destroy();
          throw const SocketException('Unexpected local connection');
        }
        local.setOption(SocketOption.tcpNoDelay, true);
        socket.setOption(SocketOption.tcpNoDelay, true);
        // A WebSocket sink cannot be closed while addStream owns it.
        sending = true;
        channel.addStream(local).whenComplete(() {
          sending = false;
          if (closed) {
            channel.close().ignore();
          } else {
            close();
          }
        }).ignore();
        local.addStream(channel.cast<List<int>>()).whenComplete(close).ignore();
        final secure = await SecureSocket.secure(socket,
            host: protectedHost, context: trust);
        client = secure;
        return secure;
      } finally {
        await listener.close();
      }
    } catch (_) {
      close();
      rethrow;
    }
  }
}
