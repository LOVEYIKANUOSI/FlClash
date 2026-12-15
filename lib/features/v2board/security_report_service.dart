import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth_store.dart';
import 'client.dart';
import 'device_fingerprint.dart';
import 'security_check.dart';
import 'subscribe_cipher.dart';

/// 设备环境画像采集 + 注册上报（对齐面板 client-api.md 第 3 节）。
///
/// 登录时经 register 携带 profile 全量上报；之后随心跳节流（每 N 次）
/// 重发 register 更新环境画像。仅上报、不阻断；失败静默并记录日志。
class SecurityReportService {
  SecurityReportService._();

  static final SecurityReportService instance = SecurityReportService._();

  static const int _reportEveryNBeats = 10;
  static const String _lastSnapshotKey = 'v2b_security_last_profile_snapshot';

  int _beatCounter = 0;

  /// risk188（内鬼分析）：最近一次本地标的检测结果。
  /// 用于「检测到抓包/逆向工具 → 只获取基本订阅（不含专属节点）」的本地决策，
  /// 与网络上报解耦（上报失败也照样能本地判断）。
  SecurityReport? _lastProfile;

  /// risk189：最近一次采集到的基本数据是否完整。
  /// 默认 true：尚未采集时不误伤普通订阅；采集后结果覆盖。
  bool _lastComplete = true;

  /// 设备基本数据（系统/软件清单）是否完整。
  /// 不完整（可能被安全软件拦截）→ 只提供基本订阅，并提示用户关闭/放行安全软件。
  bool get hasCompleteData => _lastComplete;

  /// 是否检测到抓包工具或逆向工具（违规软件）。
  bool get hasProhibitedTools =>
      (_lastProfile?.packetCaptureTools.isNotEmpty ?? false) ||
      (_lastProfile?.reverseTools.isNotEmpty ?? false);

  /// 命中的工具名（抓包 + 逆向），用于提示文案与日志。
  List<String> get prohibitedToolNames => [
        ...?_lastProfile?.packetCaptureTools,
        ...?_lastProfile?.reverseTools,
      ];

  /// H-12：设备注册被面板明确拒绝（403：被禁用/超限/网卡码不符）。
  bool _deviceRestricted = false;

  bool get deviceRestricted => _deviceRestricted;

  /// 带环境画像注册设备，返回面板下发的设备数据
  /// （device_id / totp_secret / heartbeat_interval / active / domain_pool）。
  /// 失败返回 null。
  Future<Map<String, dynamic>?> registerWithProfile({
    bool skipIfUnchanged = false,
  }) async {
    final authStore = AuthStore();
    await authStore.init();
    final baseUrl = authStore.apiBaseUrl;
    final authData = authStore.authData;
    if (authData == null || authData.isEmpty) {
      return null;
    }

    final fingerprint = await DeviceFingerprint.collect();
    commonPrint.log(
      '[Security] 指纹: mac=${maskSecret(fingerprint.mac)} '
      'disk=${maskSecret(fingerprint.diskSerial)} '
      'guid=${maskSecret(fingerprint.machineGuid)}',
    );
    if (!fingerprint.isCollected || fingerprint.mac == '-') {
      commonPrint.log('[Security] 注册跳过：网卡码无效，无法注册设备');
      return null;
    }

    final profile = await _collectWithRetry();
    // risk188：无论后续上报是否成功，都先记下本地检测结果 ——
    // 订阅获取前的「只给基本订阅」判断不依赖网络。
    _lastProfile = profile;
    _lastComplete = profile.isComplete;
    commonPrint.log(
      '[Security] 画像采集完成: isVm=${profile.isVm} apps=${profile.appsCount} '
      'capture=${profile.packetCaptureTools.length} reverse=${profile.reverseTools.length}',
    );

    final snapshot = _buildSnapshot(fingerprint, profile);
    if (skipIfUnchanged && await _isUnchanged(snapshot)) {
      commonPrint.log('[Security] 画像与上次上报一致，跳过上传');
      return null;
    }

    // 画像（含最近 200 条浏览记录、软件安装日期、软件使用时长）加密后再上传。
    // 密钥 = HKDF(master, salt=指纹种子, info="flclash-report-v1")，服务端用
    // 同样的种子复算，因此**首次注册（还没有 device_id）也能加密**。
    final seed = SubscribeCipher.reportSeed(
      mac: fingerprint.mac,
      diskSerial: fingerprint.diskSerial,
      machineGuid: fingerprint.machineGuid,
    );
    final profileJson = jsonEncode(profile.toJson());
    final profileEnc =
        SubscribeCipher.instance.encodeForReport(profileJson, seed);
    if (profileEnc == null) {
      commonPrint.log(
        '[Security] 画像加密不可用（未注入 SUBSCRIBE_ENC_KEY），本次明文上报',
        logLevel: LogLevel.warning,
      );
    } else {
      commonPrint.log(
        '[Security] 画像已加密: ${profileJson.length} → '
        '${profileEnc['blob']?.toString().length} bytes',
      );
    }

    try {
      final device = await v2BoardClient.registerDevice(
        baseUrl,
        authData,
        mac: fingerprint.mac,
        diskSerial: fingerprint.diskSerial,
        machineGuid: fingerprint.machineGuid,
        profile: profileEnc == null ? profile.toJson() : null,
        profileEnc: profileEnc,
      );
      if (device == null) {
        commonPrint.log('[Security] 注册失败：后端未返回设备数据');
        return null;
      }
      await _saveSnapshot(snapshot);

      final deviceId = device['device_id']?.toString();
      final totpSecret = device['totp_secret']?.toString();
      final interval = device['heartbeat_interval'];
      final hasSecret = totpSecret != null && totpSecret.isNotEmpty;
      if (deviceId != null && deviceId.isNotEmpty && hasSecret) {
        await authStore.saveDevice(
          deviceId: deviceId,
          totpSecret: totpSecret,
          heartbeatIntervalSeconds: interval is int ? interval : null,
        );
      }
      final pool = (device['domain_pool'] as List?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList() ??
          const <String>[];
      if (pool.isNotEmpty) {
        final active = (device['active'] ?? pool.first).toString();
        await authStore.saveDomains(activeDomain: active, domainPool: pool);
      }
      commonPrint.log(
        '[Security] 注册成功: deviceId=${maskSecret(deviceId ?? '')} '
        '签名密钥=${hasSecret ? '已下发' : '缺失(会退回普通订阅)'}',
      );
      _deviceRestricted = false;
      return device;
    } on V2BoardException catch (e) {
      // H-12：注册被面板明确拒绝（403 = 设备禁用/数量超限/网卡码冲突）。
      // 与网络失败区分开，供状态层提示用户，而不是当作「网络不好」静默重试。
      if (e.statusCode == 403) {
        _deviceRestricted = true;
        commonPrint.log(
          '[Security] 设备被面板限制: ${sanitizeV2BoardLog(e.message)}',
          logLevel: LogLevel.warning,
        );
      } else {
        commonPrint.log(
          '[Security] 注册异常: ${sanitizeV2BoardLog(e)}',
          logLevel: LogLevel.warning,
        );
      }
      return null;
    } catch (e) {
      commonPrint.log(
        '[Security] 注册异常: ${sanitizeV2BoardLog(e)}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }

  /// risk189：采集画像，基本数据不完整时重试：
  /// 安全软件拦截 PowerShell 偶发，重试常能恢复；
  /// 仍不完整则交给上层提示用户关闭/放行安全软件，本次只给普通订阅。
  Future<SecurityReport> _collectWithRetry() async {
    var profile = await SecurityCheck.collect(
      clientVersion: globalState.packageInfo.version,
    );
    var attempt = 0;
    while (!profile.isComplete && attempt < 2) {
      attempt++;
      commonPrint.log(
        '[Security] 设备基本数据不完整（可能被安全软件拦截），${attempt * 3 + 2} 秒后重试（第 $attempt 次）',
        logLevel: LogLevel.warning,
      );
      await Future<void>.delayed(Duration(seconds: attempt * 3 + 2));
      profile = await SecurityCheck.collect(
        clientVersion: globalState.packageInfo.version,
      );
    }
    return profile;
  }

  /// 心跳节流触发环境画像重报。
  Future<void> onHeartbeat() async {
    _beatCounter++;
    if (_beatCounter % _reportEveryNBeats == 0) {
      await registerWithProfile(skipIfUnchanged: true);
    }
  }

  /// 本地只保存画像的 SHA-256 摘要用于「是否变化」判重，
  /// **不再把完整画像（软件清单 / 浏览记录）明文落盘**。
  String _buildSnapshot(DeviceFingerprint fingerprint, SecurityReport profile) {
    final raw = '${fingerprint.mac}|${fingerprint.diskSerial}'
        '|${fingerprint.machineGuid}|${jsonEncode(profile.toJson())}';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  Future<bool> _isUnchanged(String snapshot) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_lastSnapshotKey) == snapshot;
    } catch (_) {
      return false;
    }
  }

  Future<void> _saveSnapshot(String snapshot) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastSnapshotKey, snapshot);
    } catch (_) {}
  }
}
