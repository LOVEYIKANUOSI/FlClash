import 'dart:async';

import 'package:fl_clash/features/v2board/traffic_service.dart';
import 'package:fl_clash/common/common.dart' show dialogs;
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

/// 流量检查页：展示系统级（ETW）按软件汇总的上传/下载/会话数与实时会话元数据。
///
/// 采集组件是随 Dawn 安装的 FlClashHelperService（LocalSystem Windows 服务），
/// 不额外启动独立程序；本页只读取 Helper 的统计快照，并把聚合结果加密保存到本机
/// （默认 7 天）。
class TrafficView extends StatefulWidget {
  const TrafficView({super.key});

  @override
  State<TrafficView> createState() => _TrafficViewState();
}

class _TrafficViewState extends State<TrafficView> {
  final TrafficService _service = TrafficService.instance;

  bool _loading = true;
  int _daysBack = 1;
  String? _selectedKey;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _service.addListener(_onServiceChanged);
    unawaited(_bootstrap());
    _refreshTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) {
        if (mounted) {
          setState(() {});
        }
      },
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _service.removeListener(_onServiceChanged);
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await _service.activate();
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  Future<void> _copyError(String detail) async {
    final buffer = StringBuffer()
      ..writeln('页面：流量检查')
      ..writeln('时间：${DateTime.now().toString()}')
      ..writeln('错误信息：$detail');
    await Clipboard.setData(ClipboardData(text: buffer.toString().trim()));
    if (!mounted) {
      return;
    }
    dialogs.showBanner('错误信息已复制，请粘贴到工单中提交');
  }

  void _onServiceChanged() {
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  String _formatBytes(num bytes) {
    if (bytes <= 0) {
      return '0 B';
    }
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(unit == 0 ? 0 : 2)} ${units[unit]}';
  }

  String _formatTime(int ts) {
    if (ts <= 0) {
      return '-';
    }
    final d = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }

  Widget _sectionCard(String title, List<Widget> children) {
    final colorScheme = context.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryCard(List<TrafficProcessStat> stats) {
    final upload = stats.fold<int>(0, (sum, stat) => sum + stat.upload);
    final download = stats.fold<int>(0, (sum, stat) => sum + stat.download);
    final proxyUpload = stats.fold<int>(0, (sum, stat) => sum + stat.proxyUpload);
    final proxyDownload = stats.fold<int>(
      0,
      (sum, stat) => sum + stat.proxyDownload,
    );
    final directUpload = stats.fold<int>(
      0,
      (sum, stat) => sum + stat.directUpload,
    );
    final directDownload = stats.fold<int>(
      0,
      (sum, stat) => sum + stat.directDownload,
    );
    final sessions = stats.fold<int>(0, (sum, stat) => sum + stat.sessions);
    final colorScheme = context.colorScheme;
    Widget metric(String label, String value) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              value,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }

    Widget splitMetric(String label, int up, int down, bool primary) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: primary
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '↑ ${_formatBytes(up)}  ↓ ${_formatBytes(down)}',
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }

    Widget errorLine(String text, String detail) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                text,
                style: TextStyle(fontSize: 11, color: colorScheme.error),
              ),
            ),
          ),
          TextButton(
            onPressed: () => _copyError(detail),
            child: const Text('复制错误信息', style: TextStyle(fontSize: 11)),
          ),
        ],
      );
    }

    return _sectionCard('流量概览', [
      Row(
        children: [
          _rangeChip('今天', 1),
          const SizedBox(width: 8),
          _rangeChip('近 7 天', 7),
        ],
      ),
      const SizedBox(height: 14),
      Row(
        children: [
          splitMetric('走了代理', proxyUpload, proxyDownload, true),
          const SizedBox(width: 16),
          splitMetric('没走代理', directUpload, directDownload, false),
        ],
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          metric('总上传', _formatBytes(upload)),
          metric('总下载', _formatBytes(download)),
          metric('会话数', '$sessions'),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '按软件汇总统计；共 ${stats.length} 个软件。',
        style: TextStyle(
          fontSize: 12,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      if (_service.lastUploadAt != null || _service.uploadError != null) ...[
        const SizedBox(height: 4),
        if (_service.uploadError != null)
          errorLine(
            '数据同步失败：${_service.uploadError}',
            '数据同步失败：${_service.uploadError}',
          )
        else
          Text(
            '数据已同步：${_service.lastUploadAt}',
            style: TextStyle(
              fontSize: 11,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
      ],
      if (_service.error != null) ...[
        const SizedBox(height: 4),
        errorLine(
          '状态：${_service.error}',
          '状态：${_service.error}',
        ),
      ],
    ]);
  }

  Widget _rangeChip(String label, int days) {
    final colorScheme = context.colorScheme;
    final selected = _daysBack == days;
    return GestureDetector(
      onTap: () {
        setState(() {
          _daysBack = days;
          _selectedKey = null;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? colorScheme.primary
              : colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected
                ? colorScheme.primary
                : colorScheme.outlineVariant,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: selected ? colorScheme.onPrimary : colorScheme.onSurface,
          ),
        ),
      ),
    );
  }

  Map<String, int> _activeByPath() {
    final result = <String, int>{};
    final processes = _service.snapshot?['processes'];
    if (processes is! List) {
      return result;
    }
    for (final raw in processes) {
      if (raw is! Map) {
        continue;
      }
      final process = Map<String, dynamic>.from(raw);
      final path = '${process['path'] ?? ''}'.trim();
      if (path.isEmpty) {
        continue;
      }
      result[path] =
          (result[path] ?? 0) + ((process['active_sessions'] as num?)?.toInt() ?? 0);
    }
    return result;
  }

  List<Map<String, dynamic>> _sessionsForProcess(TrafficProcessStat stat) {
    final sessions = _service.liveSessions;
    if (sessions.isEmpty) {
      return const [];
    }
    // Helper 的会话记录带 pid/name；这里用最新快照里 path -> pids 的映射过滤。
    final pids = <int>{};
    final processes = _service.snapshot?['processes'];
    if (processes is List) {
      for (final raw in processes) {
        if (raw is! Map) {
          continue;
        }
        final process = Map<String, dynamic>.from(raw);
        final path = '${process['path'] ?? ''}'.trim();
        final name = '${process['name'] ?? ''}'.trim();
        if ((stat.path.isNotEmpty && path == stat.path) ||
            (stat.path.isEmpty && name == stat.name)) {
          pids.add((process['pid'] as num?)?.toInt() ?? 0);
        }
      }
    }
    final matched = pids.contains(0) ? <int>{} : pids;
    return sessions
        .where((session) {
          final pid = (session['pid'] as num?)?.toInt() ?? 0;
          return matched.contains(pid);
        })
        .take(50)
        .toList();
  }

  Widget _buildSessionList(List<Map<String, dynamic>> sessions) {
    final colorScheme = context.colorScheme;
    if (sessions.isEmpty) {
      return Text(
        '暂时没有连接明细，连接次数仍会继续统计。',
        style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final session in sessions)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: session['active'] == true
                        ? colorScheme.primaryContainer
                        : colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${session['protocol'] ?? ''}'.toUpperCase(),
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: session['active'] == true
                          ? colorScheme.onPrimaryContainer
                          : colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (session['domain'] ?? '').toString().isNotEmpty
                            ? '${session['domain']} (${session['remote_ip'] ?? ''}:${session['remote_port'] ?? ''})'
                            : '${session['remote_ip'] ?? ''}:${session['remote_port'] ?? ''}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '本机 ${session['local_ip'] ?? ''}:${session['local_port'] ?? ''}'
                        ' · ↑${_formatBytes((session['upload'] as num?) ?? 0)}'
                        ' ↓${_formatBytes((session['download'] as num?) ?? 0)}',
                        style: TextStyle(
                          fontSize: 11,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Text(
                  session['active'] == true
                      ? '活跃'
                      : _formatTime((session['last_seen'] as num?)?.toInt() ?? 0),
                  style: TextStyle(
                    fontSize: 10,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _processCard(List<TrafficProcessStat> stats) {
    final colorScheme = context.colorScheme;
    final activeByPath = _activeByPath();
    if (stats.isEmpty) {
      return _sectionCard('按软件统计', [
        Text(
          '还没有流量数据，使用电脑上网后再回来看看。',
          style: TextStyle(
            fontSize: 12,
            height: 1.5,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ]);
    }
    return _sectionCard('按软件统计', [
      for (final stat in stats.take(100)) ...[
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            setState(() {
              _selectedKey = _selectedKey == stat.path ? null : stat.path;
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            stat.name.isEmpty ? '未知软件' : stat.name,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (stat.path.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              stat.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '代理 ↑${_formatBytes(stat.proxyUpload)}  ↓${_formatBytes(stat.proxyDownload)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '直连 ↑${_formatBytes(stat.directUpload)}  ↓${_formatBytes(stat.directDownload)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '会话 ${stat.sessions}'
                          '${activeByPath[stat.path] != null ? ' · 活跃 ${activeByPath[stat.path]}' : ''}',
                          style: TextStyle(
                            fontSize: 11,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                if (_selectedKey == stat.path) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '最近连接（最多显示 50 条）',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _buildSessionList(_sessionsForProcess(stat)),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const Divider(height: 1),
      ],
    ]);
  }

  Widget _notesCard() {
    final colorScheme = context.colorScheme;
    return _sectionCard('说明', [
      Text(
        '• 统计覆盖本机所有联网软件，包括未走 Clash 代理的程序；\n'
        '• 只记录软件、流量大小、连接次数、协议和目标地址等基本信息，不会读取或保存网页内容；\n'
        '• 仅在本机内部传输的数据不计入；首次使用会请求管理员权限以启用完整统计；\n'
        '• 本机记录默认保留 7 天，并加密保存在你的电脑上；\n'
        '• 「走了代理」和「没走代理」按实际连接方式区分；Clash 自身的程序和服务不计入统计，代理流量会记到发起访问的软件上；\n'
        '• 流量统计默认开启且无法手动关闭；显示的域名仅供参考，个别连接可能不显示域名。',
        style: TextStyle(
          fontSize: 12,
          height: 1.7,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final stats = _service.aggregate(daysBack: _daysBack);
    return Scaffold(
      title: '流量检查',
      isLoading: _loading,
      body: _loading
          ? const Center(child: ActivityIndicator())
          : ListView(
              padding: EdgeInsets.only(
                top: context.sectionsTopPadding,
                bottom: 32,
              ),
              children: [
                _summaryCard(stats),
                _processCard(stats),
                _notesCard(),
              ],
            ),
    );
  }
}
