import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/features/network/system_ipv6.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';

/// 客户端修复页：给用户一个手动「一键修复」入口。
///
/// 2026-12-14 用户要求：在「工具」页加「客户端修复」，里面放「修复 IPv6
/// 节点无法使用」——点击后重新检测并开启系统 IPv6（普通权限会弹 UAC）。
class ClientRepairView extends StatefulWidget {
  const ClientRepairView({super.key});

  @override
  State<ClientRepairView> createState() => _ClientRepairViewState();
}

class _ClientRepairViewState extends State<ClientRepairView> {
  bool _fixingIpv6 = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      title: '客户端修复',
      body: ListView(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: context.sectionsTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          generateSection(
            title: '网络',
            items: [
              ListItem(
                leading: const GlyphIcon(AppGlyphs.wrench),
                title: const Text('修复 IPv6 节点无法使用'),
                subtitle: const Text(
                  '检测系统 IPv6，必要时自动重新开启（普通权限会弹 UAC 确认）',
                ),
                onTap: _fixingIpv6 ? null : _fixIpv6,
                trailing: _fixingIpv6
                    ? const Text('修复中…', style: TextStyle(fontSize: 12))
                    : null,
              ),
            ],
          ),
          generateSection(
            title: '说明',
            items: [
              const ListItem(
                leading: GlyphIcon(AppGlyphs.info),
                title: Text('修复做了什么'),
                subtitle: Text(
                  '① 检查系统注册表与所有网卡的 IPv6 绑定；'
                  '② 发现被关闭时自动重新开启；'
                  '③ 修复后请稍等几秒再重新测速 IPv6 节点。',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _fixIpv6() async {
    setState(() => _fixingIpv6 = true);
    String message;
    try {
      final ipv6 = SystemIpv6.instance;
      final before = await ipv6.inspect(force: true);
      if (before.enabled) {
        message = '系统 IPv6 已处于开启状态。如果 IPv6 节点仍然不可用，'
            '请重新测速或切换节点；若持续失败，可能是节点或运营商线路问题。';
      } else {
        // force: 用户主动点击修复时忽略「每进程只试一次」的限制。
        final enabled = await ipv6.ensureEnabled(force: true);
        message = enabled
            ? '已重新开启系统 IPv6（地址需要几秒到十几秒生效），'
                '请稍后重新测速 IPv6 节点。'
            : '未能自动开启。请确认：① Windows「网络连接 → 属性」中勾选了'
                '「Internet 协议版本 6 (TCP/IPv6)」；② UAC 弹窗点了「是」；'
                '③ 若仍失败，可重启客户端后再试。';
      }
    } catch (e) {
      message = '修复过程出错：$e';
    }
    if (!mounted) {
      return;
    }
    setState(() => _fixingIpv6 = false);
    await dialogs.showAlert(title: '客户端修复', message: TextSpan(text: message));
  }
}
