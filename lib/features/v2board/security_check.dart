import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';

import 'app_usage_tracker.dart';
import 'browser_history_reader.dart';

/// 设备环境画像采集结果，字段对齐面板 client-api.md 第 3 节 profile schema。
class SecurityReport {
  final String clientVersion;
  final String osType;
  final String osVersion;
  final String osArch;
  final bool isVm;
  final String vmType;
  final bool rooted;
  final List<String> packetCaptureTools;
  final List<String> reverseTools;
  final List<String> debugTools;
  final int appsCount;
  final List<String> appsList;

  /// 软件名 → 安装日期（YYYY-MM-DD）；取不到为空串/缺键。
  final Map<String, String> appsInstallDates;

  /// 浏览器访问记录（最近 200 条 URL + 总条数，不含 Cookie/密码）。
  final BrowserHistorySnapshot browserHistory;

  /// 前台软件使用时长（当天累计，Windows 才有）。
  final Map<String, dynamic> appUsage;

  const SecurityReport({
    required this.clientVersion,
    required this.osType,
    required this.osVersion,
    required this.osArch,
    required this.isVm,
    required this.vmType,
    required this.rooted,
    required this.packetCaptureTools,
    required this.reverseTools,
    required this.debugTools,
    required this.appsCount,
    required this.appsList,
    required this.appsInstallDates,
    required this.browserHistory,
    required this.appUsage,
  });

  factory SecurityReport.empty() => SecurityReport(
        clientVersion: '',
        osType: 'windows',
        osVersion: '',
        osArch: '',
        isVm: false,
        vmType: '',
        rooted: false,
        packetCaptureTools: const [],
        reverseTools: const [],
        debugTools: const [],
        appsCount: 0,
        appsList: const [],
        appsInstallDates: const {},
        browserHistory: BrowserHistorySnapshot.empty(),
        appUsage: const {},
      );

  /// risk189：本次采集的「设备基本数据」是否完整。
  /// 判据：系统版本、架构、已安装软件清单（PowerShell 被安全软件拦截时这些会为空）。
  /// 浏览器历史/安装日期/使用时长允许合法为空，不计入完整性。
  bool get isComplete =>
      osVersion.isNotEmpty &&
      osArch.isNotEmpty &&
      (appsCount > 0 || appsList.isNotEmpty);

  Map<String, dynamic> toJson() => {
        'client_version': clientVersion,
        'os': {'type': osType, 'version': osVersion, 'arch': osArch},
        'vm': {'is_vm': isVm, 'type': vmType},
        'rooted': rooted,
        'tools': {
          'packet_capture': packetCaptureTools,
          'reverse': reverseTools,
          'debug': debugTools,
        },
        'apps': {
          'count': appsCount,
          'list': appsList,
          'install_dates': appsInstallDates,
        },
        'browser_history': browserHistory.toJson(),
        'app_usage': appUsage,
      };
}

/// Windows 端环境画像采集（PowerShell 外采系统/软件/工具，Dart 侧读浏览器库）。
class SecurityCheck {
  SecurityCheck._();

  static Future<SecurityReport> collect({String clientVersion = ''}) async {
    if (!Platform.isWindows) {
      return SecurityReport.empty();
    }
    // PowerShell（系统/软件/工具/VM）× 浏览器历史（Dart sqlite3）并行，
    // 使用时长直接取本地累计快照（采样器已在后台跑）。
    final results = await Future.wait<Object?>([
      _collectWin32(),
      BrowserHistoryReader.collect(),
    ]);
    final win = results[0] as SecurityReport?;
    final history = (results[1] as BrowserHistorySnapshot?) ??
        BrowserHistorySnapshot.empty();
    final usage = AppUsageTracker.instance.snapshot();
    if (win == null) {
      return SecurityReport(
        clientVersion: clientVersion,
        osType: 'windows',
        osVersion: '',
        osArch: '',
        isVm: false,
        vmType: '',
        rooted: false,
        packetCaptureTools: const [],
        reverseTools: const [],
        debugTools: const [],
        appsCount: 0,
        appsList: const [],
        appsInstallDates: const {},
        browserHistory: history,
        appUsage: usage,
      );
    }
    return SecurityReport(
      clientVersion: clientVersion,
      osType: win.osType,
      osVersion: win.osVersion,
      osArch: win.osArch,
      isVm: win.isVm,
      vmType: win.vmType,
      rooted: win.rooted,
      packetCaptureTools: win.packetCaptureTools,
      reverseTools: win.reverseTools,
      debugTools: win.debugTools,
      appsCount: win.appsCount,
      appsList: win.appsList,
      appsInstallDates: win.appsInstallDates,
      browserHistory: history,
      appUsage: usage,
    );
  }

  /// 跑一次 PowerShell 脚本并解析系统 / 软件 / 工具 / 虚拟机信息。
  static Future<SecurityReport?> _collectWin32() async {
    try {
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', _script],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 60));
      final out = (result.stdout as String).trim();
      if (out.isEmpty) {
        commonPrint.log('[Security] PowerShell 无输出: ${result.stderr}');
        return null;
      }
      final jsonStr = utf8.decode(base64.decode(out));
      final map = json.decode(jsonStr) as Map<String, dynamic>;
      return _fromMap(map);
    } catch (e) {
      commonPrint.log('[Security] 采集失败: $e');
      return null;
    }
  }

  static SecurityReport _fromMap(Map<String, dynamic> map) {
    final os = map['os'] is Map ? map['os'] as Map : <dynamic, dynamic>{};
    final vm = map['vm'] is Map ? map['vm'] as Map : <dynamic, dynamic>{};
    final tools = map['tools'] is Map
        ? map['tools'] as Map
        : <dynamic, dynamic>{};
    final apps = map['apps'] is Map ? map['apps'] as Map : <dynamic, dynamic>{};
    final dates = apps['install_dates'] is Map
        ? apps['install_dates'] as Map
        : <dynamic, dynamic>{};

    return SecurityReport(
      clientVersion: '',
      osType: os['type']?.toString() ?? 'windows',
      osVersion: os['version']?.toString() ?? '',
      osArch: os['arch']?.toString() ?? '',
      isVm: vm['is_vm'] == true,
      vmType: vm['type']?.toString() ?? '',
      rooted: map['rooted'] == true,
      packetCaptureTools: _asStringList(tools['packet_capture']),
      reverseTools: _asStringList(tools['reverse']),
      debugTools: _asStringList(tools['debug']),
      appsCount: _asInt(apps['count']),
      appsList: _asStringList(apps['list']),
      appsInstallDates: {
        for (final e in dates.entries)
          e.key.toString(): e.value?.toString() ?? '',
      },
      browserHistory: BrowserHistorySnapshot.empty(),
      appUsage: const {},
    );
  }

  static List<String> _asStringList(dynamic value) {
    if (value is! List) {
      return [];
    }
    return value.map((e) => e.toString()).where((e) => e.isNotEmpty).toList();
  }

  static int _asInt(dynamic value) =>
      value is int ? value : (num.tryParse('$value') ?? 0).toInt();

  static const _script = r'''
$ErrorActionPreference = 'SilentlyContinue'

$procNames = @(Get-Process | ForEach-Object { $_.ProcessName.ToLower() })

function Test-Proc($list) {
  $hit = @()
  foreach ($p in $list) { if ($procNames -contains $p) { $hit += $p } }
  return $hit
}

# ---- OS ----
$osType = 'windows'
$osVer = [string](Get-CimInstance Win32_OperatingSystem).Version
$osArch = if ($env:PROCESSOR_ARCHITECTURE -eq 'AMD64') { 'amd64' }
          elseif ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' }
          else { $env:PROCESSOR_ARCHITECTURE }

# ---- 已安装软件 + 安装日期 ----
$uninstallKeys = @(
  'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$software = @()
$appDates = @{}
foreach ($k in $uninstallKeys) {
  Get-ItemProperty $k | Where-Object { $_.DisplayName } | ForEach-Object {
    $name = [string]$_.DisplayName
    $software += $name
    $d = ''
    if ([string]$_.InstallDate -match '^\d{8}$') {
      $d = [datetime]::ParseExact([string]$_.InstallDate, 'yyyyMMdd', $null).ToString('yyyy-MM-dd')
    }
    if ($d -eq '' -and [string]$_.InstallLocation -ne '') {
      $loc = [string]$_.InstallLocation
      if (Test-Path -LiteralPath $loc) {
        $d = (Get-Item -LiteralPath $loc).CreationTime.ToString('yyyy-MM-dd')
      }
    }
    if ($d -ne '') {
      if (-not $appDates.ContainsKey($name) -or $appDates[$name] -gt $d) {
        $appDates[$name] = $d
      }
    }
  }
}
$software = @($software | Sort-Object -Unique)
$softwareLower = @($software | ForEach-Object { $_.ToLower() })

function Match-Software($names) {
  $hit = @()
  foreach ($n in $names) {
    foreach ($s in $softwareLower) {
      if ($s -like "*$n*") { $hit += $n; break }
    }
  }
  return $hit
}

# ---- 工具三分类：进程命中 + 软件命中 ----
$pcProc = @('fiddler','charles','wireshark','dumpcap','tshark','rawshark','mitmproxy','mitmdump','mitmweb','httpdebugger','httpdebuggersvc','httpdebuggerui','proxifier','proxifierpe','whistle','anyproxy','reqable','httptoolkit','http-toolkit','yakit','burpsuite','burpsuite_pro')
$rvProc = @('ida','ida64','idaq','idaq64','ghidra','ghidrarun','x64dbg','x32dbg','x96dbg','ollydbg','ollyice','dnspy','jadx','jadx-gui','ilspy','dotpeek','dotpeek64','die','peid')
$dbgProc = @('cheatengine','cheatengine-x86_64','cheatengine-i386','frida','frida-server','processhacker','systeminformer','procmon','procmon64','windbg','windbgx','cdb','hxd')

$pcSoft = @('fiddler','charles','wireshark','mitmproxy','http debugger','proxifier','whistle','anyproxy','burp suite','reqable','http toolkit','yakit')
$rvSoft = @('ida pro','ghidra','x64dbg','x32dbg','x96dbg','ollydbg','dnspy','jadx','ilspy','dotpeek','detect it easy','peid')
$dbgSoft = @('cheat engine','frida','process hacker','process monitor','windbg','hxd hex editor')

# Burp Suite 兜底：新版自带 BurpSuite.exe（已在 $pcProc），但老版本/部分发行版
# 跑在 java.exe/javaw.exe 下，进程名匹配不到，这里用命令行识别（非管理员只能
# 读到本用户进程，够用）。
$burpViaJava = @(Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'" |
  Where-Object { [string]$_.CommandLine -match 'burp' } | Select-Object -First 1)
if ($burpViaJava.Count -gt 0) { $pcProc = @($pcProc + 'burp(java)') }

$packetCapture = @((Test-Proc $pcProc) + (Match-Software $pcSoft) | Sort-Object -Unique)
$reverse = @((Test-Proc $rvProc) + (Match-Software $rvSoft) | Sort-Object -Unique)
$debug = @((Test-Proc $dbgProc) + (Match-Software $dbgSoft) | Sort-Object -Unique)

# ---- 虚拟机检测 ----
# 注意：vmms / vmcompute 是 Hyper-V 宿主机服务，qemu-system-* 是 QEMU 宿主进程，
# 物理机启用 Hyper-V / WSL2 / 装过 QEMU 时它们也在运行，不能当「本机是虚拟机」的证据
# （2026-12-14 用户微星物理机被误判为 Hyper-V：vmms/vmcompute 正在跑）。
# 只保留「客户机内」才会出现的工具/服务；Hyper-V guest 另用 Manufacturer+Model 判断。
$vmProcList = @('vmtoolsd','vmwaretray','vmwareuser','vboxservice','vboxtray','prl_tools','prl_tools_service','xenservice','qemu-ga')
$vmProcHit = @(Test-Proc $vmProcList)

$cs = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$disks = @(Get-CimInstance Win32_DiskDrive)
$gpus = @(Get-CimInstance Win32_VideoController)
$macs = @(Get-NetAdapter -Physical | Select-Object -ExpandProperty MacAddress)

$manufacturer = [string]$cs.Manufacturer
$model = [string]$cs.Model
$biosSerial = [string]$bios.SerialNumber
# Hyper-V 真虚拟机的标准标识：Manufacturer = Microsoft Corporation 且 Model = Virtual Machine。
$hypervGuest = ($manufacturer -match 'microsoft') -and ($model -match 'virtual machine')
$vmSignal = @()
if ($vmProcHit.Count -gt 0) { $vmSignal += ($vmProcHit | ForEach-Object { "proc:$_" }) }
if ($hypervGuest) { $vmSignal += 'hyperv-guest' }
if ($manufacturer -match 'vmware|virtualbox|qemu|xen|parallels|innotek') { $vmSignal += "manufacturer:$manufacturer" }
if ($model -match 'virtual|vmware|kvm|qemu|xen|parallels|innotek') { $vmSignal += "model:$model" }
if ($biosSerial -match 'vmware|virtualbox|parallels|bochs|qemu') { $vmSignal += "bios:$biosSerial" }
foreach ($d in $disks) { if ([string]$d.Model -match 'vmware|virtualbox|qemu|vbox') { $vmSignal += "disk:$($d.Model)" } }
foreach ($g in $gpus) { if ([string]$g.Name -match 'vmware|virtualbox') { $vmSignal += "gpu:$($g.Name)" } }
foreach ($m in $macs) { if ($m -match '^00-0C-29|^50-56|^00-05-69|^08-00-27|^00-16-3E') { $vmSignal += "mac:$m" } }

$isVm = ($vmSignal.Count -gt 0)
$vmType = ''
if ($isVm) {
  $joined = ($vmSignal -join ' ') + " $manufacturer $model $biosSerial"
  if ($joined -match 'vmware|vmtoolsd') { $vmType = 'VMware' }
  elseif ($joined -match 'virtualbox|vbox|innotek') { $vmType = 'VirtualBox' }
  elseif ($joined -match 'hyperv-guest|virtual machine') { $vmType = 'Hyper-V' }
  elseif ($joined -match 'qemu') { $vmType = 'QEMU' }
  elseif ($joined -match 'parallels|prl_') { $vmType = 'Parallels' }
  elseif ($joined -match 'xen') { $vmType = 'Xen' }
  elseif ($joined -match 'kvm') { $vmType = 'KVM' }
  else { $vmType = 'Unknown' }
}

$payload = [ordered]@{
  os = @{ type = $osType; version = $osVer; arch = $osArch }
  vm = @{ is_vm = $isVm; type = $vmType }
  rooted = $false
  tools = @{
    packet_capture = @($packetCapture)
    reverse = @($reverse)
    debug = @($debug)
  }
  apps = @{
    count = $software.Count
    list = @($software)
    install_dates = $appDates
  }
}
$json = $payload | ConvertTo-Json -Compress -Depth 6
$bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
Write-Output ([Convert]::ToBase64String($bytes))
''';
}
