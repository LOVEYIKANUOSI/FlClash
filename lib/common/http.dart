import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class FlClashHttpOverrides extends HttpOverrides {
  final ProviderContainer _container;

  FlClashHttpOverrides(this._container);

  static const _coreRootsAsset =
      'core/Clash.Meta/component/ca/ca-certificates.crt';

  /// The bundle the core embeds; only release CI fills it.
  static Future<void> trustCoreRoots() async {
    try {
      final data = await rootBundle.load(_coreRootsAsset);
      if (data.lengthInBytes == 0) return;
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
    } catch (e) {
      commonPrint.log(
        'trustCoreRoots error ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  static String findProxyFor(ProviderContainer container, Uri url) {
    return findProxyForReader(container.read, url);
  }

  /// 必须直连、绝不能走内核代理的域名（面板 API / 域名池 / 更新清单）。
  ///
  /// 2026-12-09 事故：面板请求经 `PROXY localhost:mixedPort` 走用户的代理节点，
  /// 节点切换/故障时 mihomo 返回 502/空响应 → 客户端判定「登录失败」→ 掉登录；
  /// 更糟的是此时连不上面板，无法自愈（自噬死锁）。
  static final Set<String> _directHosts = <String>{};

  /// 同步直连域名集合（由 [AuthStore] 在面板地址/域名池变化时调用）。
  static void setDirectHosts(Iterable<String?> hosts) {
    _directHosts
      ..clear()
      ..addAll(
        hosts
            .whereType<String>()
            .map((host) => host.trim().toLowerCase())
            .where((host) => host.isNotEmpty),
      );
  }

  /// 当前直连域名（只读，供测试/诊断）。
  static Set<String> get directHosts => Set.unmodifiable(_directHosts);

  /// host 命中直连集合（含子域匹配）。
  static bool isDirectHost(String host) {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty) {
      return false;
    }
    if (_directHosts.contains(normalized)) {
      return true;
    }
    for (final direct in _directHosts) {
      if (normalized.endsWith('.$direct')) {
        return true;
      }
    }
    return false;
  }

  static String findProxyForReader(ProviderReader read, Uri url) {
    if ([localhost].contains(url.host) || isDirectHost(url.host)) {
      return 'DIRECT';
    }
    final isStart = read(isStartProvider);
    final suspend = read(suspendProvider);
    if (!isStart || suspend) return 'DIRECT';
    final mixedPort = read(
      patchClashConfigProvider.select((state) => state.mixedPort),
    );
    final authentication = read(
      networkSettingProvider.select((state) => state.authentication),
    );
    final credentials = authentication.credentials;
    final userInfo = credentials.isNotEmpty ? '${credentials.first}@' : '';
    return 'PROXY ${userInfo}localhost:$mixedPort';
  }

  static bool allowBadCertificate(
    ProviderContainer container,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    return allowBadCertificateForReader(
      container.read,
      certificate,
      host,
      port,
    );
  }

  static bool allowBadCertificateForReader(
    ProviderReader read,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    final checkCertificate = read(
      appSettingProvider.select((state) => state.checkCertificate),
    );
    commonPrint.log(
      'untrusted certificate for $host:$port issued by ${certificate.issuer}, '
      'check: $checkCertificate',
      logLevel: LogLevel.warning,
    );
    return !checkCertificate;
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.badCertificateCallback = (certificate, host, port) =>
        allowBadCertificate(_container, certificate, host, port);
    client.findProxy = (url) => findProxyFor(_container, url);
    return client;
  }
}
