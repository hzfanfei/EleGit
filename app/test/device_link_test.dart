import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wenxiang/utils/device_link.dart';

void main() {
  testWidgets('error dialog does not expose the signed URL', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = showDeviceFileDownload(
      tester.element(find.byType(Scaffold)),
      Uri.parse('https://example.test/files/demo.apk?grant=private'),
      downloader: (uri, progress, cancellation) async {
        throw HttpException('服务器返回 403', uri: uri);
      },
    );
    await tester.pumpAndSettle();
    expect(find.text('下载失败'), findsOneWidget);
    expect(find.text('服务器返回 403'), findsOneWidget);
    expect(find.textContaining('grant='), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
  });

  testWidgets('shows progress and opens the downloaded file', (tester) async {
    final directory = Directory.systemTemp.createTempSync('device-link-test-');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });
    final file = File('${directory.path}/data')..writeAsBytesSync([1, 2, 3]);
    final release = Completer<void>();
    final nearlyDone = Completer<void>();
    final opened = <String>[];
    final saved = <String>[];
    late Future<bool> result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () {
                result = showDeviceFileDownload(
                  context,
                  Uri.parse('https://example.test/files/demo.apk'),
                  downloader: (uri, onProgress, cancellation) async {
                    onProgress(
                        const DeviceDownloadProgress(50 * 1024, 100 * 1024));
                    await nearlyDone.future;
                    onProgress(const DeviceDownloadProgress(102399, 102400));
                    await release.future;
                    return DeviceDownloadedFile(
                      file: file,
                      name: 'demo.apk',
                      mime: 'application/vnd.android.package-archive',
                    );
                  },
                  openFile: (downloaded) async {
                    opened.add(downloaded.name);
                    return true;
                  },
                  saveFile: (downloaded) async {
                    saved.add(downloaded.name);
                    return true;
                  },
                );
              },
              child: const Text('下载'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('下载'));
    await tester.pump();
    expect(find.text('正在下载'), findsOneWidget);
    expect(find.byKey(const Key('device-download-progress')), findsOneWidget);
    expect(find.text('已下载 50.0 KB / 100.0 KB（50%）'), findsOneWidget);

    nearlyDone.complete();
    await tester.pump();
    expect(find.textContaining('（99%）'), findsOneWidget);
    expect(find.text('打开'), findsNothing);
    release.complete();
    await tester.pump();
    expect(find.text('下载完成'), findsOneWidget);
    expect(find.text('打开'), findsOneWidget);
    expect(find.text('另存'), findsOneWidget);

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(opened, ['demo.apk']);
    expect(saved, isEmpty);
  });

  testWidgets('can save the downloaded file', (tester) async {
    final directory = Directory.systemTemp.createTempSync('device-link-test-');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });
    final file = File('${directory.path}/data')..writeAsBytesSync([1, 2, 3]);
    final opened = <String>[];
    final saved = <String>[];
    late Future<bool> result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () {
                result = showDeviceFileDownload(
                  context,
                  Uri.parse('https://example.test/files/demo.pdf'),
                  downloader: (uri, onProgress, cancellation) async =>
                      DeviceDownloadedFile(
                    file: file,
                    name: 'demo.pdf',
                    mime: 'application/pdf',
                  ),
                  openFile: (downloaded) async {
                    opened.add(downloaded.name);
                    return true;
                  },
                  saveFile: (downloaded) async {
                    saved.add(downloaded.name);
                    return true;
                  },
                );
              },
              child: const Text('下载'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('下载'));
    await tester.pump();
    await tester.tap(find.text('另存'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 30 && directory.existsSync(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(directory.existsSync(), isFalse);
    expect(await result, isTrue);
    expect(saved, ['demo.pdf']);
    expect(opened, isEmpty);
  });

  testWidgets('cancels an active download', (tester) async {
    final opened = <String>[];
    final saved = <String>[];
    late Future<bool> result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () {
                result = showDeviceFileDownload(
                  context,
                  Uri.parse('https://example.test/files/demo.apk'),
                  downloader: (uri, onProgress, cancellation) async {
                    onProgress(const DeviceDownloadProgress(1, -1));
                    while (!cancellation.cancelled) {
                      await Future<void>.delayed(
                          const Duration(milliseconds: 1));
                    }
                    return null;
                  },
                  openFile: (downloaded) async {
                    opened.add(downloaded.name);
                    return true;
                  },
                  saveFile: (downloaded) async {
                    saved.add(downloaded.name);
                    return true;
                  },
                );
              },
              child: const Text('下载'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('下载'));
    await tester.pump();
    expect(find.text('正在下载'), findsOneWidget);
    await tester.tap(find.byKey(const Key('device-download-cancel')));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(find.byKey(const Key('device-download-dialog')), findsNothing);
    expect(opened, isEmpty);
    expect(saved, isEmpty);
  });
}
