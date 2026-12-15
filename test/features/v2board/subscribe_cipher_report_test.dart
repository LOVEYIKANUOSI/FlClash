import 'package:flutter_test/flutter_test.dart';

import 'package:fl_clash/features/v2board/subscribe_cipher.dart';

/// 画像上报加密（`flclash-report-v1`）。
///
/// 运行：`flutter test --dart-define=SUBSCRIBE_ENC_KEY=<64 位 hex>`
/// 未注入密钥时只校验「返回 null（调用方回退明文）」分支。
void main() {
  group('SubscribeCipher.encodeForReport', () {
    test('未配置密钥时返回 null', () {
      if (SubscribeCipher.isConfigured) {
        // 已注入密钥的环境跳过本断言
        return;
      }
      final enc = SubscribeCipher.instance.encodeForReport(
        '{"a":1}',
        'MAC|DISK|GUID',
      );
      expect(enc, isNull);
    });

    test('种子为空时返回 null', () {
      if (!SubscribeCipher.isConfigured) {
        return;
      }
      final enc = SubscribeCipher.instance.encodeForReport('{"a":1}', '');
      expect(enc, isNull);
    });

    test('envelope 结构正确（v/alg/kid/did/blob）', () {
      if (!SubscribeCipher.isConfigured) {
        return;
      }
      const seed = '34-5A-60-00-00-00|AA00000000002065|bdc6cd0d-0000-0000-0000-00000000380b';
      final enc = SubscribeCipher.instance.encodeForReport(
        '{"hello":"world"}',
        seed,
      );
      expect(enc, isNotNull);
      expect(enc!['v'], 1);
      expect(enc['alg'], 'A256GCM');
      expect(enc['kid'], 'k1');
      expect(enc['did'], isA<String>());
      expect((enc['did'] as String).length, 8);
      expect(enc['blob'], isA<String>());
      expect(enc['blob'], isNotEmpty);
      // base64url 无填充
      expect((enc['blob'] as String).contains('='), isFalse);
    });

    test('同一负载两次加密密文不同（随机 nonce）', () {
      if (!SubscribeCipher.isConfigured) {
        return;
      }
      const seed = 'MAC|DISK|GUID';
      final a = SubscribeCipher.instance.encodeForReport('{"x":1}', seed);
      final b = SubscribeCipher.instance.encodeForReport('{"x":1}', seed);
      expect(a, isNotNull);
      expect(b, isNotNull);
      expect(a!['blob'], isNot(equals(b!['blob'])));
    });

    test('reportSeed 归一化：MAC 转大写、去空白', () {
      final seed = SubscribeCipher.reportSeed(
        mac: ' 34-5a-60-00-00-01 ',
        diskSerial: ' aa00 ',
        machineGuid: ' bdc6 ',
      );
      expect(seed, '34-5A-60-00-00-01|aa00|bdc6');
    });
  });
}
