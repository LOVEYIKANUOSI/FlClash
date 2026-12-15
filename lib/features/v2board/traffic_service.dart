import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/v2board/auth_store.dart';
import 'package:fl_clash/features/v2board/client.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// 本机「流量检查」聚合：系统级元数据由随 Dawn 安装的 Helper 服务采集，
/// 这里按天保存每软件上传/下载/会话数（默认保留 7 天，整文件用
/// [CredentialCipher] 做本机加密），不保存任何载荷内容。
class TrafficProcessStat {
  String name;
  String path;
  int upload;
  int download;
  int tcpSessions;
  int udpSessions;
  int firstSeen;
  int lastSeen;
  int proxyUpload;
  int proxyDownload;

  TrafficProcessStat({
    required this.name,
    required this.path,
    this.upload = 0,
    this.download = 0,
    this.tcpSessions = 0,
    this.udpSessions = 0,
    this.firstSeen = 0,
    this.lastSeen = 0,
    this.proxyUpload = 0,
    this.proxyDownload = 0,
  });

  int get sessions => tcpSessions + udpSessions;
  int get directUpload => upload > proxyUpload ? upload - proxyUpload : 0;
  int get directDownload => download > proxyDownload ? download - proxyDownload : 0;

  factory TrafficProcessStat.fromJson(Map<String, dynamic> json) {
    return TrafficProcessStat(
      name: '${json['name'] ?? ''}',
      path: '${json['path'] ?? ''}',
      upload: (json['upload'] as num?)?.toInt() ?? 0,
      download: (json['download'] as num?)?.toInt() ?? 0,
      tcpSessions: (json['tcp_sessions'] as num?)?.toInt() ?? 0,
      udpSessions: (json['udp_sessions'] as num?)?.toInt() ?? 0,
      firstSeen: (json['first_seen'] as num?)?.toInt() ?? 0,
      lastSeen: (json['last_seen'] as num?)?.toInt() ?? 0,
      proxyUpload: (json['proxy_upload'] as num?)?.toInt() ?? 0,
      proxyDownload: (json['proxy_download'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'path': path,
        'upload': upload,
        'download': download,
        'tcp_sessions': tcpSessions,
        'udp_sessions': udpSessions,
        'first_seen': firstSeen,
        'last_seen': lastSeen,
        'proxy_upload': proxyUpload,
        'proxy_download': proxyDownload,
      };

  void add(TrafficDelta delta, int now) {
    upload += delta.upload;
    download += delta.download;
    tcpSessions += delta.tcpSessions;
    udpSessions += delta.udpSessions;
    proxyUpload += delta.proxyUpload;
    proxyDownload += delta.proxyDownload;
    if (firstSeen == 0) {
      firstSeen = now;
    }
    lastSeen = now;
  }
}

class TrafficDelta {
  final int upload;
  final int download;
  final int tcpSessions;
  final int udpSessions;
  final int proxyUpload;
  final int proxyDownload;

  const TrafficDelta({
    required this.upload,
    required this.download,
    required this.tcpSessions,
    required this.udpSessions,
    this.proxyUpload = 0,
    this.proxyDownload = 0,
  });
}

class _PollEtwDelta {
  final String key;
  final String name;
  final String path;
  int upload = 0;
  int download = 0;
  int tcpSessions = 0;
  int udpSessions = 0;

  _PollEtwDelta({
    required this.key,
    required this.name,
    required this.path,
  });
}

class _PollProxyDelta {
  final String key;
  final String name;
  final String path;
  int proxyUpload = 0;
  int proxyDownload = 0;
  int mihomoDirectUpload = 0;
  int mihomoDirectDownload = 0;

  _PollProxyDelta({
    required this.key,
    required this.name,
    required this.path,
  });
}

class _TrackerSeen {
  final int upload;
  final int download;

  const _TrackerSeen({required this.upload, required this.download});
}

class _ProcessBase {
  int upload;
  int download;
  int tcpSessions;
  int udpSessions;

  _ProcessBase({
    required this.upload,
    required this.download,
    required this.tcpSessions,
    required this.udpSessions,
  });
}

class TrafficService extends ChangeNotifier {
  TrafficService._();

  static final TrafficService instance = TrafficService._();

  static const retentionDays = 7;
  static const pollInterval = Duration(seconds: 2);
  static const _ownProcessNames = {
    'flclash.exe',
    'flclashcore.exe',
    'flclashhelperservice.exe',
    'mihomo',
    'mihomo.exe',
    'rustdesk.exe',
  };

  bool _loaded = false;
  bool _pollTimerStarted = false;
  bool _pollInFlight = false;
  bool _persisting = false;
  bool _uploading = false;
  bool _resetting = false;
  bool _activating = false;
  bool _autoAuthorizeAttempted = false;
  bool _skipTrackerDeltasOnce = false;
  DateTime? _lastUploadAttempt;
  DateTime? _lastStartAttempt;
  final Map<String, _TrackerSeen> _trackerSeen = {};

  /// Helper 服务是否已安装且协议匹配。
  bool helperReady = false;

  /// 最近一次从 Helper 取到的快照。
  Map<String, dynamic>? snapshot;

  /// 是否正在采集。
  bool running = false;

  /// 是否正在安装/授权 Helper。
  bool authorizing = false;

  /// 最近一次错误，仅在未就绪或轮询失败时展示。
  String? error;

  /// 汇总上报面板的状态。
  DateTime? lastUploadAt;
  String? uploadError;

  /// day(yyyy-MM-dd) -> processKey -> 聚合
  final Map<String, Map<String, TrafficProcessStat>> days = {};

  final Map<String, _ProcessBase> _base = {};
  int _baseStartedAt = 0;
  DateTime? _lastPersist;
  bool _dirty = false;

  String _currentDateKey() {
    final now = DateTime.now();
    return _dateKey(now);
  }

  String _dateKey(DateTime date) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)}';
  }

  int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Future<String> _historyFilePath() async {
    return p.join(await appPath.homeDirPath, 'traffic_history.dat');
  }

  /// 至少调用一次以读取本地历史；可重复调用。
  Future<void> ensureLoaded() async {
    if (_loaded) {
      return;
    }
    await _loadHistory();
    _loaded = true;
    _pruneHistory();
  }

  Future<void> _loadHistory() async {
    try {
      final file = File(await _historyFilePath());
      if (!await file.exists()) {
        return;
      }
      final raw = await file.readAsString();
      final payload = CredentialCipher.isEncryptedField(raw)
          ? CredentialCipher.decryptField(raw)
          : raw;
      if (payload == null || payload.isEmpty) {
        return;
      }
      final root = jsonDecode(payload);
      if (root is! Map) {
        return;
      }
      _baseStartedAt = (root['base_started_at'] as num?)?.toInt() ?? 0;
      _base.clear();
      final rawBase = root['base'];
      if (rawBase is Map) {
        rawBase.forEach((key, value) {
          if (key is! String || value is! Map) {
            return;
          }
          _base[key] = _ProcessBase(
            upload: (value['upload'] as num?)?.toInt() ?? 0,
            download: (value['download'] as num?)?.toInt() ?? 0,
            tcpSessions: (value['tcp_sessions'] as num?)?.toInt() ?? 0,
            udpSessions: (value['udp_sessions'] as num?)?.toInt() ?? 0,
          );
        });
      }
      final rawDays = root['days'];
      if (rawDays is! Map) {
        return;
      }
      days.clear();
      rawDays.forEach((dayKey, value) {
        if (dayKey is! String || value is! Map) {
          return;
        }
        final processes = <String, TrafficProcessStat>{};
        value.forEach((processKey, processValue) {
          if (processKey is! String || processValue is! Map) {
            return;
          }
          processes[processKey] = TrafficProcessStat.fromJson(
            Map<String, dynamic>.from(processValue),
          );
        });
        days[dayKey] = processes;
      });
    } catch (e) {
      commonPrint.log('load traffic history failed: $e', logLevel: LogLevel.warning);
    }
  }

  void _pruneHistory() {
    final now = DateTime.now();
    final cutoff = DateTime(now.year, now.month, now.day)
        .subtract(const Duration(days: retentionDays - 1));
    final keys = days.keys.toList();
    for (final key in keys) {
      final parts = key.split('-');
      if (parts.length != 3) {
        days.remove(key);
        continue;
      }
      final parsed = DateTime.tryParse(key);
      if (parsed == null || parsed.isBefore(cutoff)) {
        days.remove(key);
      }
    }
    for (final processes in days.values) {
      processes.removeWhere(
        (_, stat) => _isOwnProcess(stat.name, stat.path),
      );
    }
  }

  Future<void> _persist() async {
    if (_persisting || !_dirty) {
      return;
    }
    _persisting = true;
    try {
      final payload = jsonEncode({
        'version': 1,
        'base_started_at': _baseStartedAt,
        'base': _base.map(
          (key, base) => MapEntry(key, {
            'upload': base.upload,
            'download': base.download,
            'tcp_sessions': base.tcpSessions,
            'udp_sessions': base.udpSessions,
          }),
        ),
        'days': days.map(
          (day, processes) => MapEntry(
            day,
            processes.map((key, stat) => MapEntry(key, stat.toJson())),
          ),
        ),
      });
      final encrypted = CredentialCipher.encryptField(payload);
      if (encrypted == payload) {
        // 加密失败时也不写明文到磁盘，交由下次重试。
        return;
      }
      final file = File(await _historyFilePath());
      await file.writeAsString(encrypted, flush: true);
      _dirty = false;
      _lastPersist = DateTime.now();
    } catch (e) {
      commonPrint.log('persist traffic history failed: $e', logLevel: LogLevel.warning);
    } finally {
      _persisting = false;
    }
  }

  void _maybePersist() {
    final now = DateTime.now();
    final last = _lastPersist;
    if (last == null || now.difference(last).inSeconds >= 5) {
      unawaited(_persist());
    }
  }

  /// 检查 Helper 并开始采集；未安装时自动触发一次授权/安装。
  Future<void> activate() async {
    if (Platform.isWindows == false) {
      error = '流量统计仅支持 Windows 系统';
      notifyListeners();
      return;
    }
    if (_activating) {
      return;
    }
    _activating = true;
    try {
      await ensureLoaded();
      final readiness = await helperClient.readiness(logFailure: false);
      helperReady = readiness == HelperReadiness.ready;
      if (!helperReady) {
        if (_autoAuthorizeAttempted) {
          error = '流量统计暂时不可用，请稍后重试';
          notifyListeners();
          return;
        }
        _autoAuthorizeAttempted = true;
        await authorizeAndStart();
        return;
      }
      await _startCollector();
      _ensurePollTimer();
    } finally {
      _activating = false;
    }
  }

  /// 必要时触发 UAC 安装 Helper 服务并开始采集。
  Future<bool> authorizeAndStart() async {
    if (Platform.isWindows == false) {
      error = '流量统计仅支持 Windows 系统';
      notifyListeners();
      return false;
    }
    if (authorizing) {
      return false;
    }
    authorizing = true;
    error = null;
    notifyListeners();
    try {
      await ensureLoaded();
      final readiness = await helperClient.readiness(logFailure: false);
      if (readiness != HelperReadiness.ready) {
        final code = await system.authorizeCore();
        if (code != AuthorizeCode.success && code != AuthorizeCode.none) {
          error = '开启流量统计失败，请重试并允许管理员授权';
          return false;
        }
      }
      helperReady =
          await helperClient.readiness(logFailure: false) ==
          HelperReadiness.ready;
      if (!helperReady) {
        error = '流量统计暂时不可用，请稍后重试';
        return false;
      }
      await _startCollector();
      _ensurePollTimer();
      return true;
    } finally {
      authorizing = false;
      notifyListeners();
    }
  }

  Future<void> _startCollector() async {
    _lastStartAttempt = DateTime.now();
    try {
      await helperClient.startTraffic();
      running = true;
      error = null;
      _ensurePollTimer();
    } catch (e) {
      running = false;
      error = '开启流量统计失败：$e';
    }
    notifyListeners();
  }

  Future<void> pause() async {
    try {
      await helperClient.stopTraffic();
      running = false;
      error = null;
    } catch (e) {
      error = '暂停流量统计失败：$e';
    }
    notifyListeners();
  }

  Future<void> resume() async {
    await _startCollector();
  }

  void _ensurePollTimer() {
    if (_pollTimerStarted) {
      return;
    }
    _pollTimerStarted = true;
    Timer.periodic(pollInterval, (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  Future<void> _poll() async {
    if (_pollInFlight || _resetting || Platform.isWindows == false) {
      return;
    }
    _pollInFlight = true;
    try {
      final data = await helperClient.trafficSnapshot();
      snapshot = data;
      running = data['running'] == true;
      helperReady = true;
      error = null;
      _applySnapshot(data);
      if (!running) {
        final now = DateTime.now();
        final last = _lastStartAttempt;
        if (last == null || now.difference(last).inSeconds >= 5) {
          await _startCollector();
          return;
        }
      }
      notifyListeners();
    } catch (e) {
      if (e is HelperException && e.code == 'transportError') {
        helperReady = false;
      }
      error = '读取流量数据失败：$e';
      notifyListeners();
    } finally {
      _pollInFlight = false;
    }
  }

  void _applySnapshot(Map<String, dynamic> data) {
    final startedAt = (data['started_at'] as num?)?.toInt() ?? 0;
    if (startedAt != _baseStartedAt) {
      _base.clear();
      _baseStartedAt = startedAt;
    }
    final rawProcesses = data['processes'];
    final etwAgg = <String, _PollEtwDelta>{};
    if (rawProcesses is List) {
      for (final raw in rawProcesses) {
        if (raw is! Map) {
          continue;
        }
        final process = Map<String, dynamic>.from(raw);
        final pid = (process['pid'] as num?)?.toInt() ?? 0;
        final path = '${process['path'] ?? ''}'.trim();
        final name = '${process['name'] ?? ''}'.trim();
        if (pid == 0 && name.isEmpty) {
          continue;
        }
        if (_isOwnProcess(name, path)) {
          continue;
        }
        final baseKey = '$pid|$path';
        final upload = (process['upload'] as num?)?.toInt() ?? 0;
        final download = (process['download'] as num?)?.toInt() ?? 0;
        final tcpSessions = (process['tcp_sessions'] as num?)?.toInt() ?? 0;
        final udpSessions = (process['udp_sessions'] as num?)?.toInt() ?? 0;
        final previous = _base[baseKey];
        final deltaUpload = previous == null
            ? upload
            : (upload >= previous.upload ? upload - previous.upload : upload);
        final deltaDownload = previous == null
            ? download
            : (download >= previous.download
                  ? download - previous.download
                  : download);
        final deltaTcp = previous == null
            ? tcpSessions
            : (tcpSessions >= previous.tcpSessions
                  ? tcpSessions - previous.tcpSessions
                  : tcpSessions);
        final deltaUdp = previous == null
            ? udpSessions
            : (udpSessions >= previous.udpSessions
                  ? udpSessions - previous.udpSessions
                  : udpSessions);
        _base[baseKey] = _ProcessBase(
          upload: upload,
          download: download,
          tcpSessions: tcpSessions,
          udpSessions: udpSessions,
        );
        if (deltaUpload == 0 &&
            deltaDownload == 0 &&
            deltaTcp == 0 &&
            deltaUdp == 0) {
          continue;
        }
        final processKey = path.isNotEmpty ? path : '$name#$pid';
        final agg = etwAgg.putIfAbsent(
          processKey,
          () => _PollEtwDelta(
            key: processKey,
            name: name.isEmpty ? 'pid-$pid' : name,
            path: path,
          ),
        );
        agg.upload += deltaUpload;
        agg.download += deltaDownload;
        agg.tcpSessions += deltaTcp;
        agg.udpSessions += deltaUdp;
      }
    }

    final proxyAgg = _collectProxyDeltas(etwAgg);
    final mergedKeys = <String>{...etwAgg.keys, ...proxyAgg.keys};
    if (mergedKeys.isEmpty) {
      return;
    }
    final tunActive = _isTunActive();
    final now = _nowSeconds();
    final dayKey = _currentDateKey();
    final day = days.putIfAbsent(dayKey, () => <String, TrafficProcessStat>{});
    var changed = false;
    for (final key in mergedKeys) {
      final etw = etwAgg[key];
      final proxy = proxyAgg[key];
      final etwUp = etw?.upload ?? 0;
      final etwDown = etw?.download ?? 0;
      final mihomoProxyUp = proxy?.proxyUpload ?? 0;
      final mihomoProxyDown = proxy?.proxyDownload ?? 0;
      final mihomoDirectUp = proxy?.mihomoDirectUpload ?? 0;
      final mihomoDirectDown = proxy?.mihomoDirectDownload ?? 0;
      final int proxyUp;
      final int proxyDown;
      final int directUp;
      final int directDown;
      if (tunActive) {
        // TUN 模式下应用侧字节已经计入 ETW；用内核连接中代理/直连比例拆分，
        // 避免两路统计时差导致的重复计数。
        final mihomoTotalUp = mihomoProxyUp + mihomoDirectUp;
        final mihomoTotalDown = mihomoProxyDown + mihomoDirectDown;
        proxyUp = mihomoTotalUp > 0
            ? (etwUp * mihomoProxyUp / mihomoTotalUp).round()
            : 0;
        proxyDown = mihomoTotalDown > 0
            ? (etwDown * mihomoProxyDown / mihomoTotalDown).round()
            : 0;
        directUp = etwUp > proxyUp ? etwUp - proxyUp : 0;
        directDown = etwDown > proxyDown ? etwDown - proxyDown : 0;
      } else {
        proxyUp = mihomoProxyUp;
        proxyDown = mihomoProxyDown;
        directUp = etwUp + mihomoDirectUp;
        directDown = etwDown + mihomoDirectDown;
      }
      final totalUp = proxyUp + directUp;
      final totalDown = proxyDown + directDown;
      final tcpSessions = etw?.tcpSessions ?? 0;
      final udpSessions = etw?.udpSessions ?? 0;
      if (totalUp == 0 &&
          totalDown == 0 &&
          tcpSessions == 0 &&
          udpSessions == 0) {
        continue;
      }
      final name = (etw != null && etw.name.isNotEmpty)
          ? etw.name
          : (proxy?.name ?? '');
      final path = (etw != null && etw.path.isNotEmpty)
          ? etw.path
          : (proxy?.path ?? '');
      final stat = day.putIfAbsent(
        key,
        () => TrafficProcessStat(name: name, path: path),
      );
      if (stat.name.isEmpty && name.isNotEmpty) {
        stat.name = name;
      }
      if (stat.path.isEmpty && path.isNotEmpty) {
        stat.path = path;
      }
      stat.add(
        TrafficDelta(
          upload: totalUp,
          download: totalDown,
          tcpSessions: tcpSessions,
          udpSessions: udpSessions,
          proxyUpload: proxyUp,
          proxyDownload: proxyDown,
        ),
        now,
      );
      changed = true;
    }
    if (changed) {
      _pruneHistory();
      _dirty = true;
      _maybePersist();
      unawaited(_maybeUpload());
    }
  }

  String _normPath(String path) {
    return path.trim().replaceAll('\\', '/').toLowerCase();
  }

  List<TrackerInfo>? _readRequests() {
    try {
      return globalState.container.read(requestsProvider).list;
    } catch (_) {
      return null;
    }
  }

  bool _isTunActive() {
    try {
      final container = globalState.container;
      if (!container.read(isStartProvider)) {
        return false;
      }
      return container.read(patchClashConfigProvider).tun.enable;
    } catch (_) {
      return false;
    }
  }

  bool _isCoreConnected() {
    try {
      return globalState.container.read(coreStatusProvider) ==
          CoreStatus.connected;
    } catch (_) {
      return false;
    }
  }

  /// Dawn 自身组件（内核、助手服务、内置远程协助等）不计入流量统计，
  /// 否则代理出口流量会被重复记到 FlClashCore 上。
  bool _isOwnProcess(String name, String path) {
    final lowerName = name.trim().toLowerCase();
    if (_ownProcessNames.contains(lowerName)) {
      return true;
    }
    final normalized = path.trim().replaceAll('\\', '/').toLowerCase();
    final base = p.basename(normalized);
    if (base.isNotEmpty && _ownProcessNames.contains(base)) {
      return true;
    }
    return normalized.contains('/flclash/') ||
        normalized.endsWith('/flclash') ||
        normalized.contains('/rustdesk/') ||
        normalized.contains('/dawn/');
  }

  bool _isProxiedConnection(TrackerInfo info) {
    if (info.chains.isEmpty) {
      return false;
    }
    final last = info.chains.last.trim().toUpperCase();
    if (last.isEmpty) {
      return false;
    }
    return !const {
      'DIRECT',
      'REJECT',
      'REJECT-DROP',
      'PASS',
      'COMPATIBLE',
    }.contains(last);
  }

  /// 将 mihomo 连接事件按进程增量归类为「经代理节点」与「内核 DIRECT 直连」。
  Map<String, _PollProxyDelta> _collectProxyDeltas(
    Map<String, _PollEtwDelta> etwAgg,
  ) {
    final result = <String, _PollProxyDelta>{};
    if (!_isCoreConnected()) {
      return result;
    }
    final requests = _readRequests();
    if (requests == null) {
      return result;
    }
    final byPath = <String, _PollEtwDelta>{};
    final byName = <String, _PollEtwDelta>{};
    for (final entry in etwAgg.values) {
      if (entry.path.isNotEmpty) {
        byPath[_normPath(entry.path)] = entry;
      }
      if (entry.name.isNotEmpty) {
        byName.putIfAbsent(entry.name.toLowerCase(), () => entry);
      }
    }
    final currentIds = <String>{};
    final skip = _skipTrackerDeltasOnce;
    for (final info in requests) {
      currentIds.add(info.id);
      final up = info.upload < 0 ? 0 : info.upload;
      final down = info.download < 0 ? 0 : info.download;
      final previous = _trackerSeen[info.id];
      final deltaUp = previous == null
          ? up
          : (up >= previous.upload ? up - previous.upload : up);
      final deltaDown = previous == null
          ? down
          : (down >= previous.download ? down - previous.download : down);
      _trackerSeen[info.id] = _TrackerSeen(upload: up, download: down);
      if (skip || (deltaUp == 0 && deltaDown == 0)) {
        continue;
      }
      final meta = info.metadata;
      final metaPath = meta.processPath.trim();
      final metaName = meta.process.trim();
      if ((metaPath.isEmpty && metaName.isEmpty) ||
          _isOwnProcess(metaName, metaPath)) {
        continue;
      }
      _PollEtwDelta? matched;
      if (metaPath.isNotEmpty) {
        matched = byPath[_normPath(metaPath)];
      }
      if (matched == null && metaName.isNotEmpty) {
        matched = byName[metaName.toLowerCase()];
      }
      final String key;
      final String name;
      final String path;
      if (matched != null) {
        key = matched.key;
        name = matched.name;
        path = matched.path;
      } else {
        name = metaName.isNotEmpty ? metaName : p.basename(metaPath);
        path = metaPath;
        key = path.isNotEmpty ? path : name;
      }
      final agg = result.putIfAbsent(
        key,
        () => _PollProxyDelta(key: key, name: name, path: path),
      );
      if (_isProxiedConnection(info)) {
        agg.proxyUpload += deltaUp;
        agg.proxyDownload += deltaDown;
      } else {
        agg.mihomoDirectUpload += deltaUp;
        agg.mihomoDirectDownload += deltaDown;
      }
    }
    _trackerSeen.removeWhere((id, _) => !currentIds.contains(id));
    _skipTrackerDeltasOnce = false;
    return result;
  }

  Future<void> _maybeUpload() async {
    if (_uploading) {
      return;
    }
    final now = DateTime.now();
    final last = _lastUploadAttempt;
    if (last != null && now.difference(last).inSeconds < 60) {
      return;
    }
    _uploading = true;
    _lastUploadAttempt = now;
    try {
      final authStore = AuthStore();
      await authStore.init();
      final authData = authStore.authData;
      final deviceId = authStore.deviceId;
      if (authData == null ||
          authData.isEmpty ||
          deviceId == null ||
          deviceId.isEmpty) {
        return;
      }
      final keys = days.keys.toList()..sort();
      final payload = <Map<String, dynamic>>[];
      for (final key in keys) {
        final processes = days[key];
        if (processes == null || processes.isEmpty) {
          continue;
        }
        final sorted = processes.values.toList()
          ..removeWhere((stat) => _isOwnProcess(stat.name, stat.path))
          ..sort(
            (a, b) =>
                (b.upload + b.download).compareTo(a.upload + a.download),
          );
        final list = sorted
            .take(200)
            .map(
              (stat) => {
                'name': stat.name,
                'path': stat.path,
                'upload': stat.upload,
                'download': stat.download,
                'proxy_upload': stat.proxyUpload,
                'proxy_download': stat.proxyDownload,
                'sessions': stat.sessions,
              },
            )
            .toList();
        if (list.isNotEmpty) {
          payload.add({'date': key, 'processes': list});
        }
      }
      if (payload.isEmpty) {
        return;
      }
      await v2BoardClient.reportDeviceTraffic(
        authStore.apiBaseUrl,
        authData,
        deviceId: deviceId,
        days: payload,
      );
      lastUploadAt = now;
      uploadError = null;
      notifyListeners();
    } catch (e) {
      uploadError = '$e';
    } finally {
      _uploading = false;
    }
  }

  /// 汇总最近 [daysBack] 天（含今天）内每个软件的流量与会话数。
  List<TrafficProcessStat> aggregate({int daysBack = 1}) {
    final now = DateTime.now();
    final cutoff = DateTime(now.year, now.month, now.day)
        .subtract(Duration(days: daysBack - 1));
    final aggregated = <String, TrafficProcessStat>{};
    days.forEach((dayKey, processes) {
      final parsed = DateTime.tryParse(dayKey);
      if (parsed == null || parsed.isBefore(cutoff)) {
        return;
      }
      processes.forEach((key, stat) {
        if (_isOwnProcess(stat.name, stat.path)) {
          return;
        }
        final target = aggregated.putIfAbsent(
          key,
          () => TrafficProcessStat(
            name: stat.name,
            path: stat.path,
            firstSeen: stat.firstSeen,
          ),
        );
        if (target.name.isEmpty) {
          target.name = stat.name;
        }
        if (target.path.isEmpty) {
          target.path = stat.path;
        }
        target.upload += stat.upload;
        target.download += stat.download;
        target.proxyUpload += stat.proxyUpload;
        target.proxyDownload += stat.proxyDownload;
        target.tcpSessions += stat.tcpSessions;
        target.udpSessions += stat.udpSessions;
        if (stat.firstSeen > 0 &&
            (target.firstSeen == 0 || stat.firstSeen < target.firstSeen)) {
          target.firstSeen = stat.firstSeen;
        }
        if (stat.lastSeen > target.lastSeen) {
          target.lastSeen = stat.lastSeen;
        }
      });
    });
    final result = aggregated.values.toList();
    result.sort((a, b) {
      final totalA = a.upload + a.download;
      final totalB = b.upload + b.download;
      return totalB.compareTo(totalA);
    });
    return result;
  }

  /// 实时会话列表（来自 Helper 最新快照）。
  List<Map<String, dynamic>> get liveSessions {
    final raw = snapshot?['sessions'];
    if (raw is! List) {
      return const [];
    }
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  /// 清空本机历史，并让 Helper 从零重新累计，避免旧计数被再次计入当天。
  Future<void> clearHistory() async {
    _resetting = true;
    days.clear();
    _base.clear();
    _baseStartedAt = 0;
    _trackerSeen.clear();
    _skipTrackerDeltasOnce = true;
    snapshot = null;
    _dirty = true;
    _lastPersist = null;
    try {
      await _persist();
      await helperClient.stopTraffic();
      await helperClient.startTraffic();
      running = true;
      error = null;
    } catch (e) {
      error = '重置流量统计失败：$e';
    } finally {
      _resetting = false;
    }
    notifyListeners();
  }
}
