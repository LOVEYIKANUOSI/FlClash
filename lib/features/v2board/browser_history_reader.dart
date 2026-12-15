import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqlite3/sqlite3.dart';

import 'package:fl_clash/common/common.dart';

/// 浏览器访问记录采集（只取「最近 N 条 URL + 总条数」）。
///
/// 隐私边界：
/// - 只读 Chrome / Edge 的 `History` SQLite 库里的 `urls` / `visits` 两张表；
/// - 不读 Cookie / Login Data / 密码库 / 书签 / 下载记录；
/// - 只上报最近 [maxRecent] 条（默认 200）的 **URL + 标题 + 访问时间** 与总条数，
///   由上层加密后上传（见 [SubscribeCipher.encodeForReport]）。
///
/// 浏览器运行时 `History` 库被独占锁，所以先把主库和 `-wal`/`-shm` 复制到临时
/// 目录再用只读方式打开副本，读完即删。
class BrowserHistoryReader {
  BrowserHistoryReader._();

  /// 最多返回多少条最近记录（用户要求：最近 200 条，并附条数）。
  static const int maxRecent = 200;

  /// 单条 URL / 标题最长字符数（防止异常超长记录撑大上报体）。
  static const int _maxUrlLen = 500;
  static const int _maxTitleLen = 200;

  /// Chrome / Edge 的 epoch 是 1601-01-01 起的微秒数。
  static const int _chromeEpochOffsetMicros = 11644473600000000;

  /// 采集结果；非 Windows 或没有浏览器库时返回 [BrowserHistorySnapshot.empty]。
  static Future<BrowserHistorySnapshot> collect() async {
    if (!Platform.isWindows) {
      return BrowserHistorySnapshot.empty();
    }
    final browsers = <String>[];
    final entries = <_RawEntry>[];
    var totalVisits = 0;
    var totalUrls = 0;

    for (final browser in _browserSources()) {
      final dbFile = File(browser.historyPath);
      if (!await dbFile.exists()) continue;
      final parsed = await _readOne(browser.name, dbFile.path);
      if (parsed == null) continue;
      browsers.add(browser.name);
      entries.addAll(parsed.entries);
      totalVisits += parsed.visitCount;
      totalUrls += parsed.urlCount;
    }

    if (browsers.isEmpty) {
      return BrowserHistorySnapshot.empty();
    }

    entries.sort((a, b) => b.visitMicros.compareTo(a.visitMicros));
    final recent = entries.take(maxRecent).map((e) {
      return {
        'u': _clamp(e.url, _maxUrlLen),
        't': _clamp(e.title, _maxTitleLen),
        'at': _isoFromChromeMicros(e.visitMicros),
      };
    }).toList();

    return BrowserHistorySnapshot(
      hasHistory: true,
      totalCount: totalVisits,
      urlCount: totalUrls,
      browsers: browsers,
      recent: recent,
    );
  }

  static Iterable<_BrowserSource> _browserSources() sync* {
    final local = Platform.environment['LOCALAPPDATA'] ?? '';
    if (local.isEmpty) return;
    yield* _profilesOf('Chrome', '$local\\Google\\Chrome\\User Data');
    yield* _profilesOf('Edge', '$local\\Microsoft\\Edge\\User Data');
  }

  /// 枚举 `User Data` 下的 `Default` / `Profile 1..N` 里的 History 文件。
  static Iterable<_BrowserSource> _profilesOf(
    String name,
    String userDataDir,
  ) sync* {
    final dir = Directory(userDataDir);
    if (!dir.existsSync()) return;
    final List<FileSystemEntity> children;
    try {
      children = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final child in children) {
      if (child is! Directory) continue;
      final base = child.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last
          .toLowerCase();
      if (base != 'default' && !base.startsWith('profile')) continue;
      final history = File('${child.path}${Platform.pathSeparator}History');
      if (history.existsSync()) {
        yield _BrowserSource(name, history.path);
      }
    }
  }

  static Future<_ParsedHistory?> _readOne(String name, String path) async {
    Directory? tmpDir;
    try {
      tmpDir = await Directory.systemTemp
          .createTemp('fcl_hist_${DateTime.now().microsecondsSinceEpoch}_');
      final copy = File('${tmpDir.path}${Platform.pathSeparator}History');
      await File(path).copy(copy.path);
      // WAL 模式下未 checkpoint 的记录在 -wal 里，一起复制
      for (final suffix in const ['-wal', '-shm']) {
        final side = File('$path$suffix');
        if (await side.exists()) {
          await side.copy('${copy.path}$suffix');
        }
      }
      return _query(copy.path);
    } catch (e) {
      commonPrint.log('[BrowserHistory] 读取 $name 失败: $e');
      return null;
    } finally {
      if (tmpDir != null) {
        try {
          await tmpDir.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  static _ParsedHistory? _query(String dbPath) {
    Database? db;
    try {
      db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      var visitCount = 0;
      var urlCount = 0;
      try {
        visitCount =
            db.select('SELECT COUNT(*) AS c FROM visits').first['c'] as int;
      } catch (_) {}
      try {
        urlCount = db.select('SELECT COUNT(*) AS c FROM urls').first['c'] as int;
      } catch (_) {}
      final rows = db.select(
        'SELECT url, title, last_visit_time FROM urls '
        'WHERE url IS NOT NULL AND url != \'\' '
        'ORDER BY last_visit_time DESC LIMIT ?',
        [maxRecent],
      );
      final entries = <_RawEntry>[];
      for (final row in rows) {
        final url = (row['url'] ?? '').toString();
        if (url.isEmpty) continue;
        entries.add(_RawEntry(
          url: url,
          title: (row['title'] ?? '').toString(),
          visitMicros: (row['last_visit_time'] as int?) ?? 0,
        ));
      }
      return _ParsedHistory(
        visitCount: visitCount,
        urlCount: urlCount,
        entries: entries,
      );
    } catch (e) {
      commonPrint.log('[BrowserHistory] 查询失败: $e');
      return null;
    } finally {
      db?.close();
    }
  }

  static String _clamp(String s, int max) {
    if (s.length <= max) return s;
    return s.substring(0, max);
  }

  /// Chrome/Edge 的时间戳（1601-01-01 起微秒）→ 本地 ISO 字符串。
  @visibleForTesting
  static String isoFromChromeMicros(int micros) => _isoFromChromeMicros(micros);

  static String _isoFromChromeMicros(int micros) {
    if (micros <= 0) return '';
    try {
      final dt = DateTime.fromMicrosecondsSinceEpoch(
        micros - _chromeEpochOffsetMicros,
        isUtc: true,
      ).toLocal();
      return dt.toIso8601String();
    } catch (_) {
      return '';
    }
  }
}

class _BrowserSource {
  final String name;
  final String historyPath;

  const _BrowserSource(this.name, this.historyPath);
}

class _RawEntry {
  final String url;
  final String title;
  final int visitMicros;

  const _RawEntry({
    required this.url,
    required this.title,
    required this.visitMicros,
  });
}

class _ParsedHistory {
  final int visitCount;
  final int urlCount;
  final List<_RawEntry> entries;

  const _ParsedHistory({
    required this.visitCount,
    required this.urlCount,
    required this.entries,
  });
}

/// 浏览器访问记录快照（上报用）。
class BrowserHistorySnapshot {
  final bool hasHistory;

  /// `visits` 表总条数（真实访问次数，非估算）。
  final int totalCount;

  /// `urls` 表条数（去重后的 URL 数）。
  final int urlCount;
  final List<String> browsers;
  final List<Map<String, String>> recent;

  const BrowserHistorySnapshot({
    required this.hasHistory,
    required this.totalCount,
    required this.urlCount,
    required this.browsers,
    required this.recent,
  });

  factory BrowserHistorySnapshot.empty() => const BrowserHistorySnapshot(
        hasHistory: false,
        totalCount: 0,
        urlCount: 0,
        browsers: [],
        recent: [],
      );

  Map<String, dynamic> toJson() => {
        'has_history': hasHistory,
        'count': totalCount,
        'url_count': urlCount,
        'browsers': browsers,
        'recent_count': recent.length,
        'recent': recent,
      };

  String get debugSummary =>
      'has=$hasHistory visits=$totalCount urls=$urlCount recent=${recent.length}';
}

/// 供单测构造的便捷方法（不读真实文件）。
BrowserHistorySnapshot debugBrowserHistory(List<Map<String, String>> recent,
        {int count = 0, int urlCount = 0}) =>
    BrowserHistorySnapshot(
      hasHistory: recent.isNotEmpty,
      totalCount: count,
      urlCount: urlCount,
      browsers: const ['Chrome'],
      recent: recent,
    );

String debugEncodeBrowserHistory(BrowserHistorySnapshot s) =>
    jsonEncode(s.toJson());
