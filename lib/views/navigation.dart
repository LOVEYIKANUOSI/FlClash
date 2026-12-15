import 'package:fl_clash/common/app_ports.dart';
import 'package:fl_clash/common/hidden_items.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/v2board/account_view.dart';
import 'package:fl_clash/features/v2board/notices_screen.dart';import 'package:fl_clash/features/v2board/shop_screen.dart';
import 'package:fl_clash/features/v2board/remote_assist_view.dart';
import 'package:fl_clash/features/v2board/traffic_view.dart';
import 'package:fl_clash/features/v2board/tickets_screen.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/ui/icons/app_glyphs.dart';
import 'package:fl_clash/views/views.dart';

class Navigation implements NavigationPort {
  static Navigation? _instance;

  @override
  List<NavigationItem> getItems({
    bool openLogs = false,
    bool hasProxies = false,
  }) {
    return [
      NavigationItem(
        glyph: AppGlyphs.dashboard,
        label: PageLabel.dashboard,
        builder: (_) => const DashboardView(),
      ),
      NavigationItem(
        glyph: AppGlyphs.proxies,
        label: PageLabel.proxies,
        builder: (_) => const ProxiesView(),
        modes: hasProxies
            ? [NavigationItemMode.mobile, NavigationItemMode.desktop]
            : [],
      ),
      if (HiddenItems.show)
        NavigationItem(
          glyph: AppGlyphs.profiles,
          label: PageLabel.profiles,
          builder: (_) => const ProfilesView(),
        ),
      NavigationItem(
        glyph: AppGlyphs.sparkle,
        label: PageLabel.store,
        builder: (_) => const V2BoardShopView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
      NavigationItem(
        glyph: AppGlyphs.info,
        label: PageLabel.notices,
        builder: (_) => const V2BoardNoticesView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
      NavigationItem(
        glyph: AppGlyphs.compose,
        label: PageLabel.tickets,
        builder: (_) => const V2BoardTicketsView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
      NavigationItem(
        glyph: AppGlyphs.account,
        label: PageLabel.account,
        builder: (_) => const V2BoardAccountView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
      if (HiddenItems.show)
        NavigationItem(
          glyph: AppGlyphs.requests,
          label: PageLabel.requests,
          builder: (_) => const RequestsView(),
          modes: [NavigationItemMode.desktop, NavigationItemMode.moreFull],
        ),
      if (HiddenItems.show)
        NavigationItem(
          glyph: AppGlyphs.dns,
          label: PageLabel.dns,
          builder: (_) => const DnsQueriesView(),
          modes: [NavigationItemMode.moreFull],
        ),
      if (HiddenItems.show)
        NavigationItem(
          glyph: AppGlyphs.resources,
          label: PageLabel.resources,
          builder: (_) => const ResourcesView(),
          modes: [NavigationItemMode.more],
        ),
      NavigationItem(
        glyph: AppGlyphs.logs,
        label: PageLabel.logs,
        builder: (_) => const LogsView(),
        modes: openLogs
            ? [NavigationItemMode.desktop, NavigationItemMode.more]
            : [],
      ),
      NavigationItem(
        glyph: AppGlyphs.tools,
        label: PageLabel.tools,
        builder: (_) => const ToolsView(),
        modes: [NavigationItemMode.desktop, NavigationItemMode.mobile],
      ),
      NavigationItem(
        glyph: AppGlyphs.devices,
        label: PageLabel.remoteAssist,
        builder: (_) => const RemoteAssistView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
      NavigationItem(
        glyph: AppGlyphs.connections,
        label: PageLabel.trafficInspection,
        builder: (_) => const TrafficView(),
        modes: const [NavigationItemMode.desktop, NavigationItemMode.more],
      ),
    ];
  }

  Navigation._internal();

  factory Navigation() {
    _instance ??= Navigation._internal();
    return _instance!;
  }
}

final navigation = Navigation();
