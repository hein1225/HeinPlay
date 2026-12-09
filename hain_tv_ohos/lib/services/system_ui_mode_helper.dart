/// 🔴🔴 2026-12-01：统一的「系统 UI 模式设置」封装（解决鸿蒙引擎不回消息）。
///
/// 【背景 —— 鸿蒙引擎的已知缺陷】
///   `flutter_ohos` 引擎的 `PlatformChannel.ets` 里
///   `case "SystemChrome.setEnabledSystemUIMode":` 分支只调用了
///   `platformMessageHandler.showSystemUiMode(mode)`，**漏了 `result.success(null)`**
///   （对比同文件相邻的 `setEnabledSystemUIOverlays` 分支就有）。
///   ⇒ 平台侧**正常执行**，但 Dart 侧的 Future **永不完成**。
///
/// 【真机证据：hilog 2026-12-01 12:34】
///   `MobilePlayerScreen: 恢复系统 UI 模式失败: TimeoutException after 0:00:02`
///   一次会话内出现 **4 次**（20:33:34 / 20:33:54 / 20:34:29 / 20:34:36）
///   —— 每次退出播放页都必现，纯噪音，且每次白白挂起 2 秒的 Future。
///
/// 【为什么不能简单 await】
///   放在 `runApp()` 之前 await 会**直接白屏**（本工程 `main_ohos.dart`
///   已为此专门加过注释与兜底）。
///
/// 【本封装的做法】
///   · 鸿蒙上：**不 await**，只挂一个**短超时**（300ms）用于回收悬挂的 Future；
///   · 其它平台：正常 await（引擎实现完整，不会挂起）。
///   · 无论成功/超时/失败，**一律不抛**——UI 模式设置是「尽力而为」。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 判断当前是否运行在**鸿蒙**（OHOS）引擎上。
///
/// 【为什么自己判，而不是直接用 `Platform.operatingSystem`】
///   本文件是纯 Flutter 层，`dart:io` 在 Web 上不可用；
///   而 `kIsWeb` 判断后，`Platform.operatingSystem` 在其余平台都安全。
bool get _isOhosEngine =>
    !kIsWeb && Platform.operatingSystem.toLowerCase() == 'ohos';

/// 设置系统 UI 模式，**永不抛异常、永不长时间挂起**。
///
/// [mode] 目标 UI 模式（如 [SystemUiMode.edgeToEdge] / [SystemUiMode.immersiveSticky]）。
///
/// 【行为】
///   · 鸿蒙引擎：不 await + 300ms 兜底超时（引擎不回消息，见文件头注释）；
///   · 其它平台：正常 await，但同样有 2 秒兜底超时；
///   · 任何失败都只打日志，**不影响调用方流程**。
Future<void> setSystemUIModeSafe(SystemUiMode mode) async {
  try {
    final future = SystemChrome.setEnabledSystemUIMode(mode);
    if (_isOhosEngine) {
      // 鸿蒙引擎不会回复 ⇒ 不 await，只回收悬挂的 Future。
      unawaited(future.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () => debugPrint(
          'setSystemUIModeSafe: 鸿蒙引擎未回复（已知引擎缺陷，已忽略） mode=$mode',
        ),
      ).catchError((Object e) {
        debugPrint('setSystemUIModeSafe 失败（已忽略）: $e');
      }));
      return;
    }
    await future.timeout(const Duration(seconds: 2));
  } catch (e) {
    debugPrint('setSystemUIModeSafe 失败（已忽略）: $e');
  }
}
