import 'package:fl_clash/common/task.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('resolveDnsDetour', () {
    test('prefers the profile MATCH target', () {
      // Dawn/V2Board profile：内核 match-rules 解析出的 matchTarget。
      expect(
        resolveDnsDetour(matchTarget: 'gettakeoff', rules: const []),
        'gettakeoff',
      );
    });

    test('falls back to the MATCH target inside custom rules', () {
      expect(
        resolveDnsDetour(
          matchTarget: null,
          rules: const ['GEOIP,CN,DIRECT', 'MATCH,🚀 节点选择'],
        ),
        '🚀 节点选择',
      );
    });

    test('falls back to the first usable proxy group', () {
      expect(
        resolveDnsDetour(
          matchTarget: null,
          rules: const [],
          proxyGroups: [
            {'name': 'info', 'type': 'direct'},
            {'name': '🚀 节点选择', 'type': 'select'},
          ],
        ),
        '🚀 节点选择',
      );
    });

    test('skips builtin outbounds and URL-unsafe names', () {
      // MATCH,DIRECT / GLOBAL 没有隧道语义，不能做 DNS 出站。
      expect(resolveDnsDetour(matchTarget: 'DIRECT', rules: const []), isNull);
      expect(resolveDnsDetour(matchTarget: 'GLOBAL', rules: const []), isNull);
      expect(resolveDnsDetour(matchTarget: 'a&b', rules: const []), isNull);
      // 兜底规则也只剩内置出站时，组扫描同样拒绝非策略组。
      expect(
        resolveDnsDetour(
          matchTarget: null,
          rules: const ['MATCH,DIRECT'],
          proxyGroups: [
            {'name': 'GLOBAL', 'type': 'selector'},
          ],
        ),
        isNull,
      );
    });
  });
}
