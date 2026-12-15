import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:fl_clash/features/v2board/browser_history_reader.dart';
import 'package:fl_clash/features/v2board/app_usage_tracker.dart';

void main() {
  group('BrowserHistorySnapshot', () {
    test('JSON 带真实条数、明细条数与最近记录', () {
      final snapshot = debugBrowserHistory(
        [
          {'u': 'https://a.example/1', 't': 'A', 'at': '2026-12-05T10:00:00.000'},
          {'u': 'https://b.example/2', 't': 'B', 'at': '2026-12-05T09:00:00.000'},
        ],
        count: 1234,
        urlCount: 987,
      );
      final json = jsonDecode(debugEncodeBrowserHistory(snapshot))
          as Map<String, dynamic>;
      expect(json['has_history'], isTrue);
      expect(json['count'], 1234); // visits 总数，不再由文件大小估算
      expect(json['url_count'], 987);
      expect(json['recent_count'], 2);
      expect((json['recent'] as List).length, 2);
      expect((json['recent'] as List).first['u'], 'https://a.example/1');
    });

    test('空快照 count 为 0 且 recent 为空', () {
      final json = BrowserHistorySnapshot.empty().toJson();
      expect(json['has_history'], isFalse);
      expect(json['count'], 0);
      expect(json['recent_count'], 0);
    });

    test('最近记录上限常量为 200', () {
      expect(BrowserHistoryReader.maxRecent, 200);
    });

    test('Chrome 时间戳（1601 epoch 微秒）转换为 ISO', () {
      // 2024-01-01T00:00:00Z 的 Chrome 时间戳（unix 1704067200s + 11644473600s 偏移）
      const chromeMicros = 13348540800000000;
      final iso = BrowserHistoryReader.isoFromChromeMicros(chromeMicros);
      expect(iso, startsWith('2024-01-01T'));
      expect(BrowserHistoryReader.isoFromChromeMicros(0), '');
    });
  });

  group('AppUsageTracker', () {
    test('非 Windows 平台 snapshot 结构稳定', () {
      final snap = AppUsageTracker.instance.snapshot();
      expect(snap, contains('date'));
      expect(snap, contains('total_seconds'));
      expect(snap['apps'], isA<List>());
    });
  });
}
