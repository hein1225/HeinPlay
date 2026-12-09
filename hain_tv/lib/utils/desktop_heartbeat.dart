import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/scheduler.dart';

import 'app_logger.dart';

/// 桌面端（Windows / Linux）卡死诊断心跳。
///
/// ## 为什么需要它
///
/// 「软件卡死」有两种完全不同的成因，处置方式也不同：
///
/// 1. **Dart UI isolate 被同步阻塞**（死循环、同步 native 调用、GPU 设备等待）
///    → 主线程被占住，窗口不响应；
/// 2. **某个 await 永不返回**（网络/存储/原生回调不回来）
///    → 事件循环其实还在转，但那个流程永远走不到下一步。
///
/// 普通日志区分不了这两者：日志本身走 [debugPrint] 的节流队列 + 异步落盘，
/// isolate 一旦被同步阻塞，队列里剩下的日志**永远写不出去**，
/// 表现为「日志在卡死时刻戛然而止」。
///
/// ## 本类怎么区分
///
/// 同时跑两个心跳：
///
/// - **HB-UI**：主 isolate 里的 [Timer]，用 [AppLogger.logSync] **同步**落盘到
///   主日志文件。isolate 被同步阻塞 → 心跳停；只是 await 挂起 → 心跳继续。
/// - **HB-ISO**：独立 [Isolate] 里的定时器，写到单独的 `hb_isolate.log`。
///   它不受主 isolate 阻塞影响（Dart VM 每个 isolate 独占一个 OS 线程），
///   因此能作为「整个 Dart VM 是否还活着」的基准。
///
/// 判读表：
///
/// | HB-UI | HB-ISO | 结论 |
/// |---|---|---|
/// | 停 | 继续 | 主 isolate 被**同步阻塞**（死循环 / 同步 native 调用 / 渲染设备等待） |
/// | 停 | 停 | 整个 Dart VM 停摆（极少见于 native 层全局死锁） |
/// | 继续 | 继续 | 只是某个 **await 永不返回**，主循环仍可运转（看日志断点定位） |
///
/// ## 注意
///
/// 心跳低频（10 秒）且同步写盘，只在桌面端启用。Android 用 logcat 观察即可。
class DesktopHeartbeat {
  static bool _started = false;
  static int _tick = 0;

  /// 启动心跳。重复调用无副作用。
  static void start() {
    if (_started) return;
    _started = true;

    // HB-UI：主 isolate 心跳（同步落盘）。
    //
    // 🔴 2026-11-21：**记录心跳的「延迟」**。
    //   Timer.periodic 的回调被**同步阻塞**时不会跳过，而是推迟到阻塞结束后
    //   才执行 ⇒ 「实际执行时刻 - 计划时刻」= 主 isolate 被阻塞的时长。
    //   之前心跳只写 tick 号，**看不出卡顿**（本轮排查「起播假死」时，
    //   正是靠 tick=1 比计划时间晚 2 秒才确认主 isolate 被冻结）。
    //   现在把延迟一并落盘：>300ms 即视为一次可察觉的冻结。
    var nextDue = DateTime.now().add(const Duration(seconds: 10));
    Timer.periodic(const Duration(seconds: 10), (_) {
      _tick++;
      final now = DateTime.now();
      final lagMs = now.difference(nextDue).inMilliseconds;
      nextDue = now.add(const Duration(seconds: 10));
      if (lagMs > 300) {
        AppLogger.logSync('HB-UI', 'tick=$_tick 延迟=${lagMs}ms（主 isolate 曾冻结）');
      } else {
        AppLogger.logSync('HB-UI', 'tick=$_tick');
      }
    });

    // HB-ISO：独立 isolate 心跳（写独立文件，不依赖主 isolate）。
    final hbDir = _heartbeatDir();
    if (hbDir == null) return;
    _installFrameTimingWatch();
    try {
      Isolate.spawn(
        _isolateEntry,
        hbDir,
        debugName: 'heinplay-hb',
        errorsAreFatal: false,
      );
    } catch (e) {
      AppLogger.logSync('HB-ISO', '启动失败: $e');
    }
  }

  /// 🔴 2026-11-21：**卡帧探针**。
  ///
  /// Flutter 的 `SchedulerBinding.addTimingsCallback` 每帧给出 build / raster
  /// 耗时。UI 冻结时，build 耗时会飙升（主 isolate 被同步任务占住 ⇒ 下一帧
  /// 才能开始布局）。这里把 **>100ms 的帧**落盘（节流：每帧最多一条），
  /// 这样「起播假死」发生时，日志里能直接看到是**哪一帧**开始卡的、
  /// 卡了多久 —— 与 HB-UI 的心跳延迟互为印证。
  ///
  /// 用异步落盘（[AppLogger.log]）而非同步写盘，避免探针本身加剧卡顿。
  static void _installFrameTimingWatch() {
    try {
      SchedulerBinding.instance.addTimingsCallback((timings) {
        for (final t in timings) {
          final buildMs = t.buildDuration.inMilliseconds;
          final rasterMs = t.rasterDuration.inMilliseconds;
          if (buildMs > 100 || rasterMs > 100) {
            AppLogger.log(
              'HB-FRAME',
              '卡帧 build=${buildMs}ms raster=${rasterMs}ms',
            );
          }
        }
      });
    } catch (e) {
      AppLogger.logSync('HB-FRAME', '卡帧探针安装失败: $e');
    }
  }

  /// 心跳文件目录：与主日志同目录（exe 同级 data/app_logs）。
  static String? _heartbeatDir() {
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      return '$exeDir${Platform.pathSeparator}data'
          '${Platform.pathSeparator}app_logs';
    } catch (_) {
      return null;
    }
  }

  /// 独立 isolate 入口：每 10 秒往 `hb_isolate.log` 追加一行。
  static void _isolateEntry(String dir) {
    final file = File(
      '$dir${Platform.pathSeparator}hb_isolate.log',
    );
    var tick = 0;
    Timer.periodic(const Duration(seconds: 10), (_) {
      tick++;
      try {
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(
          '[HB-ISO] tick=$tick ${DateTime.now().toIso8601String()}\n',
          mode: FileMode.append,
          flush: true,
        );
      } catch (_) {
        // 心跳写盘失败不影响主 isolate。
      }
    });
  }
}
