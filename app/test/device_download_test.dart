import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wenxiang/utils/device_link.dart';

void main() {
  for (final validRange in [true, false]) {
    test('resume truncated APK with validRange=$validRange', () async {
      final cache = await Directory.systemTemp.createTemp('resume-test-');
      addTearDown(() => cache.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final ranges = <String?>[];
      server.listen((request) async {
        ranges.add(request.headers.value('range'));
        final response = request.response;
        if (ranges.length == 1) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 6\r\n'
              'Content-Type: application/vnd.android.package-archive\r\n'
              'Connection: close\r\n\r\nABCD');
          await socket.close();
          return;
        }
        response.statusCode = 206;
        response.headers
            .set('content-range', validRange ? 'bytes 4-5/6' : 'bytes 3-4/6');
        response.contentLength = 2;
        response.add('EF'.codeUnits);
        await response.close();
      });
      final download = downloadDeviceFile(
        Uri.http('127.0.0.1:${server.port}', '/files/demo.APK'),
        (_) {},
        DeviceDownloadCancellation(),
        cacheDirectory: cache,
      );
      if (validRange) {
        final result = await download;
        expect(result!.file.path, endsWith('data.apk'));
        expect(result.mime, 'application/vnd.android.package-archive');
        expect(await result.file.readAsString(), 'ABCDEF');
      } else {
        await expectLater(download, throwsFormatException);
        expect(
            await cache.list(recursive: true).where((e) => e is File).isEmpty,
            isTrue);
      }
      expect(ranges, [null, 'bytes=4-']);
    });
  }

  test('first download creates the cache and streams exact bytes', () async {
    final cache =
        await Directory.systemTemp.createTemp('device-download-test-');
    addTearDown(() => cache.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response
        ..headers.contentType = ContentType('application', 'pdf')
        ..contentLength = 3
        ..add([1, 2, 3])
        ..close();
    });
    final progress = <DeviceDownloadProgress>[];
    final result = await downloadDeviceFile(
      Uri.http('127.0.0.1:${server.port}', '/files/示例.pdf'),
      progress.add,
      DeviceDownloadCancellation(),
      cacheDirectory: cache,
    );
    expect(result!.name, '示例.pdf');
    expect(result.mime, 'application/pdf');
    expect(await result.file.readAsBytes(), [1, 2, 3]);
    expect(progress.first.received, 0);
    expect(progress.last.received, 3);
    expect(progress.last.total, 3);
  });
}
