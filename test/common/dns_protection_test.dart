import 'package:fl_clash/common/dns_protection.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isEncryptedDnsServer', () {
    test('recognizes DoH/DoT/DoQ and rejects plain servers', () {
      expect(isEncryptedDnsServer('https://doh.pub/dns-query'), isTrue);
      expect(isEncryptedDnsServer('tls://8.8.4.4'), isTrue);
      expect(isEncryptedDnsServer('quic://dns.adguard.com'), isTrue);
      expect(isEncryptedDnsServer('223.5.5.5'), isFalse);
      expect(isEncryptedDnsServer('system://'), isFalse);
      expect(isEncryptedDnsServer(null), isFalse);
    });
  });

  group('sanitizeDnsDetour', () {
    test('accepts regular group names (incl. emoji/Chinese/spaces)', () {
      expect(sanitizeDnsDetour('gettakeoff'), 'gettakeoff');
      expect(sanitizeDnsDetour(' 🚀 节点选择 '), '🚀 节点选择');
      expect(sanitizeDnsDetour('顶级机场'), '顶级机场');
    });

    test('rejects builtins, URL-unsafe names and blanks', () {
      expect(sanitizeDnsDetour('DIRECT'), isNull);
      expect(sanitizeDnsDetour('reject'), isNull);
      expect(sanitizeDnsDetour('GLOBAL'), isNull);
      expect(sanitizeDnsDetour('a#b'), isNull);
      expect(sanitizeDnsDetour('a&b'), isNull);
      expect(sanitizeDnsDetour(''), isNull);
      expect(sanitizeDnsDetour('  '), isNull);
      expect(sanitizeDnsDetour(null), isNull);
    });
  });

  group('applyDnsLeakProtection', () {
    test('routes default resolution through the proxy group', () {
      final dns = applyDnsLeakProtection(
        dns: <String, dynamic>{
          'enable': true,
          'enhanced-mode': 'fake-ip',
          'nameserver': ['223.5.5.5', '119.29.29.29', 'system://'],
          'fallback': ['1.1.1.1'],
        },
        overriddenKeys: const <DnsOverrideKey>{},
        dnsDetour: 'gettakeoff',
      );
      // 兜底 = 远程 DoH 绑代理组：查询从节点侧发出（等价 V2rayN detour=proxy）。
      expect(
        dns['nameserver'],
        contains('https://1.1.1.1/dns-query#gettakeoff'),
      );
      expect(
        dns['nameserver'],
        contains('https://8.8.8.8/dns-query#gettakeoff'),
      );
      // 国内域名例外走国内 DoH 直连。
      expect(
        dns['nameserver-policy']['geosite:cn'],
        contains('https://223.5.5.5/dns-query'),
      );
      // 兜底已显式绑定组，不再依赖 respect-rules。
      expect(dns.containsKey('respect-rules'), isFalse);
      // 旧版兜底里的国内 DoH「陪跑」正是泄露来源，必须整体消失。
      expect((dns['nameserver'] as List).any((e) => e.toString() == 'https://doh.pub/dns-query'), isFalse);
      expect(dns.containsKey('fallback'), isFalse);
      expect(dns['proxy-server-nameserver'], contains('223.5.5.5'));
      expect(dns['default-nameserver'], contains('223.5.5.5'));
      // 其它字段保留
      expect(dns['enhanced-mode'], 'fake-ip');
    });

    test('falls back to respect-rules without a usable group', () {
      final dns = applyDnsLeakProtection(
        dns: <String, dynamic>{'nameserver': ['223.5.5.5']},
        overriddenKeys: const <DnsOverrideKey>{},
        // 内置出站不可用 → detour 为 null → 退回 respect-rules，
        // 远程 DoH 的 IP 命中兜底 MATCH 后同样经代理发出。
        dnsDetour: 'DIRECT',
      );
      expect(
        (dns['nameserver'] as List).any((item) => item.toString().contains('#')),
        isFalse,
      );
      expect(dns['respect-rules'], isTrue);
      expect(dns['nameserver-policy']['geosite:cn'], isNotNull);
    });

    test('keeps an encrypted nameserver untouched', () {
      final original = <String, dynamic>{
        'nameserver': ['https://dns.example/dns-query'],
      };
      final dns = applyDnsLeakProtection(
        dns: original,
        overriddenKeys: const <DnsOverrideKey>{},
        dnsDetour: 'gettakeoff',
      );
      expect(dns, same(original));
    });

    test('does not override an explicit user selection', () {
      final original = <String, dynamic>{'nameserver': ['223.5.5.5']};
      final dns = applyDnsLeakProtection(
        dns: original,
        overriddenKeys: const <DnsOverrideKey>{DnsOverrideKey.nameserver},
      );
      expect(dns, same(original));
    });

    test('can be disabled globally', () {
      final original = <String, dynamic>{'nameserver': ['223.5.5.5']};
      final dns = applyDnsLeakProtection(
        dns: original,
        overriddenKeys: const <DnsOverrideKey>{},
        enabled: false,
      );
      expect(dns, same(original));
    });
  });
}
