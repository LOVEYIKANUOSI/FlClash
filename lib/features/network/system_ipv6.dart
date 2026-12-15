import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';

/// Windows 系统 IPv6 的开关状态（只看「系统有没有把它禁掉」，不代表上游网络支持 IPv6）。
class SystemIpv6Status {
  const SystemIpv6Status({
    required this.registryDisabled,
    required this.bindingEnabled,
    required this.hasAdapter,
    this.error,
  });

  /// 注册表 `Tcpip6\Parameters\DisabledComponents` 非 0 = 被策略/优化工具禁过。
  final bool registryDisabled;

  /// 是否至少有一个已连接网卡启用了 `ms_tcpip6` 绑定。
  final bool bindingEnabled;

  /// 是否存在已连接的网卡。
  final bool hasAdapter;

  final String? error;

  /// 系统层面看起来已启用。
  bool get enabled => hasAdapter && bindingEnabled && !registryDisabled;

  /// 系统确实把 IPv6 关掉了（而不是上游不给 IPv6）。
  bool get disabled => hasAdapter && (registryDisabled || !bindingEnabled);

  @override
  String toString() =>
      'SystemIpv6Status(registryDisabled: $registryDisabled, '
      'bindingEnabled: $bindingEnabled, hasAdapter: $hasAdapter, '
      'error: $error)';
}

/// Windows 系统 IPv6 的检测与启用。
///
/// 客户端通过 `windows/runner/runner.exe.manifest` 的
/// `requestedExecutionLevel = requireAdministrator` 以管理员身份启动，
/// 因此这里检测到系统 IPv6 被禁用时可以直接改注册表/网卡绑定，不需要再弹 UAC。
///
/// 检测（只读）：`Get-NetAdapter` + `Get-NetAdapterBinding` +
/// 读注册表 `Tcpip6\Parameters\DisabledComponents`。
///
/// 启用：写临时 PowerShell 脚本，把 `DisabledComponents` 置 0 并给所有
/// 已连接网卡启用 `ms_tcpip6` 绑定，随后轮询状态确认生效。
class SystemIpv6 {
  SystemIpv6._();

  static final SystemIpv6 instance = SystemIpv6._();

  static const _pollInterval = Duration(seconds: 2);
  static const _pollTimes = 3;

  /// 检测结果缓存：`inspect()` 要起一个 PowerShell 进程（约 1s），
  /// 后台 IPv6 探测每次都会调它，必须缓存，否则会频繁抢 CPU 造成卡顿感。
  static const _cacheTtl = Duration(minutes: 5);

  bool _attempted = false;
  SystemIpv6Status? _statusCache;
  DateTime? _statusAt;

  /// 是否已经尝试过开启（每进程只跑一次）。
  bool get attempted => _attempted;

  /// 允许重新尝试（延迟测试失败时会调用：启动时那次可能被拒绝/网络未就绪）。
  void resetAttempt() {
    _attempted = false;
  }

  Future<SystemIpv6Status> inspect({bool force = false}) async {
    if (!system.isWindows) {
      return const SystemIpv6Status(
        registryDisabled: false,
        bindingEnabled: true,
        hasAdapter: true,
      );
    }
    final cached = _statusCache;
    final at = _statusAt;
    if (!force &&
        cached != null &&
        at != null &&
        DateTime.now().difference(at) < _cacheTtl) {
      return cached;
    }
    try {
      final result = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', _inspectScript],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      final output = '${result.stdout}'.trim();
      final line = output.split('\n').lastWhere(
        (value) => value.trim().startsWith('{'),
        orElse: () => '',
      );
      if (line.isEmpty) {
        return SystemIpv6Status(
          registryDisabled: false,
          bindingEnabled: false,
          hasAdapter: false,
          error: '无法解析检测结果: $output',
        );
      }
      final data = jsonDecode(line) as Map<String, dynamic>;
      final status = SystemIpv6Status(
        registryDisabled: data['registryDisabled'] as bool? ?? false,
        bindingEnabled: data['bindingEnabled'] as bool? ?? false,
        hasAdapter: data['hasAdapter'] as bool? ?? false,
      );
      _statusCache = status;
      _statusAt = DateTime.now();
      return status;
    } catch (e) {
      return SystemIpv6Status(
        registryDisabled: false,
        bindingEnabled: false,
        hasAdapter: false,
        error: e.toString(),
      );
    }
  }

  /// 当前进程是否有管理员权限。
  Future<bool> isElevated() async {
    if (!system.isWindows) {
      return false;
    }
    try {
      final result = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', _elevatedScript],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      return '${result.stdout}'.toLowerCase().contains('true');
    } catch (e) {
      commonPrint.log('[IPv6] 管理员权限检测失败: $e');
      return false;
    }
  }

  /// 检测系统 IPv6；如果被系统禁用，则执行开启脚本。
  ///
  /// 客户端普通权限运行时，会通过 UAC 提权（`Start-Process -Verb RunAs`）
  /// 执行开启脚本（用户 2026-12-12 要求：启动时自动打开系统 IPv6）。
  /// 用户拒绝 UAC 或提权失败只记日志，不影响主流程。
  ///
  /// 返回 true 表示「系统层面现在已启用」（原本就开着也算）。
  Future<bool> ensureEnabled({bool force = false}) async {
    final status = await inspect();
    if (status.enabled) {
      return true;
    }
    if (!status.disabled) {
      // 没有网卡或检测失败，不做任何系统改动。
      return false;
    }
    if (_attempted && !force) {
      return false;
    }
    _attempted = true;
    commonPrint.log('[IPv6] 系统 IPv6 被禁用，正在尝试开启: $status');
    final executed = await _runEnableScript();
    if (!executed) {
      return false;
    }
    for (var i = 0; i < _pollTimes; i++) {
      await Future<void>.delayed(_pollInterval);
      // 刚改过注册表/网卡绑定：必须跳过缓存重新检测。
      final next = await inspect(force: true);
      if (next.enabled) {
        commonPrint.log('[IPv6] 系统 IPv6 已启用');
        return true;
      }
    }
    commonPrint.log('[IPv6] 开启脚本执行后仍未检测到系统 IPv6 启用');
    return false;
  }

  Future<bool> _runEnableScript() async {
    try {
      final scriptFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}dawn-enable-ipv6.ps1',
      );
      // 🔴 必须带 UTF-8 BOM：Windows PowerShell 5.1 读取无 BOM 的 .ps1 时按
      // 系统 ANSI 编码（中文系统 GBK）解码，任何非 ASCII 字符都会变成乱码并
      // 导致脚本语法错误（2026-12-12 实测：脚本含中文注释 → 解析失败 →
      // IPv6 从未真正开启过）。BOM + 全英文脚本双保险。
      await scriptFile.writeAsString('\uFEFF$_enableScript', flush: true);
      final List<String> args;
      if (await isElevated()) {
        args = [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          scriptFile.path,
        ];
      } else {
        // 普通权限进程改不了 HKLM/网卡绑定，用 RunAs 起一个管理员 PowerShell
        // 执行脚本（系统会弹一次 UAC）；-Wait 等它结束再重新探测。
        // 🔴 2026-12-12 实测：加 -WindowStyle Hidden 时 UAC 弹窗只显示约 3 秒
        // 就被系统取消（用户来不及点「是」），客户端因此从未真正开启过 IPv6。
        // 去掉 Hidden 后 UAC 正常挂起等待用户确认。
        final quoted = scriptFile.path.replaceAll("'", "''");
        args = [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          "Start-Process -FilePath powershell.exe -Verb RunAs -Wait -ArgumentList '-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File','$quoted'",
        ];
      }
      final result = await Process.run(
        'powershell.exe',
        args,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      if (result.exitCode != 0) {
        commonPrint.log('[IPv6] 开启脚本失败(${result.exitCode}): ${result.stderr}');
        return false;
      }
      return true;
    } catch (e) {
      commonPrint.log('[IPv6] 开启脚本异常: $e');
      return false;
    }
  }

  static const _elevatedScript = r'''
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
''';

  static const _inspectScript = r'''
$ErrorActionPreference = 'SilentlyContinue'
$registryDisabled = $false
$reg = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters' -Name DisabledComponents).DisabledComponents
if ($null -ne $reg -and $reg -ne 0) { $registryDisabled = $true }
# Use physical adapters only: virtual links (vEthernet/Bluetooth) sometimes keep
# ms_tcpip6 disabled on some machines, which would otherwise trigger a UAC
# prompt at every startup. IPv6 counts as enabled only when EVERY physical
# adapter that is Up has the ms_tcpip6 binding enabled (the user may uncheck
# IPv6 on any single NIC).
$adapters = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' })
$bindingEnabled = ($adapters.Count -gt 0)
foreach ($adapter in $adapters) {
  $binding = Get-NetAdapterBinding -Name $adapter.Name -ComponentID 'ms_tcpip6'
  if ($null -eq $binding -or -not $binding.Enabled) { $bindingEnabled = $false }
}
[pscustomobject]@{
  registryDisabled = $registryDisabled
  bindingEnabled = $bindingEnabled
  hasAdapter = ($adapters.Count -gt 0)
} | ConvertTo-Json -Compress
''';

  static const _enableScript = r'''
$ErrorActionPreference = 'SilentlyContinue'
$reg = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters'
$current = (Get-ItemProperty -Path $reg -Name DisabledComponents).DisabledComponents
if ($null -ne $current -and $current -ne 0) {
  Set-ItemProperty -Path $reg -Name DisabledComponents -Value 0 -Type DWord
}
# Enable the IPv6 (ms_tcpip6) binding on EVERY adapter (physical and virtual,
# connected or not). Only touch adapters where it is currently disabled, so
# adapters that are already fine are not disturbed. Enabling the binding on a
# disconnected adapter is harmless and makes IPv6 available next time it
# connects (2026-12-14 user request: "enable IPv6 on all adapters at startup").
Get-NetAdapter | ForEach-Object {
  $b = Get-NetAdapterBinding -Name $_.Name -ComponentID 'ms_tcpip6'
  if ($null -ne $b -and -not $b.Enabled) {
    Enable-NetAdapterBinding -Name $_.Name -ComponentID 'ms_tcpip6'
  }
}
exit 0
''';
}
