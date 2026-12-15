import 'package:fl_clash/common/credential_cipher.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 远程协助页面的本机锁。
///
/// 锁定标记用 [CredentialCipher] 加密后保存：密钥由当前电脑/当前用户的环境
/// 指纹派生，不落盘。把配置数据拷到另一台电脑时无法解开，只能回到锁定时
/// 的那台电脑上解锁。
enum RemoteAssistLockState {
  unlocked,
  lockedHere,
  lockedElsewhere,
}

class RemoteAssistPageLock {
  RemoteAssistPageLock._();

  static const storageKey = 'v2b_remote_assist_page_lock';
  static const _payload = 'remote-assist-locked-v1';

  static Future<RemoteAssistLockState> read() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(storageKey);
    if (raw == null || raw.isEmpty) {
      return RemoteAssistLockState.unlocked;
    }
    final plain = CredentialCipher.decryptField(raw);
    if (plain != _payload) {
      return RemoteAssistLockState.lockedElsewhere;
    }
    return RemoteAssistLockState.lockedHere;
  }

  static Future<void> lock() async {
    final encrypted = CredentialCipher.encrypt(_payload);
    if (encrypted == null || encrypted.isEmpty) {
      throw StateError('无法生成页面锁');
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      storageKey,
      '${CredentialCipher.fieldPrefix}$encrypted',
    );
  }

  static Future<void> unlock() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(storageKey);
  }
}
