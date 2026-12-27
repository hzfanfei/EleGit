import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wenxiang/utils/device_link.dart';

void main() {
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
