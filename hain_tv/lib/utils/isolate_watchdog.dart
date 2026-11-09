import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_logger.dart';

/// 🔴🔴 2026-11-08：主 isolate 卡顿看门狗。
///
/// 【为什么需要】Android 上 Dart 的 UI isolate 与 Android 主线程同线程，
/// 主 isolate 一旦长时间不让出（同步解析 1490 段 M3U8、PES 扫描、大字节搬运），
/// 平台线程（渲染 / 输入 / MethodChannel）就拿不到时间片 ⇒ 系统判 **ANR**
/// （2026-11-08 真机日志：`ANR in com.heinplay.hain_tv ... 21206ms`）。
///
/// 【怎么用】本看门狗每 1s 打一个心跳；若某次心跳迟到超过 3s，说明主 isolate
/// 被同步任务占住，日志会打印**阻塞时长 + 当时正在处理的阶段**，
/// 下次复现时无需再猜，直接看这一行即可定位。
class IsolateWatchdog {
  IsolateWatchdog._();

  static final IsolateWatchdog instance = IsolateWatchdog._();

  /// 当前正在处理的阶段（由各处 `markStage` 写入）。
  static String _stage = 'idle';

  /// 标记当前阶段（只更新内存，不打日志，避免刷屏）。
  static void markStage(String stage) {
    _stage = stage;
  }

  static String get stage => _stage;

  Timer? _timer;
  DateTime _last = DateTime.now();

  /// 启动看门狗（幂等）。
  void start() {
    if (_timer != null) return;
    _last = DateTime.now();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now();
      final gap = now.difference(_last).inMilliseconds;
      _last = now;
      if (gap >= 3000) {
        final msg =
            '主 isolate 阻塞 ${gap}ms（阶段=$_stage）⇒ 主线程饥饿，极易触发 ANR';
        debugPrint('[卡顿看门狗] $msg');
        AppLogger.log('Watchdog', msg);
      }
    });
  }
}
