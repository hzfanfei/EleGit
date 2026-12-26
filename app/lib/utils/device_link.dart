import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../device_transport.dart';

/// Browsers cannot use the pinned transport. Save companion files through
/// Android's system document picker without forwarding the signed URL.
Future<bool> openDeviceLink(Uri uri) async {
  if (!DeviceTransport.protects(uri) ||
      !(uri.path.startsWith('/files/') ||
          uri.path.startsWith('/temporary-files/'))) {
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }
  if (!Platform.isAndroid) return false;
  const channel = MethodChannel('cn.wenxiang.wenxiang/save_file');
  final client = HttpClient();
  Directory? temp;
  try {
    final name =
        uri.pathSegments.last.replaceAll(RegExp(r'[/\\\x00-\x1f]'), '_');
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 45));
    if (response.statusCode != 200) return false;
    temp = await (await getTemporaryDirectory()).createTemp('device-download-');
    final file = File('${temp.path}/data');
    await response.timeout(const Duration(seconds: 45)).pipe(file.openWrite());
    return await channel.invokeMethod<bool>('save', {
          'name': name,
          'mime': response.headers.contentType?.mimeType ??
              'application/octet-stream',
          'file': file.path,
        }) ??
        false;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
    await temp?.delete(recursive: true);
  }
}
