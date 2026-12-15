import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';

/// 旧版「Dawn 独立订阅配置」的标签。
///
/// 2026-12-05 起专属节点改为**内存注入**（见
/// `features/v2board/exclusive_nodes.dart`），不再创建独立配置：
/// 旧版本留下的 `Dawn` 配置会在启动时被 [removeLegacyDawnProfiles] 清掉，
/// 避免它继续出现在「配置」页面、也不再把专属节点明文落到 profile 文件。
///
/// 保留常量是因为 `providers/actions/profiles.dart::_download` 仍按它识别
/// 历史记录（迁移前的最后一份配置可能在删除前被自动刷新一次）。
const dawnProfileLabel = 'Dawn';

/// V2Board 普通订阅配置的标签。
///
/// 专属节点只留在内存（ExclusiveNodesStore），普通订阅仍需要一条 profile
/// 才能被内核读取；登录/启动/刷新时由 V2BoardState 自动维护这一条。
const v2boardProfileLabel = 'Clash';

bool isV2BoardProfileLabel(String label) =>
    label == v2boardProfileLabel || label == dawnProfileLabel;

/// 删除所有历史遗留的 Dawn 独立订阅配置（迁移用）。
///
/// 放在 core 而不是 features/v2board：UI 层禁止直接摸 `globalState.container`
/// （test/lint/ui_layer_singleton_test.dart）。
Future<int> removeLegacyDawnProfiles() async {
  final profiles = globalState.container.read(profilesProvider);
  final ids = [
    for (final profile in profiles)
      if (profile.label == dawnProfileLabel) profile.id,
  ];
  if (ids.isEmpty) {
    return 0;
  }
  final notifier = globalState.container.read(profilesActionProvider.notifier);
  var removed = 0;
  for (final id in ids) {
    try {
      await notifier.deleteProfile(id);
      removed++;
    } catch (e) {
      commonPrint.log(
        '[V2Board] 清理旧 Dawn 配置失败: ${sanitizeV2BoardLog(e)}',
      );
    }
  }
  if (removed > 0) {
    commonPrint.log('[V2Board] 已移除 $removed 条旧 Dawn 独立配置');
  }
  return removed;
}
