import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 视频播放期的**屏幕刷新率**控制（Android / 鸿蒙通用封装）。
///
/// 【为什么需要 —— 24fps 在 60Hz 屏上的 3:2 judder】
///   帧统计真机日志实证（鸿蒙 hilog 2026-11-30）：
///     `display-fps=60.00 vf-fps=23.98 drop(vo)=27 mistimed=45 vsync-ratio=2.48`
///   24fps 的帧间隔是 41.67ms，而 60Hz 屏幕每 16.67ms 刷新一次
///   ⇒ 每帧要跨 2.5 个刷新周期 ⇒ 实际呈现节奏被迫变成
///   「2 个 vsync、3 个 vsync」交替（3:2 judder），肉眼即「一卡一卡」。
///   24fps × 120Hz = 5.0，**整除** ⇒ 每帧正好占 5 个 vsync，间隔完全均匀。
///
/// 【鸿蒙版（已验证）】
///   引擎 `ohos_vsync_voting_mgr.cpp:314` 在无触摸时恒定落到 60Hz 分支：
///   `if (touch_voting_ == FPS_NO_VOTING) { final_framerate = FPS_60; break; }`
///   ⇒ 鸿蒙靠 `EntryAbility.ets` 周期性调 `LTPODispatchHighFrameRate()`
///   （等于投一次 touch-up 票）把合成器顶到 120Hz，同时把 mpv 的
///   `display-fps-override` 也对齐 120Hz，**两侧同频**避免单边错位。
///
/// 【Android 版（本文件新增）】
///   Android 没有「投票」问题，但需要显式请求高刷模式：
///   原生侧用 `Display.Mode` 选出最匹配的高刷新率并设置
///   `WindowManager.LayoutParams.preferredDisplayModeId`，
///   再把**实际生效的刷新率**回传，由 mpv 的 `display-fps-override` 与之对齐。
///
///   ⚠️ 与鸿蒙的差异：Android 上本工程刻意用 `video-sync=audio`（不锁刷新率），
///   所以 `display-fps-override` 只用于 mpv 的帧节奏估算与插帧相位，
///   不参与音画同步闭环 ⇒ 即使取不到值也不会造成失同步。
///
/// 【为什么「取较大者」而不是硬编码 120】
///   面板支持 120Hz 才能切 120；只有 90Hz 的面板切到 90 时 24fps×90=3.75
///   仍不整除，但 30fps×90=3.0 整除。因此取「面板支持的最高率」而不是固定值，
///   由平台返回实际值，应用侧不假设。
///
/// 【非移动平台】直接返回，不做任何事。
class VideoRefreshRate {
  static const MethodChannel _channel = MethodChannel('hain_tv/video_refresh');

  /// 播放期间请求的刷新率（Hz）。取面板支持的最高值。
  static const int highFps = 120;

  /// 恢复默认刷新率（Hz）。
  static const int normalFps = 60;

  /// 最近一次原生回报的**实际生效**刷新率（Hz）。
  ///
  /// `0` 表示尚未请求或平台未返回。mpv 侧据此决定 `display-fps-override`，
  /// 避免「以为切到了 120、实际仍是 60」造成模型与现实错位
  /// （鸿蒙 2026-10-28 那次踩过的坑：单边 120 ⇒ 闭环发散）。
  static int appliedFps = 0;

  /// 是否支持本封装。
  ///
  /// ⚠️ 主工程用官方 Flutter SDK，`Platform.isOhos` 只存在于鸿蒙 SDK
  /// （`flutter_flutter-oh-*`）的 dart:io 补丁里，在 3.47.5 上引用会编译失败
  /// ⇒ 这里只判 Android。鸿蒙工程有自己的 `video_refresh_rate_ohos.dart`。
  static bool get _supported => !kIsWeb && Platform.isAndroid;

  /// 请求播放期使用高刷新率。返回实际生效的刷新率（Hz），失败返回 0。
  static Future<int> enable() async {
    if (!_supported) return 0;
    try {
      final fps = await _channel.invokeMethod<int>('setVideoRefreshRate', {
        'fps': highFps,
      });
      appliedFps = fps ?? 0;
      debugPrint('VideoRefreshRate: 请求 $highFps Hz ⇒ 实际 $appliedFps Hz');
      return appliedFps;
    } catch (e) {
      // 原生通道失败不应阻断播放页，仅记录。
      debugPrint('VideoRefreshRate: 请求高刷失败: $e');
      return 0;
    }
  }

  /// 恢复默认刷新率（退出播放页时调用，避免后台一直跑高刷耗电）。
  static Future<void> disable() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<int>('setVideoRefreshRate', {
        'fps': normalFps,
      });
      appliedFps = 0;
    } catch (e) {
      debugPrint('VideoRefreshRate: 恢复默认刷新率失败: $e');
    }
  }
}
