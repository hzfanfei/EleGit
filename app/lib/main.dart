import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'config.dart';
import 'device_transport.dart';

import 'app_brand.dart';
import 'diagnostics/client_error_log.dart';
import 'screens/shell_page.dart';
import 'theme.dart';
import 'utils/notification_center.dart';

Future<void> main() async {
  DeviceTransport.install();
  WidgetsFlutterBinding.ensureInitialized();
  await AppEnv.loadPairing();
  final previous = FlutterError.onError;
  FlutterError.onError = (details) {
    ClientErrorLog.instance.note(
      message: details.exceptionAsString(),
      stack: details.stack?.toString() ?? '',
      kind: 'flutter',
    );
    if (previous != null) {
      previous(details);
    } else {
      FlutterError.presentError(details);
    }
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    ClientErrorLog.instance.note(
      message: error.toString(),
      stack: stack.toString(),
      kind: 'platform',
    );
    return false;
  };
  NotificationCenter.instance.initPlatform().then((_) {
    return NotificationCenter.instance.hydrateFromPrefs();
  }).catchError((Object err) {
    debugPrint('NotificationCenter boot failed: $err');
  });
  runApp(const WenxiangApp());
}

class WenxiangApp extends StatelessWidget {
  const WenxiangApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppBrand.label,
      debugShowCheckedModeBanner: false,
      theme: wenxiangTheme(),
      home: const ShellPage(),
    );
  }
}


// A headless engine keeps inbox polling independent of the paused UI isolate.
@pragma('vm:entry-point')
void syncInbox() {
  DeviceTransport.install();
  WidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cn.wenxiang.wenxiang/inbox_http');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  channel.setMethodCallHandler((call) async {
    final args = Map<String, dynamic>.from(call.arguments as Map);
    final root = Uri.parse(args['root'] as String);
    if (args['protected'] == true) DeviceTransport.protectLan(root);
    final request = await client.openUrl(call.method, root.resolve(args['path'] as String))
        .timeout(const Duration(seconds: 12));
    request.followRedirects = false;
    request.headers.set('X-Wenxiang-Key', args['key'] as String);
    final response = await request.close().timeout(const Duration(seconds: 10));
    final body = await utf8.decodeStream(response.timeout(const Duration(seconds: 10)));
    return response.statusCode ~/ 100 == 2 ? body : null;
  });
}
