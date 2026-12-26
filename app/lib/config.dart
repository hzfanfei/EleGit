import 'device_pairing.dart';
import 'generated/env_defaults.dart' show kDefaultPublicUrl;

class AppEnv {
  static const publicUrl = String.fromEnvironment(
    'WENXIANG_PUBLIC_URL',
    defaultValue: kDefaultPublicUrl,
  );
  static String apiKey = '';
  static String secondaryApiKey = '';

  static Future<void> loadPairing() async {
    final pairing = await readDevicePairing();
    apiKey = pairing['key'] ?? '';
    secondaryApiKey = pairing['secondary'] ?? '';
  }

  static const secondaryPublicUrl = String.fromEnvironment(
    'WENXIANG_SECONDARY_PUBLIC_URL',
    defaultValue: 'https://wenxianggs.nas.cpolar.cn',
  );
}
