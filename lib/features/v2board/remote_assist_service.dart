import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/features/v2board/auth_store.dart';
import 'package:fl_clash/features/v2board/client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show TextSpan;
import 'package:path/path.dart' show join;

/// 远程协助后台服务（Dawn 0.9.25+ / RustDesk fork）。
///
/// 设计：不再打开 RustDesk 自己的窗口。Dawn 在本地回环地址起一个 TCP 事件服务，
/// 然后以无头模式启动随包的 RustDesk fork：
///
///   rustdesk.exe --server --dawn-ipc=127.0.0.1:PORT
///
/// fork 在管理员发起连接（click 同意模式）时不会拉起 RustDesk 连接管理器窗口，
/// 而是把 `login_request` 事件发回 Dawn；Dawn 用应用内弹窗询问用户是否同意，
/// 再把 `{"accept":true|false}` 回给 fork，fork 据此放行或断开。没有任何
/// RustDesk 窗口/托盘出现；Dawn 退出后 fork 的看门狗会在几秒内自行退出。
///
/// 协议（每行一个 JSON，UTF-8）：
///   fork -> Dawn: {"event":"helper_ready","id":"<9 位 ID>","version":"..."}
///   fork -> Dawn: {"event":"login_request","conn_id":N,"peer_id":"...","name":"...","kind":"remote_desktop"}
///   Dawn -> fork: {"accept":true|false}
///   fork -> Dawn: {"event":"session_started",...}
///   fork -> Dawn: {"event":"session_closed","conn_id":N,"reason":"..."}
class RemoteAssistService extends ChangeNotifier {
  RemoteAssistService._();

  static final RemoteAssistService instance = RemoteAssistService._();

  ServerSocket? _server;
  Process? _helper;
  Completer<void>? _readyCompleter;
  int _generation = 0;
  String _token = '';

  /// 本机 RustDesk ID（`helper_ready` 事件带回来）。
  String helperId = '';

  /// 最近一次启动/运行错误。
  String? error;

  /// 正在启动。
  bool starting = false;

  /// 是否收到过管理员连接请求、正在等用户点同意/拒绝。
  bool consentPending = false;

  /// 管理员正在远程协助本机。
  bool sessionActive = false;

  String sessionPeerName = '';
  String sessionPeerId = '';

  bool get ready => _helper != null && helperId.isNotEmpty;

  String get exePath {
    if (!Platform.isWindows) {
      return '';
    }
    return join(appPath.executableDirPath, 'rustdesk', 'rustdesk.exe');
  }

  bool get exeExists {
    final p = exePath;
    return p.isNotEmpty && File(p).existsSync();
  }

  /// 确保无头远程协助组件已启动；可重复调用。
  Future<void> ensureStarted() async {
    if (ready || starting) {
      return;
    }
    if (!Platform.isWindows) {
      error = '当前系统暂不支持远程协助（仅 Windows）';
      notifyListeners();
      return;
    }
    if (!exeExists) {
      error = '远程协助暂时不可用，请重新安装 Clash 客户端';
      notifyListeners();
      return;
    }
    starting = true;
    error = null;
    notifyListeners();
    try {
      // 旧实例（上次 Dawn 异常退出遗留）的看门狗需要几秒才退出；新进程若撞上
      // 旧进程的 main IPC 会自己退出，所以这里最多重试 3 次。
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          await _startOnce();
        } catch (e) {
          error = '启动远程协助服务失败：$e';
        }
        if (helperId.isNotEmpty && _helper != null) {
          starting = false;
          error = null;
          notifyListeners();
          return;
        }
        await _stopHelperOnly();
        await Future.delayed(const Duration(milliseconds: 1500));
      }
      error ??= '远程协助服务启动失败，请点击重试';
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  /// 重启无头组件（用户手动点「重启」时调用）。
  Future<void> restart() async {
    if (starting) {
      return;
    }
    await stop();
    await ensureStarted();
  }

  Future<void> _startOnce() async {
    final generation = ++_generation;
    await _server?.close();
    _server = null;
    helperId = '';
    _token = _newToken();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((socket) => _onSocket(socket, generation));
    final ready = Completer<void>();
    _readyCompleter = ready;
    final process = await Process.start(
      exePath,
      ['--server', '--dawn-ipc=127.0.0.1:${server.port}'],
      environment: {'DAWN_TOKEN': _token},
      mode: ProcessStartMode.normal,
    );
    _helper = process;
    // 必须持续读取子进程输出，否则管道写满会阻塞 fork 的日志输出。
    unawaited(process.stdout.drain<void>().catchError((_) {}));
    unawaited(process.stderr.drain<void>().catchError((_) {}));
    unawaited(
      process.exitCode.then((code) {
        if (_generation != generation) {
          return;
        }
        if (_helper == process) {
          _helper = null;
          helperId = '';
          sessionActive = false;
          consentPending = false;
          if (!starting && error == null) {
            error = '远程协助组件已退出（代码 $code），请点击重试';
          }
          notifyListeners();
        }
      }),
    );
    await ready.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {},
    );
    if (_readyCompleter == ready) {
      _readyCompleter = null;
    }
  }

  Future<void> _stopHelperOnly() async {
    _generation++;
    _readyCompleter = null;
    _token = '';
    final process = _helper;
    _helper = null;
    helperId = '';
    consentPending = false;
    sessionActive = false;
    if (process != null) {
      try {
        process.kill();
        await process.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {
        // 忽略：看门狗会兜底退出
      }
    }
    await _server?.close();
    _server = null;
  }

  /// 主动停止组件（应用退出/退出登录时可选调用）。
  Future<void> stop() async {
    await _stopHelperOnly();
    starting = false;
    notifyListeners();
  }

  void _onSocket(Socket socket, int generation) {
    var buffer = '';
    socket.listen(
      (data) {
        if (generation != _generation) {
          return;
        }
        buffer += utf8.decode(data, allowMalformed: true);
        while (buffer.contains('\n')) {
          final idx = buffer.indexOf('\n');
          final line = buffer.substring(0, idx).trim();
          buffer = buffer.substring(idx + 1);
          if (line.isEmpty) {
            continue;
          }
          unawaited(_handleEvent(socket, line, generation));
        }
      },
      onError: (_) {},
      onDone: () {
        try {
          socket.destroy();
        } catch (_) {}
      },
      cancelOnError: false,
    );
  }

  Future<void> _handleEvent(Socket socket, String line, int generation) async {
    Map<String, dynamic> event;
    try {
      event = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    // 只接受本实例启动的 helper 发来的事件（DAWN_TOKEN 通过环境变量传递）。
    if (_token.isNotEmpty && '${event['token'] ?? ''}' != _token) {
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    switch (event['event']) {
      case 'helper_ready':
        helperId = '${event['id'] ?? ''}'.trim();
        error = null;
        final completer = _readyCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
        notifyListeners();
        break;
      case 'login_request':
        bool accept = false;
        try {
          accept = await _handleLoginRequest(event);
        } catch (_) {
          accept = false;
        }
        if (generation == _generation) {
          try {
            socket.write('${jsonEncode({'accept': accept})}\n');
            await socket.flush();
          } catch (_) {}
        }
        try {
          await socket.close();
        } catch (_) {}
        break;
      case 'session_started':
        sessionActive = true;
        sessionPeerName = '${event['name'] ?? ''}'.trim();
        sessionPeerId = '${event['peer_id'] ?? ''}'.trim();
      dialogs.showBanner('工作人员已开始远程协助');
        notifyListeners();
        break;
      case 'session_closed':
        final wasActive = sessionActive || consentPending;
        sessionActive = false;
        consentPending = false;
        sessionPeerName = '';
        sessionPeerId = '';
        if (wasActive) {
          final reason = '${event['reason'] ?? ''}';
          if (reason == 'denied') {
            dialogs.showBanner('已拒绝本次远程协助连接');
          } else if (reason == 'timeout') {
            dialogs.showBanner('远程协助请求已超时');
          } else {
            dialogs.showBanner('远程协助已结束');
          }
        }
        notifyListeners();
        break;
    }
  }

  /// 管理员请求连接：先确认用户确有进行中的申请，再在 Dawn 内弹窗征求同意。
  Future<bool> _handleLoginRequest(Map<String, dynamic> event) async {
    final name = '${event['name'] ?? ''}'.trim();
    final peerId = '${event['peer_id'] ?? ''}'.trim();
    final hasRequest = await _hasActiveRequest();
    if (!hasRequest) {
      dialogs.showBanner('收到远程协助连接请求，但当前没有进行中的申请，已自动拒绝');
      return false;
    }
    consentPending = true;
    notifyListeners();
    try {
      final who = name.isNotEmpty ? '管理员 $name（ID $peerId）' : '管理员（ID $peerId）';
      final confirmed = await dialogs.showMessage(
        title: '远程协助请求',
        message: TextSpan(
          text: '$who 请求连接你的电脑进行远程协助。\n\n'
              '同意后对方可以查看并操作你的屏幕，请确认对方身份后再同意；'
              '远程期间可随时在「远程协助」页面查看状态。',
        ),
        confirmText: '同意',
        cancelText: '拒绝',
        dismissible: false,
      );
      return confirmed == true;
    } finally {
      consentPending = false;
      notifyListeners();
    }
  }

  Future<bool> _hasActiveRequest() async {
    try {
      final store = AuthStore();
      await store.init();
      final authData = store.authData;
      if (authData == null) {
        return false;
      }
      final list = await v2BoardClient.fetchRemoteAssist(
        store.apiBaseUrl,
        authData,
      );
      for (final r in list) {
        final st = (r['status'] as num?)?.toInt() ?? 0;
        if (st == 0 || st == 1) {
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  String _newToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
