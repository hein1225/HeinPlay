import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 视频播放期的**屏幕刷新率**控制（鸿蒙专用）。
///
/// 【为什么需要】
/// 鸿蒙引擎的 vsync 投票在**没有触摸**时恒定落到 60Hz 分支：
/// 引擎源码 `ohos_vsync_voting_mgr.cpp:314`
/// `if (touch_voting_ == FPS_NO_VOTING) { final_framerate = FPS_60; break; }`
/// —— 这一条**早于** platformview 的 120Hz 分支，所以播放视频时
/// Flutter 合成器实际只以 60Hz 采样视频纹理。
///
/// 于是无论用哪个后端（AVPlayer / mpv），24fps 的片源在 60Hz 下
/// 每帧要占 2.5 个采样槽（2-3-2-3 交替），这就是肉眼看到的
/// **3:2 judder**（用户描述：「播放视频帧数是不是有问题，不是很流畅」）。
/// 24fps 在 120Hz 下每帧正好占 5 个槽，间隔完全均匀 ⇒ 没有 judder。
///
/// 【本封装做什么】
/// 播放页打开时调用 [enable]（请求 120Hz），退出时调用 [disable]（回到 60Hz）。
/// 原生侧（`EntryAbility.ets`）会：
///   ① 周期性调用引擎的 `LTPODispatchHighFrameRate()` 让投票走 120Hz 分支；
///   ② 同时把 mpv 的 vsync 栅格也切到 120Hz（两侧同频，避免单边错位
///      导致 A/V 失同步 —— 2026-10-28 那次踩过的坑）。
///
/// 【非鸿蒙平台】直接返回，不做任何事（其它平台的刷新率由系统自行管理）。
class VideoRefreshRateOhos {
  static const MethodChannel _channel = MethodChannel('hain_tv/video_refresh');

  /// 播放期间请求的刷新率（Hz）。
  static const int highFps = 120;

  /// 播放期间请求的刷新率（Hz）。
  static const int normalFps = 60;

  /// 请求合成器在播放期间跑 120Hz（消除 24fps@60Hz 的 3:2 judder）。
  static Future<void> enable() async {
    if (!Platform.isOhos) return;
    try {
      await _channel.invokeMethod<void>('setVideoRefreshRate', {'fps': highFps});
    } catch (e) {
      // 原生通道失败不应阻断播放页，仅记录。
      debugPrint('VideoRefreshRateOhos: 请求 120Hz 失败: $e');
    }
  }

  /// 恢复默认 60Hz（退出播放页时调用，避免后台一直跑高刷耗电）。
  static Future<void> disable() async {
    if (!Platform.isOhos) return;
    try {
      await _channel.invokeMethod<void>('setVideoRefreshRate', {'fps': normalFps});
    } catch (e) {
      debugPrint('VideoRefreshRateOhos: 恢复 60Hz 失败: $e');
    }
  }
}
