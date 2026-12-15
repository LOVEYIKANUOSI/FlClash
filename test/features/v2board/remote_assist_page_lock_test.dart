import 'package:fl_clash/features/v2board/remote_assist_page_lock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认未锁定，锁定后只能在本机识别为可解锁', () async {
    expect(await RemoteAssistPageLock.read(), RemoteAssistLockState.unlocked);

    await RemoteAssistPageLock.lock();
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(RemoteAssistPageLock.storageKey);
    expect(raw, isNotNull);
    expect(raw!.startsWith('enc:v1:'), isTrue);

    expect(await RemoteAssistPageLock.read(), RemoteAssistLockState.lockedHere);
    await RemoteAssistPageLock.unlock();
    expect(await RemoteAssistPageLock.read(), RemoteAssistLockState.unlocked);
  });

  test('别的电脑/损坏的锁数据无法在本机解锁', () async {
    SharedPreferences.setMockInitialValues({
      RemoteAssistPageLock.storageKey: 'enc:v1:AAAAAAAAAAAAAAAA:BBBBBBBBBBBBBBBB',
    });
    expect(
      await RemoteAssistPageLock.read(),
      RemoteAssistLockState.lockedElsewhere,
    );
  });
}
