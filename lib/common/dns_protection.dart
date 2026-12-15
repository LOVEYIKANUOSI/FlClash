import 'package:fl_clash/enum/enum.dart';

/// 是否启用「系统 DNS 接管」。默认关闭，需 `--dart-define=SYSTEM_DNS_TAKEOVER=true`。
///
/// 与 `SystemDnsProtection.takeoverEnabled` 必须保持一致（同一编译期常量，
/// 放在这里是因为 `dns_protection.dart` 不能反向依赖 `features/network/`）。
const bool systemDnsTakeoverEnabled = bool.fromEnvironment(
  'SYSTEM_DNS_TAKEOVER',
  defaultValue: false,
);

/// 防 DNS 泄露的默认 DNS 配置（2026-11-24 第二版：默认远程解析，国内例外）。
///
/// 背景：dnsleaktest 检测的是「谁替你解析了域名」。V2rayN 的 sing-box 配置里
/// 远程 DoH `detour: proxy` 是唯一默认解析通道，查询从节点侧发出，所以列表里
/// 只有节点所在地的解析器。而第一版把国内 DoH 放在兜底 `nameserver`、远程 DoH
/// 放 `fallback` —— mihomo 对每个域名**并发**查询两边，国内 DoH 虽然只是「陪跑」
/// （结果不被采用），但它确实替你查询了权威服务器，dnsleaktest 就会列出腾讯/阿里
/// （中国）的解析器，表现为泄露（2026-11-24 实测如此）。
///
/// 现在与 V2rayN 对齐（默认远程、国内例外）：
/// - 兜底 `nameserver` = 远程 DoH，绑定 profile 的默认代理组（`#组名` 后缀），
///   查询从节点侧发出，本地网络与国内 DoH 都不参与国外域名解析；
/// - `nameserver-policy` 把 `geosite:cn` 域名交给国内 DoH 直连解析，
///   保证国内域名解析结果与直连访问路径一致；
/// - 节点服务器域名用国内公共 DNS 引导（`proxy-server-nameserver`）。
///
/// 兜底组名来自 task.dart 的 `resolveDnsDetour`：profile 的 MATCH 规则目标
/// （内核 `getProfileBase` 会单独返回 `match-rules`，Dart 侧拿得到）。
/// 拿不到可用组名时退回 `respect-rules: true`，让远程 DoH 的查询
/// 遵循路由规则，命中兜底 MATCH 后同样经代理发出。
const _cnDohServers = <String>[
  'https://223.5.5.5/dns-query',
  'https://1.12.12.12/dns-query',
  'https://120.53.53.53/dns-query',
];

/// 远程 DoH 用 IP 直连形式：证书自带 IP SAN，无需 default-nameserver 引导；
/// 绑定代理组后连接从节点侧发起，直连被墙也无所谓。
const _remoteDohServers = <String>[
  'https://1.1.1.1/dns-query',
  'https://8.8.8.8/dns-query',
];

const _bootstrapServers = <String>['223.5.5.5', '119.29.29.29'];

/// 内置出站不能做 DNS detour：DIRECT/REJECT 没有隧道语义（DIRECT 会让远程
/// DoH 直连被墙、直接断解析）；GLOBAL 的当前选择不受控。`#`/`&` 是 mihomo
/// server URL 的语法字符，组名里出现会解析错乱。
const _reservedDetourOutbounds = <String>{
  'DIRECT',
  'REJECT',
  'REJECT-DROP',
  'PASS',
  'COMPATIBLE',
  'GLOBAL',
};

/// 校验可作为 DNS 出站（DoH `#` 后缀）的代理/组名；不可用返回 null。
String? sanitizeDnsDetour(String? name) {
  final value = name?.trim();
  if (value == null || value.isEmpty) {
    return null;
  }
  if (value.contains('#') || value.contains('&')) {
    return null;
  }
  if (_reservedDetourOutbounds.contains(value.toUpperCase())) {
    return null;
  }
  return value;
}

/// 这些键被用户显式覆盖时，说明用户自己接管了 DNS 行为，不再注入默认值。
const _protectionKeys = <DnsOverrideKey>{
  DnsOverrideKey.nameserver,
  DnsOverrideKey.fallback,
  DnsOverrideKey.nameserverPolicy,
};

/// DNS 查询是否已经加密：`https://`(DoH)、`tls://`(DoT)、`quic://`/`h3://`(DoQ)。
bool isEncryptedDnsServer(Object? server) {
  if (server is! String) {
    return false;
  }
  final value = server.trim().toLowerCase();
  return value.startsWith('https://') ||
      value.startsWith('tls://') ||
      value.startsWith('quic://') ||
      value.startsWith('h3://');
}

/// 给 DNS 段注入防泄露默认值；返回新 Map，不修改入参。
///
/// 以下情况直接原样返回（尊重用户与机场配置）：
/// - 全局关闭了该保护；
/// - 用户显式覆盖了 `nameserver`/`fallback`/`nameserver-policy`；
/// - profile 已经提供**加密** DNS（DoH/DoT/DoQ）。
///
/// 只有明文 DNS（`223.5.5.5`、`system://` 等）或空配置才会被替换。
Map<String, dynamic> applyDnsLeakProtection({
  required Map<String, dynamic> dns,
  required Set<DnsOverrideKey> overriddenKeys,
  bool enabled = true,
  String? dnsDetour,
}) {
  if (!enabled) {
    return dns;
  }
  if (_protectionKeys.any(overriddenKeys.contains)) {
    return dns;
  }
  final existingNameserver = dns['nameserver'];
  if (existingNameserver is List &&
      existingNameserver.any(isEncryptedDnsServer)) {
    return dns;
  }
  final detour = sanitizeDnsDetour(dnsDetour);
  final result = Map<String, dynamic>.from(dns);
  // 旧版 fallback 机制（profile 自带或第一版注入残留）会把明文/直连服务器
  // 拉回并发查询链（mihomo 对 nameserver+fallback 同时发起），泄露正是
  // 这么发生的 —— 必须显式清掉，不能只覆盖 nameserver。
  result.remove('fallback');
  result.remove('fallback-filter');
  result['enable'] = true;
  result['enhanced-mode'] = 'fake-ip';
  // 只有启用「系统 DNS 接管」时才让内核对 loopback 53 监听（系统 DNS 指向
  // 127.0.0.1 后，浏览器预取等不走代理的查询才会进入内核）；接管默认关闭
  // （2026-11-24 强杀断网事故），此时不占 53 端口，避免和别的软件抢端口。
  if (systemDnsTakeoverEnabled) {
    // 不用 0.0.0.0 是因为本机 UDP 53 常被 Windows ICS 占用；loopback 仍可绑。
    result['listen'] = '127.0.0.1:53';
  }
  result['default-nameserver'] = _bootstrapServers;
  // 兜底默认：所有未被 policy 命中的域名（含国外小众站）都经远程 DoH 解析，
  // 且查询绑定代理组从节点侧发出 —— dnsleaktest 只会看到节点所在地的解析器。
  result['nameserver'] = [
    for (final server in _remoteDohServers)
      detour == null ? server : '$server#$detour',
  ];
  // 国内域名例外：国内 DoH 直连解析，结果与直连访问路径一致。
  result['nameserver-policy'] = {
    'geosite:cn': _cnDohServers,
    'geosite:private': _cnDohServers,
  };
  if (detour == null) {
    // 拿不到可用代理组时的退路：查询遵循路由规则，远程 DoH 的 IP
    // 命中兜底 MATCH 规则后同样经代理发出。
    result['respect-rules'] = true;
  } else {
    // 显式绑定组后查询出站已确定，清掉 profile 自带的 respect-rules，
    // 避免两套路由机制叠加。
    result.remove('respect-rules');
  }
  result['proxy-server-nameserver'] = _bootstrapServers;
  return result;
}
