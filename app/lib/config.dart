import 'generated/env_defaults.dart';

class AppEnv {
  static const publicUrl = String.fromEnvironment(
    'WENXIANG_PUBLIC_URL',
    defaultValue: kDefaultPublicUrl,
  );
  static const apiKey = String.fromEnvironment(
    'WENXIANG_API_KEY',
    defaultValue: kDefaultApiKey,
  );
  static const secondaryPublicUrl = String.fromEnvironment(
    'WENXIANG_SECONDARY_PUBLIC_URL',
    defaultValue: 'https://wenxianggs.nas.cpolar.cn',
  );
  static const secondaryApiKey = String.fromEnvironment(
    'WENXIANG_SECONDARY_API_KEY',
  );
}
