import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/features/v2board/auth_store.dart';
import 'package:fl_clash/features/v2board/client.dart';
import 'package:fl_clash/features/v2board/remote_assist_page_lock.dart';
import 'package:fl_clash/features/v2board/remote_assist_service.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

/// 远程协助页（Dawn 客户端，risk190）。
///
/// 用途：用户在软件内填报错/无法使用的情况并选择「申请后多久内可以远程」，管理员在
/// 面板「设备管理 → 远程协助」看到申请后，用 RustDesk 连接本机 ID 远程协助。
/// - 远程桌面由随安装包附带的 RustDesk fork 无头组件承担
///   （`{app}\rustdesk\rustdesk.exe --server --dawn-ipc=...`），不会打开 RustDesk 窗口；
/// - 免安装、免管理员：不装服务、不设固定密码；
/// - 管理员连接时由 [RemoteAssistService] 在 Dawn 内弹窗，用户点「同意」才授权。
class RemoteAssistView extends StatefulWidget {
  const RemoteAssistView({super.key});

  @override
  State<RemoteAssistView> createState() => _RemoteAssistViewState();
}

/// 「申请后多久内可以远程」选项（小时）：用户选的是申请之后的可用时长，
/// 不是具体钟点时间段（2026-12-15 按用户要求调整）。
const List<int> _availHourOptions = [1, 2, 4, 8, 12, 24];

class _RemoteAssistViewState extends State<RemoteAssistView> {
  final AuthStore _authStore = AuthStore();
  final RemoteAssistService _service = RemoteAssistService.instance;
  final TextEditingController _descController = TextEditingController();

  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _requests = const [];
  int? _availHours;
  String _rustdeskId = '';
  String? _idError;
  bool _preparing = false;
  bool _serviceReady = false;
  bool _sessionActive = false;
  bool _consentPending = false;
  bool _submitting = false;
  String? _formError;
  RemoteAssistLockState _lockState = RemoteAssistLockState.unlocked;
  bool _lockLoading = true;
  bool _lockBusy = false;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _service.addListener(_onServiceChanged);
    _initialize();
    // 20 秒静默刷新一次：管理员改状态/写备注后用户端能及时看到
    _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      _silentRefresh();
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _service.removeListener(_onServiceChanged);
    _descController.dispose();
    super.dispose();
  }

  Future<void> _initialize() async {
    final state = await RemoteAssistPageLock.read();
    if (!mounted) {
      return;
    }
    setState(() {
      _lockState = state;
      _lockLoading = false;
      if (state != RemoteAssistLockState.unlocked) {
        _loading = false;
      }
    });
    if (state == RemoteAssistLockState.unlocked) {
      await _bootstrap();
    }
  }

  Future<void> _bootstrap() async {
    if (_lockState != RemoteAssistLockState.unlocked) {
      return;
    }
    await _loadRequests();
    await _ensureService();
  }

  Future<void> _ensureService() async {
    if (mounted) {
      setState(() {
        _preparing = _service.starting;
        _idError = _service.error;
      });
    }
    await _service.ensureStarted();
    _syncService();
  }

  void _onServiceChanged() {
    if (!mounted) {
      return;
    }
    _syncService();
  }

  void _syncService() {
    if (!mounted) {
      return;
    }
    setState(() {
      _rustdeskId = _service.helperId;
      _preparing = _service.starting;
      _idError = _service.error;
      _serviceReady = _service.ready;
      _sessionActive = _service.sessionActive;
      _consentPending = _service.consentPending;
    });
  }

  Future<void> _loadRequests() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      await _authStore.init();
      final authData = _authStore.authData;
      if (authData == null) {
        if (mounted) {
          setState(() {
            _error = '登录信息已失效，请重新登录';
            _loading = false;
          });
        }
        return;
      }
      final list = await v2BoardClient.fetchRemoteAssist(
        _authStore.apiBaseUrl,
        authData,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _requests = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Map<String, dynamic>? get _activeRequest {
    for (final r in _requests) {
      final st = (r['status'] as num?)?.toInt() ?? 0;
      if (st == 0 || st == 1) {
        return r;
      }
    }
    return null;
  }

  Future<void> _silentRefresh() async {
    if (_lockState != RemoteAssistLockState.unlocked ||
        _submitting ||
        !mounted) {
      return;
    }
    try {
      await _authStore.init();
      final authData = _authStore.authData;
      if (authData == null) {
        return;
      }
      final list = await v2BoardClient.fetchRemoteAssist(
        _authStore.apiBaseUrl,
        authData,
      );
      if (!mounted) {
        return;
      }
      if (list.isNotEmpty || _requests.isNotEmpty) {
        setState(() => _requests = list);
      }
    } catch (_) {
      // 静默刷新失败不打扰用户
    }
  }

  /// 可远程时间展示文案：新协议「申请后 N 小时内（截止 …）」，旧记录回退为
  /// slots 拼接（0.9.23 及更早提交的申请）。
  String _availText(Map<String, dynamic> request) {
    final hours = (request['avail_hours'] as num?)?.toInt() ?? 0;
    final deadline = (request['deadline'] as num?)?.toInt() ?? 0;
    if (hours > 0) {
      final base = '申请后 $hours 小时内';
      return deadline > 0 ? '$base（截止 ${_formatTime(deadline)}）' : base;
    }
    final slots =
        (request['slots'] as List?)?.map((e) => '$e').toList() ??
        const <String>[];
    return slots.join(' / ');
  }

  Future<void> _copyId() async {
    if (_rustdeskId.isEmpty) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: _rustdeskId));
    dialogs.showBanner('已复制本机 ID：$_rustdeskId');
  }

  Future<void> _copyError(String detail) async {
    final buffer = StringBuffer()
      ..writeln('页面：远程协助')
      ..writeln('时间：${DateTime.now().toString()}')
      ..writeln('错误信息：$detail');
    await Clipboard.setData(ClipboardData(text: buffer.toString().trim()));
    if (!mounted) {
      return;
    }
    dialogs.showBanner('错误信息已复制，请粘贴到工单中提交');
  }

  Future<void> _lockPage() async {
    final confirmed = await dialogs.showMessage(
      title: '锁定远程协助页面',
      message: const TextSpan(
        text: '锁定后只能在当前这台电脑上解锁，其他电脑无法解锁该页面。确定锁定吗？',
      ),
      confirmText: '锁定',
      cancelText: '取消',
      destructive: true,
    );
    if (confirmed != true) {
      return;
    }
    if (mounted) {
      setState(() => _lockBusy = true);
    }
    try {
      await RemoteAssistPageLock.lock();
      if (!mounted) {
        return;
      }
      setState(() {
        _lockState = RemoteAssistLockState.lockedHere;
        _lockBusy = false;
      });
      dialogs.showBanner('页面已锁定，只能在当前电脑上解锁');
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() => _lockBusy = false);
      await dialogs.showAlert(
        title: '锁定失败',
        message: TextSpan(text: '$e'),
      );
    }
  }

  Future<void> _unlockPage() async {
    if (_lockState == RemoteAssistLockState.lockedElsewhere) {
      dialogs.showBanner('只能在创建锁定的那台电脑上解锁');
      return;
    }
    final confirmed = await dialogs.showMessage(
      title: '解锁远程协助页面',
      message: const TextSpan(text: '确定在当前电脑上解锁远程协助页面吗？'),
      confirmText: '解锁',
      cancelText: '取消',
    );
    if (confirmed != true) {
      return;
    }
    if (mounted) {
      setState(() => _lockBusy = true);
    }
    try {
      await RemoteAssistPageLock.unlock();
      if (!mounted) {
        return;
      }
      setState(() {
        _lockState = RemoteAssistLockState.unlocked;
        _lockBusy = false;
        _loading = true;
        _error = null;
        _requests = const [];
      });
      await _bootstrap();
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() => _lockBusy = false);
      await dialogs.showAlert(
        title: '解锁失败',
        message: TextSpan(text: '$e'),
      );
    }
  }

  Future<void> _submit() async {
    if (_submitting) {
      return;
    }
    final desc = _descController.text.trim();
    if (desc.isEmpty) {
      setState(() => _formError = '请填写问题描述');
      return;
    }
    if (_availHours == null) {
      setState(() => _formError = '请选择方便协助的时间');
      return;
    }
    if (_rustdeskId.isEmpty) {
      setState(() => _formError = '暂时无法获取本机 ID，请点击「重试」');
      return;
    }
    setState(() {
      _submitting = true;
      _formError = null;
    });
    try {
      await _authStore.init();
      final authData = _authStore.authData;
      if (authData == null) {
        if (mounted) {
          setState(() {
            _submitting = false;
            _formError = '登录信息已失效，请重新登录';
          });
        }
        return;
      }
      await v2BoardClient.submitRemoteAssist(
        _authStore.apiBaseUrl,
        authData,
        rustdeskId: _rustdeskId,
        description: desc,
        availHours: _availHours,
        deviceId: _authStore.deviceId,
      );
      if (!mounted) {
        return;
      }
      _descController.clear();
      setState(() {
        _availHours = null;
        _submitting = false;
      });
      dialogs.showBanner('申请已提交，请保持 Clash 开启并留意确认弹窗');
      await _ensureService();
      await _loadRequests();
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _submitting = false;
        _formError = '$e';
      });
    }
  }

  Future<void> _cancel(int id) async {
    final confirmed = await dialogs.showMessage(
      title: '取消申请',
      message: const TextSpan(text: '确定取消这条远程协助申请吗？'),
      confirmText: '取消申请',
      cancelText: '再想想',
      destructive: true,
    );
    if (confirmed != true) {
      return;
    }
    try {
      await _authStore.init();
      final authData = _authStore.authData;
      if (authData == null) {
        return;
      }
      await v2BoardClient.cancelRemoteAssist(
        _authStore.apiBaseUrl,
        authData,
        id,
      );
      if (!mounted) {
        return;
      }
      dialogs.showBanner('已取消申请');
      await _loadRequests();
    } catch (e) {
      if (mounted) {
        await dialogs.showAlert(
          title: '取消失败',
          message: TextSpan(text: '$e'),
        );
      }
    }
  }

  String _statusText(int status) {
    switch (status) {
      case 0:
        return '待处理';
      case 1:
        return '处理中';
      case 2:
        return '已完成';
      case 3:
        return '已取消';
      default:
        return '未知';
    }
  }

  String _formatTime(dynamic value) {
    final ts = (value as num?)?.toInt() ?? 0;
    if (ts <= 0) {
      return '-';
    }
    final d = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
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

  Widget _buildReadyCard() {
    final colorScheme = context.colorScheme;
    final idText = _rustdeskId.isNotEmpty
        ? '本机 ID：$_rustdeskId'
        : (_preparing ? '正在获取本机 ID…' : '本机 ID 未获取');
    final hint =
        _idError ??
        (_sessionActive
            ? '工作人员正在为你远程协助；如需结束，请关闭 Clash 或断开连接。'
            : _consentPending
                ? '有工作人员请求连接，请在弹出的窗口中确认是否同意。'
                : '需要帮助时，在下方提交申请即可。工作人员连接前会先征得你的同意。');
    return _sectionCard('远程协助', [
      Row(
        children: [
          const GlyphIcon(AppGlyphs.devices),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  idText,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  hint,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: _idError != null
                        ? colorScheme.error
                        : colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (_rustdeskId.isNotEmpty)
            TextButton(onPressed: _copyId, child: const Text('复制')),
        ],
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: FilledButton(
              onPressed: _preparing
                  ? null
                  : () => _service.restart(),
              child: Text(_serviceReady ? '重新准备远程协助' : '开启远程协助'),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _preparing
                ? null
                : () => _service.ensureStarted(),
            child: const Text('重试'),
          ),
          if (_idError != null)
            TextButton(
              onPressed: () => _copyError(_idError!),
              child: const Text('复制错误信息'),
            ),
        ],
      ),
    ]);
  }

  Widget _buildFormSection() {
    final colorScheme = context.colorScheme;
    return _sectionCard('申请远程协助', [
      Text(
        '请说明遇到的问题，并选择方便接受协助的有效时间。工作人员会在该时间内联系你，连接前需要你确认。',
        style: TextStyle(
          fontSize: 12,
          height: 1.5,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _descController,
        maxLines: 5,
        minLines: 3,
        maxLength: 1000,
        decoration: const InputDecoration(
          hintText: '例如：客户端无法连接、订阅更新失败、打开网页报错等（越详细越好）',
        ),
        onChanged: (_) {
          if (_formError != null) {
            setState(() => _formError = null);
          }
        },
      ),
      const SizedBox(height: 4),
      Text(
        '请选择方便协助的时间（单选）',
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: colorScheme.onSurface,
        ),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [for (final hours in _availHourOptions) _buildHourChip(hours)],
      ),
      if (_formError != null) ...[
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                _formError!,
                style: TextStyle(color: colorScheme.error, fontSize: 13),
              ),
            ),
            TextButton(
              onPressed: () => _copyError(_formError!),
              child: const Text('复制错误信息'),
            ),
          ],
        ),
      ],
      const SizedBox(height: 14),
      FilledButton(
        onPressed: _submitting ? null : _submit,
        child: Text(_submitting ? '提交中…' : '提交申请'),
      ),
    ]);
  }

  Widget _buildHourChip(int hours) {
    final colorScheme = context.colorScheme;
    final selected = _availHours == hours;
    return GestureDetector(
      onTap: () {
        setState(() {
          _availHours = selected ? null : hours;
          _formError = null;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
          '申请后 $hours 小时内',
          style: TextStyle(
            fontSize: 13,
            color: selected ? colorScheme.onPrimary : colorScheme.onSurface,
          ),
        ),
      ),
    );
  }

  Widget _buildActiveSection(Map<String, dynamic> request) {
    final colorScheme = context.colorScheme;
    final id = (request['id'] as num?)?.toInt() ?? 0;
    final status = (request['status'] as num?)?.toInt() ?? 0;
    final avail = _availText(request);
    final note = '${request['admin_note'] ?? ''}'.trim();
    final desc = '${request['description'] ?? ''}'.trim();
    return _sectionCard('进行中的申请', [
      Row(
        children: [
          const GlyphIcon(AppGlyphs.clock),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '申请 #$id · ${request['status_text'] ?? _statusText(status)}',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      Text(
        desc,
        style: const TextStyle(fontSize: 13, height: 1.5),
      ),
      if (avail.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(
          '可远程时间：$avail',
          style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
        ),
      ],
      if (note.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(
          '工作人员备注：$note',
          style: TextStyle(fontSize: 13, color: colorScheme.onSurface),
        ),
      ],
      const SizedBox(height: 8),
      Row(
        children: [
          Text(
            '提交于 ${_formatTime(request['created_at'])}',
            style: TextStyle(
              fontSize: 12,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          TextButton(
            onPressed: () => _cancel(id),
            child: const Text('取消申请'),
          ),
        ],
      ),
      Text(
        '提交后请保持 Clash 运行。工作人员连接前会先向你确认，同意后才会开始；处理结果会显示在这里。',
        style: TextStyle(
          fontSize: 12,
          height: 1.5,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    ]);
  }

  Widget _buildRequestCard(Map<String, dynamic> request) {
    final colorScheme = context.colorScheme;
    final id = (request['id'] as num?)?.toInt() ?? 0;
    final status = (request['status'] as num?)?.toInt() ?? 0;
    final avail = _availText(request);
    final note = '${request['admin_note'] ?? ''}'.trim();
    final desc = '${request['description'] ?? ''}'.trim();
    final Color bg;
    final Color fg;
    switch (status) {
      case 0:
        bg = colorScheme.errorContainer;
        fg = colorScheme.onErrorContainer;
        break;
      case 1:
        bg = colorScheme.primaryContainer;
        fg = colorScheme.onPrimaryContainer;
        break;
      case 2:
        bg = colorScheme.secondaryContainer;
        fg = colorScheme.onSecondaryContainer;
        break;
      default:
        bg = colorScheme.surfaceContainerHighest;
        fg = colorScheme.onSurfaceVariant;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '申请 #$id',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${request['status_text'] ?? _statusText(status)}',
                    style: TextStyle(fontSize: 12, color: fg),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(desc, style: const TextStyle(fontSize: 13, height: 1.5)),
            if (avail.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '可远程时间：$avail',
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            if (note.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '工作人员备注：$note',
                style: const TextStyle(fontSize: 13),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              '提交于 ${_formatTime(request['created_at'])}',
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNotesSection() {
    final colorScheme = context.colorScheme;
    return _sectionCard('说明', [
      Text(
        '• 远程协助在 Clash 内完成，不需要另外安装远程软件，也不会弹出其他远程软件窗口；\n'
        '• 工作人员连接你的电脑前，会先在 Clash 中向你确认，必须由你本人同意后才会建立连接；\n'
        '• 协助过程中请保持 Clash 运行；如需结束，可关闭 Clash 或断开连接；\n'
        '• 提交申请后，请在所选的有效时间内保持 Clash 开启并联网。',
        style: TextStyle(
          fontSize: 12,
          height: 1.7,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    ]);
  }

  Widget _buildErrorView() {
    final colorScheme = context.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GlyphIcon(AppGlyphs.error, size: 48),
            const SizedBox(height: 12),
            Text(
              _error ?? '加载失败',
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton(onPressed: _loadRequests, child: const Text('重试')),
                if (_error != null) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => _copyError(_error!),
                    child: const Text('复制错误信息'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLockedView() {
    final colorScheme = context.colorScheme;
    final elsewhere = _lockState == RemoteAssistLockState.lockedElsewhere;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GlyphIcon(AppGlyphs.lock, size: 48),
            const SizedBox(height: 12),
            const Text(
              '远程协助页面已锁定',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              elsewhere
                  ? '该页面只能在创建锁定的那台电脑上解锁。'
                  : '此页面只能在当前这台电脑上解锁。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: elsewhere
                    ? colorScheme.error
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _lockBusy ? null : _unlockPage,
              child: Text(_lockBusy ? '处理中…' : '解锁'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_lockLoading) {
      return const Scaffold(
        title: '远程协助',
        isLoading: true,
        body: Center(child: ActivityIndicator()),
      );
    }
    if (_lockState != RemoteAssistLockState.unlocked) {
      return Scaffold(
        title: '远程协助',
        body: _buildLockedView(),
      );
    }
    final active = _activeRequest;
    final history = _requests.where((r) => r != active).toList();
    return Scaffold(
      title: '远程协助',
      isLoading: _loading && _requests.isEmpty,
      body: _loading && _requests.isEmpty
          ? const Center(child: ActivityIndicator())
          : _error != null && _requests.isEmpty
              ? _buildErrorView()
              : ListView(
                  padding: EdgeInsets.only(
                    top: context.sectionsTopPadding,
                    bottom: 32,
                  ),
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 12, bottom: 2),
                        child: TextButton(
                          onPressed: _lockBusy ? null : _lockPage,
                          child: const Text('（开发中）'),
                        ),
                      ),
                    ),
                    _buildReadyCard(),
                    if (active != null)
                      _buildActiveSection(active)
                    else
                      _buildFormSection(),
                    if (history.isNotEmpty) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 14, 16, 2),
                        child: Text(
                          '历史申请',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: context.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      for (final request in history) _buildRequestCard(request),
                    ],
                    _buildNotesSection(),
                  ],
                ),
    );
  }
}
