import 'package:fl_clash/features/v2board/exclusive_nodes.dart';
import 'package:flutter_test/flutter_test.dart';

/// 专属节点内存注入的行为约定（2026-12-05）：
/// - 专属订阅里的「剩余流量/套餐到期」伪节点必须被过滤；
/// - 注入时节点进 proxies，并追加到所有策略组；
/// - 与普通订阅重名时加「(专属)」后缀，绝不覆盖已有节点。
void main() {
  final store = ExclusiveNodesStore.instance;

  setUp(store.clear);
  tearDown(store.clear);

  group('解析专属订阅', () {
    test('过滤信息节点，只保留真实节点', () {
      const yaml = '''
proxies:
  - { name: '剩余流量：无限', type: mieru, server: a.example.com, port: 20000, transport: TCP, username: u, password: p }
  - { name: 套餐到期：长期有效, type: mieru, server: a.example.com, port: 20000, transport: TCP, username: u, password: p }
  - { name: 新加坡高质量（新协议）, type: mieru, server: b.example.com, port: 20000, transport: TCP, username: u, password: p }
proxy-groups:
  - { name: gettakeoff, type: select, proxies: [自动选择] }
''';
      final nodes = store.debugParse(yaml);
      expect(nodes, hasLength(1));
      expect(nodes.first['name'], '新加坡高质量（新协议）');
      expect(nodes.first['type'], 'mieru');
      expect(nodes.first['server'], 'b.example.com');
    });

    test('空订阅返回空列表', () {
      final nodes = store.debugParse('proxies: []\n');
      expect(nodes, isEmpty);
    });
  });

  group('注入配置', () {
    test('节点进入 proxies 与所有策略组', () {
      store.debugSetNodes([
        {
          'name': '专属节点A',
          'type': 'mieru',
          'server': 'a.example.com',
          'port': 20000,
          'transport': 'TCP',
          'username': 'u',
          'password': 'p',
        },
      ]);
      final rawConfig = <String, dynamic>{
        'proxies': [
          {'name': '普通节点1', 'type': 'vless', 'server': 'c.example.com'},
        ],
        'proxy-groups': [
          {
            'name': 'gettakeoff',
            'type': 'select',
            'proxies': ['自动选择', '普通节点1'],
          },
          {'name': '自动选择', 'type': 'url-test', 'proxies': ['普通节点1']},
          {'name': 'DIRECT', 'type': 'select', 'proxies': ['DIRECT']},
        ],
      };

      store.injectInto(rawConfig);

      final proxies = rawConfig['proxies'] as List;
      expect(proxies, hasLength(2));
      expect((proxies.last as Map)['name'], '专属节点A');

      final groups = rawConfig['proxy-groups'] as List;
      expect((groups[0] as Map)['proxies'], contains('专属节点A'));
      expect((groups[1] as Map)['proxies'], contains('专属节点A'));
      // 内置 DIRECT 组不是 select/url-test 之类的节点组，不追加
      expect((groups[0] as Map)['proxies'], contains('普通节点1'));
    });

    test('重名加「(专属)」后缀，不覆盖普通节点', () {
      store.debugSetNodes([
        {'name': '同名节点', 'type': 'mieru', 'server': 'x.example.com'},
      ]);
      final rawConfig = <String, dynamic>{
        'proxies': [
          {'name': '同名节点', 'type': 'vless', 'server': 'y.example.com'},
        ],
        'proxy-groups': <dynamic>[],
      };

      store.injectInto(rawConfig);

      final proxies = rawConfig['proxies'] as List;
      expect(proxies, hasLength(2));
      expect((proxies[0] as Map)['server'], 'y.example.com');
      expect((proxies[1] as Map)['name'], '同名节点 (专属)');
    });

    test('没有专属节点时不改动配置', () {
      final rawConfig = <String, dynamic>{
        'proxies': [
          {'name': '普通节点1', 'type': 'vless', 'server': 'c.example.com'},
        ],
        'proxy-groups': <dynamic>[],
      };
      store.injectInto(rawConfig);
      expect((rawConfig['proxies'] as List), hasLength(1));
    });
  });
}
