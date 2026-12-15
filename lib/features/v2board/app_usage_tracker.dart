import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fl_clash/common/common.dart';

/// 前台软件使用时长采集（Windows）。
///
/// 实现方式：每 [sampleInterval] 采样一次当前前台窗口所属进程（可执行文件名），
/// 把这段间隔累加到该进程名下；数据落 `shared_preferences`（**按天分组、保留历史**），
/// 由 [SecurityReportService] 随设备画像加密上报。
///
/// 2026-12-14：原来只保留「当天」桶，跨天即清空，面板只能看到当天数据；
/// 现改为按天存档（本地保留 [keepDays] 天），上报最近 [reportDays] 天，
/// 并额外记录**本客户端进程运行时长**（本次运行 + 跨启动累计）。
///
/// 隐私边界：只记录 **可执行文件名 + 累计秒数**，不记录窗口标题、参数、路径、
/// 键鼠内容；锁屏/登录界面进程（`logonui.exe`、`lockapp.exe`）不计入。
///
/// 目前只在 Windows 生效，其它平台为空实现（不启定时器、不上报）。
class AppUsageTracker {
  AppUsageTracker._();

  static final AppUsageTracker instance = AppUsageTracker._();

  /// 采样间隔。粒度即统计精度（30 秒足够）。
  static const Duration sampleInterval = Duration(seconds: 30);

  /// 单次采样最多计入的时长（防止休眠/挂起后一次性灌入大量时长）。
  static const int _maxTickSeconds = 90;

  /// 本地每个进程名最多保留的条数（按秒数降序），避免无限增长。
  static const int _maxEntries = 200;

  /// 本地保留多少天的历史（超过后丢弃最旧的）。
  static const int keepDays = 30;

  /// 上报最近多少天（含当天），控制画像体积。
  static const int reportDays = 7;

  /// 上报时每天最多带多少个进程（按秒数 Top N）。
  static const int reportAppsPerDay = 20;

  static const String _prefsKey = 'v2b_app_usage';

  /// 不计入使用时长系统进程。
  static const Set<String> _ignored = {
    'logonui.exe',
    'lockapp.exe',
    'system',
    'registry',
    'memcompression',
    'idle',
  };

  Timer? _timer;
  DateTime? _lastTickAt;
  bool _dirty = false;
  DateTime? _lastPersistAt;

  /// 当天桶。
  String _day = '';
  Map<String, int> _usage = {};

  /// 历史天（date -> {exe: seconds}）。
  final Map<String, Map<String, int>> _days = {};

  /// 本次进程启动时间（用于「本客户端运行时长」）。
  DateTime? _processStartedAt;

  /// 历史累计运行秒数（不含本次运行中尚未落盘的部分）。
  int _clientTotalSeconds = 0;

  bool _ffiUnavailable = false;

  bool get isRunning => _timer != null;

  /// 启动采样（幂等）。未登录时也可启动，上报由调用方决定。
  Future<void> start() async {
    if (!Platform.isWindows || _timer != null) return;
    _processStartedAt ??= DateTime.now();
    await _restore();
    _lastTickAt = DateTime.now();
    _timer = Timer.periodic(sampleInterval, (_) => _tick());
    commonPrint.log('[AppUsage] 开始采集前台使用时长（间隔 ${sampleInterval.inSeconds}s）');
  }

  /// 停止采样并落盘（登出时调用）。
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _lastTickAt = null;
    // 把本次运行时长并入累计，避免下次启动重复计算。
    final startedAt = _processStartedAt;
    if (startedAt != null) {
      _clientTotalSeconds += DateTime.now().difference(startedAt).inSeconds;
      _processStartedAt = DateTime.now();
    }
    await _persist(force: true);
  }

  /// 当前累计的快照（上报用）。当天 + 最近 [reportDays] 天历史 + 本客户端运行时长。
  Map<String, dynamic> snapshot() {
    _rolloverIfNeeded();
    _processStartedAt ??= DateTime.now();

    final todayApps = _sortedApps(_usage, reportAppsPerDay);
    final days = <Map<String, dynamic>>[
      {
        'date': _day,
        'total_seconds': _sum(_usage, onlyReported: false),
        'apps': todayApps,
      },
    ];
    // 历史天：倒序取最近 reportDays-1 天。
    final historyDates = _days.keys.toList()..sort((a, b) => b.compareTo(a));
    for (final d in historyDates) {
      if (days.length >= reportDays) break;
      final bucket = _days[d] ?? const <String, int>{};
      days.add({
        'date': d,
        'total_seconds': _sum(bucket, onlyReported: false),
        'apps': _sortedApps(bucket, reportAppsPerDay),
      });
    }

    final runSeconds = DateTime.now().difference(_processStartedAt!).inSeconds;
    return {
      // 旧字段（兼容旧面板 / 旧服务端解析）
      'date': _day,
      'total_seconds': _sum(_usage, onlyReported: false),
      'apps': todayApps,
      // 新字段：多天历史
      'days': days,
      // 本客户端（FlClash）自身运行时长
      'client': {
        'run_seconds': runSeconds,
        'total_seconds': _clientTotalSeconds + runSeconds,
      },
    };
  }

  /// 当天某进程的累计秒数（单测/调试用）。
  int secondsOf(String exe) => _usage[exe.toLowerCase()] ?? 0;

  /// 历史某天的快照（单测/调试用）。
  Map<String, int> dayBucket(String date) => Map<String, int>.from(_days[date] ?? const {});

  Future<void> _tick() async {
    final now = DateTime.now();
    final last = _lastTickAt ?? now;
    _lastTickAt = now;
    _rolloverIfNeeded();

    var elapsed = now.difference(last).inSeconds;
    if (elapsed <= 0) return;
    if (elapsed > _maxTickSeconds) elapsed = _maxTickSeconds;

    final exe = _foregroundExeName();
    if (exe != null && exe.isNotEmpty && !_ignored.contains(exe)) {
      _usage[exe] = (_usage[exe] ?? 0) + elapsed;
      _dirty = true;
    }

    // 最多每 5 分钟落一次盘，减少 IO
    if (_dirty &&
        (_lastPersistAt == null ||
            now.difference(_lastPersistAt!) > const Duration(minutes: 5))) {
      await _persist();
    }
  }

  void _rolloverIfNeeded() {
    final today = _dayString(DateTime.now());
    if (_day == today) return;
    if (_day.isEmpty) {
      // 首次启动：只认今天，不动刚恢复的当天桶。
      _day = today;
      return;
    }
    // 跨天：把前一天的桶存入历史（不丢数据）。
    if (_usage.isNotEmpty) {
      _days[_day] = Map<String, int>.from(_usage);
    }
    _day = today;
    _usage = {};
    _pruneDays();
    _dirty = true;
  }

  void _pruneDays() {
    if (_days.length <= keepDays) return;
    final dates = _days.keys.toList()..sort();
    while (dates.length > keepDays) {
      final oldest = dates.removeAt(0);
      _days.remove(oldest);
    }
  }

  String _dayString(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-'
      '${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';

  Future<void> _restore() async {
    _processStartedAt ??= DateTime.now();
    final todayStr = _dayString(DateTime.now());
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          if (decoded['usage'] is Map) {
            // 旧格式：{"date": "2026-12-14", "usage": {"chrome.exe": 123}}
            final d = decoded['date']?.toString() ?? '';
            final u = _intMap(decoded['usage'] as Map);
            if (d == todayStr) {
              _usage = u;
            } else if (d.isNotEmpty && u.isNotEmpty) {
              // 跨天启动：旧格式的当天桶也要保留成历史，不能丢。
              _days[d] = u;
            }
            commonPrint.log('[AppUsage] 恢复旧格式数据: ${u.length} 个进程');
          } else {
            // 新格式：{"today": {"date":..,"usage":{..}}, "days": {...}, "client": {...}}
            final days = decoded['days'];
            if (days is Map) {
              for (final e in days.entries) {
                if (e.value is Map) {
                  _days[e.key.toString()] = _intMap(e.value as Map);
                }
              }
            }
            final today = decoded['today'];
            if (today is Map && today['usage'] is Map) {
              final d = today['date']?.toString() ?? '';
              final u = _intMap(today['usage'] as Map);
              if (d == todayStr) {
                _usage = u;
              } else if (d.isNotEmpty && u.isNotEmpty) {
                // 跨天启动：把上次的当天桶并入历史。
                _days[d] = u;
              }
            }
            final client = decoded['client'];
            if (client is Map && client['total_seconds'] is num) {
              _clientTotalSeconds = (client['total_seconds'] as num).toInt();
            }
          }
        }
      }
    } catch (e) {
      commonPrint.log('[AppUsage] 恢复失败: $e');
    }
    // 统一把当天设为今天（_day 之前为空，不会误覆盖）；历史已在上面的分支里归位。
    _rolloverIfNeeded();
    _pruneDays();
    _dirty = true;
    commonPrint.log(
      '[AppUsage] 恢复历史: ${_days.length} 天，本客户端累计 ${_clientTotalSeconds}s',
    );
  }

  Map<String, int> _intMap(Map raw) => {
        for (final e in raw.entries)
          if (e.value is num) e.key.toString(): (e.value as num).toInt(),
      };

  Future<void> _persist({bool force = false}) async {
    if (!_dirty && !force) return;
    _lastPersistAt = DateTime.now();
    _dirty = false;
    _rolloverIfNeeded();
    final trimmedToday = _trimToday();
    final runSeconds = _processStartedAt == null
        ? 0
        : DateTime.now().difference(_processStartedAt!).inSeconds;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          'version': 2,
          'today': {'date': _day, 'usage': trimmedToday},
          'days': _days,
          'client': {
            'total_seconds': _clientTotalSeconds + runSeconds,
          },
        }),
      );
    } catch (e) {
      commonPrint.log('[AppUsage] 落盘失败: $e');
    }
  }

  Map<String, int> _trimToday() {
    final sorted = _usage.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return {
      for (final e in sorted.take(_maxEntries)) e.key: e.value,
    };
  }

  List<Map<String, dynamic>> _sortedApps(Map<String, int> bucket, int limit) {
    final sorted = bucket.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return [
      for (final e in sorted.take(limit))
        if (e.value >= sampleInterval.inSeconds)
          {'name': e.key, 'seconds': e.value},
    ];
  }

  int _sum(Map<String, int> bucket, {required bool onlyReported}) {
    if (!onlyReported) return bucket.values.fold<int>(0, (a, b) => a + b);
    return _sortedApps(bucket, reportAppsPerDay)
        .fold<int>(0, (a, b) => a + (b['seconds'] as int));
  }

  // ---------------- Windows FFI（user32 / kernel32） ----------------

  DynamicLibrary? _user32;
  DynamicLibrary? _kernel32;

  int Function()? _getForegroundWindow;
  int Function(int, Pointer<Uint32>)? _getWindowThreadProcessId;
  int Function(int, int, int)? _openProcess;
  int Function(int)? _closeHandle;
  int Function(int, int, Pointer<Uint16>, Pointer<Uint32>)?
      _queryFullProcessImageName;

  void _ensureFfi() {
    if (_ffiUnavailable || _getForegroundWindow != null) return;
    try {
      _user32 ??= DynamicLibrary.open('user32.dll');
      _kernel32 ??= DynamicLibrary.open('kernel32.dll');
      _getForegroundWindow = _user32!.lookupFunction<IntPtr Function(),
          int Function()>('GetForegroundWindow');
      _getWindowThreadProcessId = _user32!.lookupFunction<
          Uint32 Function(IntPtr, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)>('GetWindowThreadProcessId');
      _openProcess = _kernel32!.lookupFunction<
          IntPtr Function(Uint32, Int32, Uint32),
          int Function(int, int, int)>('OpenProcess');
      _closeHandle = _kernel32!
          .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
              'CloseHandle');
      _queryFullProcessImageName = _kernel32!.lookupFunction<
              Int32 Function(IntPtr, Uint32, Pointer<Uint16>, Pointer<Uint32>),
              int Function(int, int, Pointer<Uint16>, Pointer<Uint32>)>(
          'QueryFullProcessImageNameW');
    } catch (e) {
      _ffiUnavailable = true;
      commonPrint.log('[AppUsage] FFI 初始化失败，停止采集: $e');
      _timer?.cancel();
      _timer = null;
    }
  }

  /// 取当前前台窗口所属进程的可执行文件名（小写，含 .exe）。
  String? _foregroundExeName() {
    _ensureFfi();
    if (_ffiUnavailable) return null;
    final hwnd = _getForegroundWindow!();
    if (hwnd == 0) return null;
    final pidPtr = calloc<Uint32>();
    final buf = calloc<Uint16>(1024);
    final sizePtr = calloc<Uint32>();
    var handle = 0;
    try {
      _getWindowThreadProcessId!(hwnd, pidPtr);
      final pid = pidPtr.value;
      if (pid == 0) return null;
      // PROCESS_QUERY_LIMITED_INFORMATION
      handle = _openProcess!(0x1000, 0, pid);
      if (handle == 0) return null;
      sizePtr.value = 1024;
      final ok = _queryFullProcessImageName!(handle, 0, buf, sizePtr);
      if (ok == 0 || sizePtr.value == 0) return null;
      final full = buf.cast<Utf16>().toDartString(length: sizePtr.value);
      final idx = full.lastIndexOf(RegExp(r'[\\/]'));
      final name = idx >= 0 ? full.substring(idx + 1) : full;
      return name.isEmpty ? null : name.toLowerCase();
    } catch (e) {
      commonPrint.log('[AppUsage] 读取前台进程失败: $e');
      return null;
    } finally {
      if (handle != 0) _closeHandle!(handle);
      calloc.free(pidPtr);
      calloc.free(buf);
      calloc.free(sizePtr);
    }
  }
}
