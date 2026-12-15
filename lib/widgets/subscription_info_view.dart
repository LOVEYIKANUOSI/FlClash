import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/widgets.dart';

const _expireGap = 12.0;

/// 总量超过这个值就按「无限流量」显示。
///
/// 面板里少数账号（老板测试号）把 `transfer_enable` 设成了 99999999 GB 之类的
/// 超大值来表达「不限量」，直接按字节换算会显示成 97656.2TB 这种荒谬数字。
/// 1PB 远大于任何真实售卖的套餐（最大 1100GB），不会误伤正常用户。
const _unlimitedTrafficThreshold = 1024 * 1024 * 1024 * 1024 * 1024;

bool _isUnlimitedTraffic(int total) =>
    total >= _unlimitedTrafficThreshold;

class SubscriptionInfoView extends StatelessWidget {
  final SubscriptionInfo? subscriptionInfo;

  const SubscriptionInfoView({super.key, this.subscriptionInfo});

  double _textWidth(BuildContext context, String text, TextStyle? style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final info = subscriptionInfo;
    if (info == null || info.total == 0) {
      return const SizedBox.shrink();
    }
    final use = info.upload + info.download;
    final total = info.total;
    final unlimited = _isUnlimitedTraffic(total);
    final progress = unlimited
        ? 0.0
        : (use / total).clamp(0.0, 1.0).toDouble();

    final useShow = use.traffic.show;
    final totalShow = unlimited
        ? context.appLocalizations.infiniteTime
        : total.traffic.show;
    final expireShow = info.expire != 0
        ? DateTime.fromMillisecondsSinceEpoch(info.expire * 1000).show
        : context.appLocalizations.infiniteTime;
    final valueStyle = AppTextStyle.subheadline
        .of(context, emphasized: true)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    final metaStyle = AppTextStyle.footnote.of(context).toLight;
    final trafficLabel = '$useShow / $totalShow';
    final trafficText = Text(
      trafficLabel,
      style: valueStyle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final expireText = Text(
      expireShow,
      style: metaStyle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final showExpire =
                _textWidth(context, trafficLabel, valueStyle) +
                    _expireGap +
                    _textWidth(context, expireShow, metaStyle) <=
                constraints.maxWidth;
            return Row(
              children: [
                Expanded(child: trafficText),
                if (showExpire) ...[
                  const SizedBox(width: _expireGap),
                  expireText,
                ],
              ],
            );
          },
        ),
        const SizedBox(height: 4),
        LinearProgressIndicator(
          minHeight: 4,
          value: progress,
          backgroundColor: context.colorScheme.primary.opacity15,
        ),
      ],
    );
  }
}

class SubscriptionInfoDetailView extends StatelessWidget {
  final SubscriptionInfo subscriptionInfo;

  const SubscriptionInfoDetailView({super.key, required this.subscriptionInfo});

  Widget _buildItem({String? label, required String value}) {
    return DecorationListItem(
      title: Text(label ?? value),
      subtitle: label == null ? null : TooltipLabel(value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final used = subscriptionInfo.upload + subscriptionInfo.download;
    final expire = subscriptionInfo.expire != 0
        ? DateTime.fromMillisecondsSinceEpoch(
            subscriptionInfo.expire * 1000,
          ).show
        : appLocalizations.infiniteTime;
    return SelectionArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          generateSection(
            title: appLocalizations.trafficUsage,
            items: [
              _buildItem(
                label: appLocalizations.usedTraffic,
                value: used.traffic.show,
              ),
              _buildItem(
                label: appLocalizations.totalTraffic,
                value: _isUnlimitedTraffic(subscriptionInfo.total)
                    ? appLocalizations.infiniteTime
                    : subscriptionInfo.total.traffic.show,
              ),
            ],
          ),
          generateSection(
            title: appLocalizations.expireTime,
            items: [_buildItem(value: expire)],
          ),
        ],
      ),
    );
  }
}
