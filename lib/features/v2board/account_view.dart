import 'dart:async';

import 'package:fl_clash/features/v2board/auth_store.dart';
import 'package:fl_clash/features/v2board/client.dart';
import 'package:fl_clash/features/v2board/device_fingerprint.dart';
import 'package:fl_clash/features/v2board/domain_probe_service.dart';
import 'package:fl_clash/features/v2board/security_report_service.dart';
import 'package:fl_clash/features/v2board/v2board_state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Dawn 账户页：展示登录态/设备/域名池，并提供刷新订阅、心跳、探测、登出。
class V2BoardAccountView extends StatefulWidget {
  const V2BoardAccountView({super.key});

  @override
  State<V2BoardAccountView> createState() => _V2BoardAccountViewState();
}

class _V2BoardAccountViewState extends State<V2BoardAccountView> {
  final AuthStore _authStore = AuthStore();
  Map<String, dynamic>? _userInfo;
  DeviceFingerprint? _fingerprint;
  DomainSwitchOutcome? _probeOutcome;
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void initState() {
    super.initState();
    v2BoardState.addListener(_handleStateChanged);
    _loadUserInfo();
    _loadFingerprint();
    _probeOutcome = DomainProbeService.instance.lastOutcome;
  }

  Future<void> _loadFingerprint() async {
    try {
      final fingerprint = await DeviceFingerprint.collect();
      if (mounted) {
        setState(() => _fingerprint = fingerprint);
      }
    } catch (_) {}
  }

  Future<void> _copySubscribeUrl(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) {
      return;
    }
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() => _copied = false);
      }
    });
  }

  Future<void> _loadUserInfo() async {
    try {
      await _authStore.init();
      final authData = _authStore.authData;
      if (authData == null) {
        return;
      }
      final userInfo = await v2BoardClient.getUserInfo(
        _authStore.apiBaseUrl,
        authData,
      );
      if (mounted) {
        setState(() => _userInfo = userInfo);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    v2BoardState.removeListener(_handleStateChanged);
    super.dispose();
  }

  void _handleStateChanged() {
    if (mounted) {
      setState(() {
        _probeOutcome = DomainProbeService.instance.lastOutcome;
      });
    }
  }

  // ignore: unused_element
  String _heartbeatLabel() {
    final at = v2BoardState.lastHeartbeatAt;
    if (at == null) {
      return '尚未上报';
    }
    final hh = at.hour.toString().padLeft(2, '0');
    final mm = at.minute.toString().padLeft(2, '0');
    final ss = at.second.toString().padLeft(2, '0');
    return '${v2BoardState.lastHeartbeatOk ? '正常' : '失败'} · $hh:$mm:$ss';
  }

  int _asInt(dynamic value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse('$value') ?? 0;
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) {
      return '0 B';
    }
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var index = 0;
    while (value >= 1024 && index < units.length - 1) {
      value /= 1024;
      index++;
    }
    return '${value.toStringAsFixed(index == 0 ? 0 : 2)} ${units[index]}';
  }

  List<Widget> _subscriptionItems() {
    final userInfo = _userInfo;
    if (userInfo == null) {
      return [
        _infoTile(
          glyph: AppGlyphs.verified,
          title: '订阅信息',
          subtitle: '加载中或暂不可用',
        ),
      ];
    }
    final plan = userInfo['plan'];
    final planName = plan is Map ? '${plan['name'] ?? '无订阅'}' : '无订阅';
    final total = _asInt(userInfo['transfer_enable']);
    final used = _asInt(userInfo['u']) + _asInt(userInfo['d']);
    final remaining = (total - used).clamp(0, total);
    final expiredAt = _asInt(userInfo['expired_at']);
    final expireText = expiredAt <= 0
        ? '长期有效'
        : DateTime.fromMillisecondsSinceEpoch(
            expiredAt * 1000,
          ).toString().substring(0, 10);
    return [
      _infoTile(
        glyph: AppGlyphs.verified,
        title: planName,
        subtitle: '到期 $expireText',
      ),
      _infoTile(
        glyph: AppGlyphs.dataUsage,
        title: '剩余流量',
        subtitle: '${_formatBytes(remaining)} / ${_formatBytes(total)}',
      ),
      _infoTile(
        glyph: AppGlyphs.cloudDownload,
        title: '已用流量',
        subtitle: _formatBytes(used),
      ),
    ];
  }

  Widget _infoTile({
    required Glyph glyph,
    required String title,
    required String subtitle,
  }) {
    return ListItem(
      leading: GlyphIcon(glyph),
      title: Text(title),
      subtitle: Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
    );
  }

  // ignore: unused_element
  Widget _actionTile({
    required Glyph glyph,
    required String label,
    VoidCallback? onPressed,
  }) {
    return ListItem(
      leading: GlyphIcon(glyph),
      title: Text(label),
      trailing: const GlyphIcon(AppGlyphs.chevronForward),
      onTap: onPressed,
    );
  }

  // ignore: unused_element
  Widget _subscribeLinkTile(String url) {
    return ListItem(
      leading: const GlyphIcon(AppGlyphs.copy),
      title: const Text('专属订阅链接'),
      subtitle: Text(
        _copied ? '已复制到剪贴板' : url,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const GlyphIcon(AppGlyphs.copy),
      onTap: () => _copySubscribeUrl(url),
    );
  }

  // ignore: unused_element
  List<Widget> _deviceItems() {
    final fingerprint = _fingerprint;
    final deviceId = v2BoardState.deviceId;
    return [
      _infoTile(
        glyph: AppGlyphs.target,
        title: '设备 ID',
        subtitle: deviceId.isEmpty ? '未注册' : deviceId,
      ),
      _infoTile(
        glyph: AppGlyphs.cpu,
        title: '网卡码',
        subtitle: (fingerprint?.mac.isNotEmpty ?? false)
            ? fingerprint!.mac
            : '暂未采集',
      ),
      _infoTile(
        glyph: AppGlyphs.cpu,
        title: '硬盘码',
        subtitle: (fingerprint?.diskSerial.isNotEmpty ?? false)
            ? fingerprint!.diskSerial
            : '暂未采集',
      ),
      _infoTile(
        glyph: AppGlyphs.cpu,
        title: '机器码',
        subtitle: (fingerprint?.machineGuid.isNotEmpty ?? false)
            ? fingerprint!.machineGuid
            : '暂未采集',
      ),
    ];
  }

  // ignore: unused_element
  List<Widget> _probeItems() {
    final outcome = _probeOutcome;
    if (outcome == null) {
      return [
        _infoTile(
          glyph: AppGlyphs.dns,
          title: '尚未探测',
          subtitle: '点「立即探测并切换域名」或等待自动探测',
        ),
      ];
    }
    return [
      _infoTile(
        glyph: AppGlyphs.refresh,
        title: '切换结果',
        subtitle: outcome.newActive == null
            ? '未切换'
            : '已切换到 ${outcome.newActive}',
      ),
      for (final result in outcome.all)
        _infoTile(
          glyph: AppGlyphs.dns,
          title: result.domain,
          subtitle: result.reachable ? '可达（${result.latencyMs}ms）' : '不可达',
        ),
      if (outcome.error != null)
        _infoTile(
          glyph: AppGlyphs.warning,
          title: '提示',
          subtitle: outcome.error!,
        ),
    ];
  }

  // ignore: unused_element
  List<Widget> _poolItems(List<String> pool, String activeDomain) {
    if (pool.isEmpty) {
      return [
        _infoTile(
          glyph: AppGlyphs.resources,
          title: '尚未下发域名池',
          subtitle: '当前使用面板地址',
        ),
      ];
    }
    return [
      for (final domain in pool)
        _infoTile(
          glyph: AppGlyphs.resources,
          title: domain == activeDomain ? '当前' : '备用',
          subtitle: domain,
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final state = v2BoardState;
    final colorScheme = context.colorScheme;
    return Scaffold(
      title: 'Clash 账户',
      isLoading: state.busy,
      body: ListView(
        padding: EdgeInsets.only(
          top: context.sectionsTopPadding,
          bottom: 32,
        ),
        children: [
          generateSection(
            title: '订阅',
            items: _subscriptionItems(),
          ),
          // risk188（内鬼分析）：检测到抓包/逆向工具 → 只给基本订阅，此处固定提示。
          if (SecurityReportService.instance.hasProhibitedTools) ...[
            const SizedBox(height: 12),
            const _ProhibitedToolsNotice(),
          ],
          // risk189：设备基本数据获取失败（被安全软件拦截等）→ 只给基本订阅。
          if (!SecurityReportService.instance.hasCompleteData) ...[
            const SizedBox(height: 12),
            const _IncompleteDataNotice(),
          ],
          // 2026-12-12 用户要求：账户信息/设备信息/域名探测/域名池 不再显示。
          if (state.notice != null) ...[
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                state.notice!,
                style: AppTextStyle.subheadline
                    .of(context)
                    .copyWith(color: colorScheme.primary),
              ),
            ),
          ],
          if (state.lastError != null) ...[
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                state.lastError!,
                style: AppTextStyle.subheadline
                    .of(context)
                    .copyWith(color: colorScheme.error),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TonalButton(
              size: TonalButtonSize.bar,
              glyph: AppGlyphs.block,
              label: '退出登录',
              onPressed: state.busy ? null : state.logout,
            ),
          ),
        ],
      ),
    );
  }
}
/// risk188（内鬼分析）：检测到抓包/逆向工具的固定提示卡。
///
/// 只做 UI 提示，不拦截登录、不影响基本网络服务；专属订阅的获取已由
/// [V2BoardState] 在解析订阅地址时跳过（服务端对违规设备同样 403 双保险）。
class _ProhibitedToolsNotice extends StatelessWidget {
  const _ProhibitedToolsNotice();

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final names = SecurityReportService.instance.prohibitedToolNames;
    final nameText = names.isEmpty
        ? ''
        : '命中：${names.take(6).join('、')}${names.length > 6 ? ' 等' : ''}';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colorScheme.errorContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '检测到抓包/逆向工具',
              style: AppTextStyle.subheadline.of(context).copyWith(
                    color: colorScheme.onErrorContainer,
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              '电脑上已安装抓包工具和逆向工具，我们不予支持，无法提供高质量服务，'
              '但保证基本的网络服务。有异议请发工单。',
              style: AppTextStyle.footnote.of(context).copyWith(
                    color: colorScheme.onErrorContainer,
                  ),
            ),
            if (nameText.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                nameText,
                style: AppTextStyle.caption1.of(context).copyWith(
                      color: colorScheme.onErrorContainer,
                    ),
              ),
            ],
            const SizedBox(height: 8),
            Text(
              '请在左侧菜单进入「工单」提交申诉。',
              style: AppTextStyle.footnote.of(context).copyWith(
                    color: colorScheme.onErrorContainer,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

/// risk189：设备基本数据获取失败的固定提示卡（安全软件拦截）。
class _IncompleteDataNotice extends StatelessWidget {
  const _IncompleteDataNotice();

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colorScheme.secondaryContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '设备数据获取失败',
              style: AppTextStyle.subheadline.of(context).copyWith(
                    color: colorScheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              '设备基本数据获取失败（可能被安全软件拦截）。'
              '请暂时关闭安全软件，或将本软件加入安全软件白名单后重试。'
              '当前仅提供基本订阅，专属订阅暂不可用。',
              style: AppTextStyle.footnote.of(context).copyWith(
                    color: colorScheme.onSecondaryContainer,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}
