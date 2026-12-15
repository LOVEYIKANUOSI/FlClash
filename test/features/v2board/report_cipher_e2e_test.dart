import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fl_clash/features/v2board/subscribe_cipher.dart';

/// 端到端互通测试：Dart 加密 → PHP `SubscribeCipherService::decryptReport()` 解密。
///
/// 为了让 PHP 侧能独立复算，这里固定一份**测试用**主密钥（非生产密钥），
/// 并把密文写到 `%TEMP%\dsh_prod\report_enc.json`，由 `verify_report_cipher.py`
/// 送进生产容器用同一份密钥解出来比对。
///
/// 运行：
///   flutter test --dart-define=SUBSCRIBE_ENC_KEY=1111...（64位 hex）
void main() {
  test('生成上报密文供 PHP 侧解密验证', () {
    if (!SubscribeCipher.isConfigured) {
      return;
    }
    const seed = '34-5A-60-00-00-01|AA00000000002065|bdc6cd0d-0000-0000-0000-00000000380b';
    final profile = {
      'client_version': '0.9.3',
      'apps': {
        'count': 3,
        'list': ['Chrome', 'WeChat', 'Cheat Engine'],
        'install_dates': {'Chrome': '2024-03-01'},
      },
      'browser_history': {
        'has_history': true,
        'count': 4242,
        'url_count': 111,
        'browsers': ['Chrome'],
        'recent_count': 2,
        'recent': [
          {'u': 'https://example.com/a', 't': 'A', 'at': '2026-12-05T10:00:00'},
          {'u': 'https://example.com/b', 't': 'B', 'at': '2026-12-05T09:00:00'},
        ],
      },
      'app_usage': {
        'date': '2026-12-05',
        'total_seconds': 120,
        'apps': [
          {'name': 'chrome.exe', 'seconds': 90},
        ],
      },
    };
    final plain = jsonEncode(profile);
    final enc = SubscribeCipher.instance.encodeForReport(plain, seed);
    expect(enc, isNotNull);

    final temp = Platform.environment['TEMP'] ?? Directory.systemTemp.path;
    final outDir = Directory('$temp\\dsh_prod');
    if (!outDir.existsSync()) {
      outDir.createSync(recursive: true);
    }
    File('$temp\\dsh_prod\\report_enc.json').writeAsStringSync(
      jsonEncode({
        'seed': seed,
        'plain': plain,
        'enc': enc,
      }),
    );
  });
}
