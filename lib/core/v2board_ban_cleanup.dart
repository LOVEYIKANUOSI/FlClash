import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';

/// risk186：账号被封禁（面板心跳 `banned=1`）后的本地清理。
///
/// 放在 `lib/core` 而不是 `lib/features/v2board`：UI/features 层禁止直接摸
/// `globalState.container`（见 `test/lint/ui_layer_singleton_test.dart`），
/// 同 `core/v2board_profile.dart::removeLegacyDawnProfiles` 的处理方式。
///
/// 清理范围严格限定为「从面板获取的订阅」——面板订阅在本地都是
/// `ProfileType.url`（含订阅链接）；用户自己导入的本地配置文件是
/// `file`/`custom`，一律保留。

/// 停止代理内核（封禁后立即断网）。
Future<void> stopCoreForBan() async {
  try {
    await globalState.container
        .read(setupActionProvider.notifier)
        .setRunning(false);
  } catch (e) {
    commonPrint.log(
      '[V2Board] 封禁清理停止内核失败: ${sanitizeV2BoardLog(e)}',
    );
  }
}

/// 删除本机所有从面板获取的订阅配置（`ProfileType.url`）与对应节点文件。
///
/// 返回实际删除的配置数量。单条删除失败只记日志，不中断其余删除。
Future<int> purgePanelSubscriptions() async {
  final container = globalState.container;
  final profiles = container.read(profilesProvider);
  final ids = [
    for (final profile in profiles)
      if (profile.type == ProfileType.url) profile.id,
  ];
  if (ids.isEmpty) {
    return 0;
  }
  final notifier = container.read(profilesActionProvider.notifier);
  var removed = 0;
  for (final id in ids) {
    try {
      await notifier.deleteProfile(id);
      removed++;
    } catch (e) {
      commonPrint.log(
        '[V2Board] 封禁清理删除订阅配置 $id 失败: ${sanitizeV2BoardLog(e)}',
      );
    }
  }
  if (removed > 0) {
    commonPrint.log('[V2Board] 封禁清理已删除 $removed 条面板订阅配置');
  }
  return removed;
}
