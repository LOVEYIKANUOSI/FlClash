import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/common.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:yaml/yaml.dart';

import 'app_config.dart';
import 'auth_store.dart';
import 'subscribe_cipher.dart';

/// 客户端专属节点（面板勾选 `client_only` 的节点）的**内存**缓存。
///
/// 2026-12-05 用户要求：
/// - 专属订阅不再作为独立「配置」显示（不创建 Dawn profile、不落盘）；
/// - 专属节点只在代理页面里出现，与普通节点共用同一套策略组；
/// - 专属订阅正文（含节点凭据）只经加密通道下发、解密后留在内存。
///
/// 实现方式：登录/刷新订阅时用 2 分钟有效的签名 URL 单独拉一次专属订阅
/// （`enc=1`，AES-256-GCM），解出节点列表后只保存在本单例；真正生成内核
/// 配置时（`setup.dart::getProfile`）再把节点注入 rawConfig 的 `proxies`
/// 和策略组 `proxies` 列表 —— 注入只发生在内存里，不会写回 profile 文件。
class ExclusiveNodesStore {
  ExclusiveNodesStore._();

  static final ExclusiveNodesStore instance = ExclusiveNodesStore._();

  List<Map<String, dynamic>> _nodes = const <Map<String, dynamic>>[];
  DateTime? _fetchedAt;
  bool _refreshing = false;

  /// 当前缓存里的专属节点（已解析成 mihomo proxy 定义）。
  List<Map<String, dynamic>> get nodes => _nodes;

  bool get hasNodes => _nodes.isNotEmpty;

  DateTime? get fetchedAt => _fetchedAt;

  void clear() {
    _nodes = const <Map<String, dynamic>>[];
    _fetchedAt = null;
  }

  /// 仅测试用：直接设置缓存节点，避免测试里发真实网络请求。
  @visibleForTesting
  void debugSetNodes(List<Map<String, dynamic>> nodes) {
    _nodes = List<Map<String, dynamic>>.unmodifiable(nodes);
    _fetchedAt = DateTime.now();
  }

  /// 仅测试用：解析订阅 YAML，返回过滤后的节点。
  @visibleForTesting
  List<Map<String, dynamic>> debugParse(String yaml) =>
      _parseSubscribeYaml(yaml)?.nodes ?? const <Map<String, dynamic>>[];

  /// 用签名 URL 拉取专属订阅并解析出节点；成功返回 true。
  ///
  /// 不写任何文件、不创建 profile：正文解密后只在内存里转成 Map。
  Future<bool> refresh(String signedUrl) async {
    if (signedUrl.isEmpty || _refreshing) {
      return false;
    }
    _refreshing = true;
    try {
      final store = AuthStore();
      await store.init();
      final token = store.token;
      final dio = Dio(
        BaseOptions(
          responseType: ResponseType.bytes,
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 20),
          validateStatus: (status) => status != null,
          headers: {
            'User-Agent': browserUa,
            if (token != null && token.isNotEmpty)
              AppConfig.subscribeTokenHeader: token,
          },
        ),
      );
      final response = await dio.get<List<int>>(signedUrl);
      final data = response.data;
      if (response.statusCode != 200 || data == null || data.isEmpty) {
        commonPrint.log(
          '[V2Board] 专属节点拉取失败: status=${response.statusCode}',
        );
        return false;
      }
      final bytes = Uint8List.fromList(data);
      String? text;
      if (SubscribeCipher.looksEncrypted(bytes)) {
        final deviceId =
            Uri.tryParse(signedUrl)?.queryParameters['device_id'] ?? '';
        final clear = SubscribeCipher.instance.decode(bytes, deviceId);
        if (clear == null) {
          commonPrint.log('[V2Board] 专属节点解密失败（device_id 不匹配？）');
          return false;
        }
        text = utf8.decode(clear, allowMalformed: true);
      } else {
        text = utf8.decode(bytes, allowMalformed: true);
      }
      final parsed = _parseSubscribeYaml(text);
      if (parsed == null) {
        return false;
      }
      _nodes = parsed.nodes;
      _fetchedAt = DateTime.now();
      commonPrint.log('[V2Board] 专属节点已缓存: ${_nodes.length} 个');
      return true;
    } catch (e) {
      commonPrint.log('[V2Board] 专属节点拉取异常: ${sanitizeV2BoardLog(e)}');
      return false;
    } finally {
      _refreshing = false;
    }
  }

  /// 把缓存的专属节点注入到一份 mihomo 配置（内存对象）里。
  ///
  /// - 节点追加到 `proxies`（重名时加「(专属)」后缀避免覆盖用户节点）；
  /// - 节点名追加到所有策略组（select / url-test / fallback / load-balance / relay）
  ///   的 `proxies` 列表 —— 这样代理页面里它们与普通节点在同一套组里。
  void injectInto(Map<String, dynamic> rawConfig) {
    if (_nodes.isEmpty) {
      return;
    }
    final proxies = rawConfig['proxies'];
    if (proxies is! List) {
      return;
    }
    final existingNames = <String>{
      for (final proxy in proxies)
        if (proxy is Map && proxy['name'] is String) proxy['name'] as String,
    };
    final injected = <Map<String, dynamic>>[];
    for (final node in _nodes) {
      final rawName = node['name'];
      if (rawName is! String || rawName.isEmpty) {
        continue;
      }
      var name = rawName;
      if (existingNames.contains(name)) {
        name = '$rawName (专属)';
        if (existingNames.contains(name)) {
          continue;
        }
      }
      existingNames.add(name);
      final copy = <String, dynamic>{...node};
      copy['name'] = name;
      injected.add(copy);
    }
    if (injected.isEmpty) {
      return;
    }
    // 用新列表整体替换，避免原列表是 List<Map<String,String>> 之类具体类型时
    // addAll 类型不匹配（YAML 解析出来的通常是 List<dynamic>，但测试/自定义
    // profile 里可能是强类型列表）。
    rawConfig['proxies'] = <dynamic>[...proxies, ...injected];
    final names = injected.map((node) => node['name']).toList();
    final groups = rawConfig['proxy-groups'];
    if (groups is List) {
      const groupTypes = {
        'select',
        'url-test',
        'fallback',
        'load-balance',
        'relay',
      };
      for (final group in groups) {
        if (group is! Map) {
          continue;
        }
        final type = (group['type'] ?? '').toString().toLowerCase();
        if (!groupTypes.contains(type)) {
          continue;
        }
        final list = group['proxies'];
        if (list is List) {
          group['proxies'] = <dynamic>[...list, ...names];
        }
      }
    }
  }

  /// 解析订阅 YAML，取出 `proxies`。
  _ParsedNodes? _parseSubscribeYaml(String text) {
    if (text.trim().isEmpty) {
      return null;
    }
    try {
      final dynamic yaml = loadYaml(text);
      if (yaml is! YamlMap) {
        return null;
      }
      final proxies = yaml['proxies'];
      if (proxies is! YamlList) {
        // 允许空订阅（当前没有任何专属节点）
        return const _ParsedNodes(nodes: <Map<String, dynamic>>[]);
      }
      final nodes = <Map<String, dynamic>>[];
      for (final proxy in proxies) {
        final plain = _toPlain(proxy);
        if (plain is Map<String, dynamic> && plain['name'] is String) {
          final name = plain['name'] as String;
          // 服务端可能会在订阅里塞「剩余流量：/套餐到期：」这类信息节点
          // （复制自真实节点的配置），它们不是可用节点，注入代理页只会误导。
          if (_infoNodePrefixes.any(name.startsWith)) {
            continue;
          }
          nodes.add(plain);
        }
      }
      return _ParsedNodes(nodes: nodes);
    } catch (e) {
      commonPrint.log('[V2Board] 专属订阅解析失败: ${sanitizeV2BoardLog(e)}');
      return null;
    }
  }

  /// YamlMap / YamlList → 原生 Map / List（注入后要交给 compute isolate）。
  static Object? _toPlain(Object? value) {
    if (value is YamlMap) {
      final map = <String, dynamic>{};
      value.forEach((key, item) {
        map[key.toString()] = _toPlain(item);
      });
      return map;
    }
    if (value is YamlList) {
      return value.map(_toPlain).toList();
    }
    if (value is Map) {
      final map = <String, dynamic>{};
      value.forEach((key, item) {
        map[key.toString()] = _toPlain(item);
      });
      return map;
    }
    if (value is List) {
      return value.map(_toPlain).toList();
    }
    return value;
  }
}

class _ParsedNodes {
  final List<Map<String, dynamic>> nodes;

  const _ParsedNodes({required this.nodes});
}

/// 服务端「订阅信息」伪节点的名字前缀（不是真节点，注入时必须跳过）。
const _infoNodePrefixes = <String>[
  '剩余流量：',
  '套餐到期：',
  '距离下次重置剩余：',
];
