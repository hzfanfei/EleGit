import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

Future<Map<String, String>> readDevicePairing() async {
  if (!Platform.isAndroid) return const {};
  try {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.parent.path}/no_backup/device-pairing.json');
    final data = jsonDecode(await file.readAsString());
    if (data is! Map || data['app'] != 'cn.wenxiang.wenxiang') return const {};
    return Map<String, String>.from(data);
  } on FileSystemException {
    return const {};
  } on FormatException {
    return const {};
  }
}
