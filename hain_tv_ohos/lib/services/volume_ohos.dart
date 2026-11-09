import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:volume_controller/volume_controller.dart';

/// 系统音量变化回调（原生 `AudioManager.on('volumeChange')` 推送）。
///
/// 参数：[volume] 归一化 0..1；[max] 设备档位总数（-1 表示未知）。
typedef SystemVolumeListener = void Function(double volume, int max);

/// 系统媒体音量封装：抹平鸿蒙与非鸿蒙的差异。
///
/// 【为什么需要】
/// `volume_controller` 插件（pubspec 锁 3.5.0）的 `plugin.platforms` 只有
/// android / ios / macos / linux / windows，**没有 ohos**。因此在鸿蒙上
/// `VolumeController.instance.setVolume()` 走的是**默认空实现** —— 只改了 Dart
/// 侧本地变量、不调用任何系统 API，表现为「音量提示条在动、实际音量不变」。
/// 安卓有原生实现，故行为正常。
///
/// 鸿蒙侧改由原生 `EntryAbility.ets` 注册的 `hain_tv/volume` MethodChannel
/// 实现：ArkTS 用 `@ohos.multimedia.audio` 的
/// `AudioVolumeGroupManager` 读写 `AudioVolumeType.MEDIA` 音量，
/// 与安卓「改系统媒体音量」的行为对齐。
///
/// Dart 侧统一走本封装，播放页无需按平台分支。
///
/// 【取值范围】对外一律使用 0.0..1.0 归一化音量；原生侧负责与设备档位
/// （[min,max]）换算，故上层无需感知具体档位数。
class VolumeOhos {
  static const MethodChannel _channel = MethodChannel('hain_tv/volume');

  static SystemVolumeListener? _systemVolumeListener;
  static bool _systemVolumeHandlerInstalled = false;

  /// 订阅**系统音量变化**（原生主动推送）。
  ///
  /// 【为什么需要】手势起点必须等于当前真实系统音量；用户用音量键或
  ///   系统音量条改音量后，本地缓存会失真 ⇒ 会出现「音量为 0 时轻滑
  ///   直接跳到 100%」这类错位。原生监听后回推，Dart 侧保持一致。
  static void setSystemVolumeListener(SystemVolumeListener? listener) {
    _installSystemVolumeHandler();
    _systemVolumeListener = listener;
  }

  static void _installSystemVolumeHandler() {
    if (_systemVolumeHandlerInstalled) return;
    _systemVolumeHandlerInstalled = true;
    try {
      // ignore: unawaited_futures
      _systemChannel.setMethodCallHandler((call) async {
        if (call.method == 'onSystemVolumeChanged') {
          final args = call.arguments;
          if (args is Map) {
            final v = (args['volume'] as num?)?.toDouble();
            final max = (args['max'] as num?)?.toInt() ?? -1;
            if (v != null) {
              _systemVolumeListener?.call(v.clamp(0.0, 1.0), max);
            }
          }
        }
        return null;
      });
    } catch (e) {
      debugPrint('VolumeOhos: 系统音量监听注册失败: $e');
    }
  }

  /// 🔴 2026-11-03 新增：**系统媒体音量**通道（与应用音量通道分开）。
  ///
  /// 鸿蒙三方应用改系统媒体音量的公开通路只有 `AVVolumePanel.volumeLevel`
  /// （原生侧通过 AppStorage ↔ 常驻 PlatformView 桥接，见
  /// `ohos/entry/src/main/ets/plugins/VolumePanelPlugin.ets`）。
  static const MethodChannel _systemChannel = MethodChannel(
    'hain_tv/system_volume',
  );

  /// 读取当前系统媒体音量（0.0..1.0）。
  ///
  /// 读取失败时返回 [fallback]（默认 0.5），保证手势起点始终有可用值。
  static Future<double> get({double fallback = 0.5}) async {
    if (Platform.isOhos) {
      try {
        final v = await _channel.invokeMethod<num>('getVolume');
        if (v == null) return fallback;
        return v.toDouble().clamp(0.0, 1.0);
      } catch (e) {
        debugPrint('VolumeOhos: 鸿蒙读取音量失败: $e');
        return fallback;
      }
    }
    try {
      return (await VolumeController.instance.getVolume()).clamp(0.0, 1.0);
    } catch (e) {
      debugPrint('VolumeOhos: 读取音量失败: $e');
      return fallback;
    }
  }

  /// 设置系统媒体音量（[volume] 取 0.0..1.0）。
  ///
  /// 设置失败不应阻断手势交互，仅记录日志。
  static Future<void> set(double volume) async {
    final v = volume.clamp(0.0, 1.0);
    if (Platform.isOhos) {
      try {
        await _channel.invokeMethod<void>('setVolume', {'volume': v});
      } catch (e) {
        debugPrint('VolumeOhos: 鸿蒙设置音量失败: $e');
      }
      return;
    }
    try {
      await VolumeController.instance.setVolume(v);
    } catch (e) {
      debugPrint('VolumeOhos: 设置音量失败: $e');
    }
  }

  /// 🔴🔴 2026-11-04：写**系统媒体音量**（0.0..1.0）。
  ///
  /// 【通路】`hain_tv/system_volume.setSystemVolume` → 原生
  ///   `AudioManager.setVolume(AudioVolumeType.MEDIA, 档位)`（主通路，需
  ///   `ohos.permission.ACCESS_NOTIFICATION_POLICY`，三方可申请）
  ///   → 失败时回退 `AVVolumePanel.volumeLevel`（面板通路）。
  ///
  /// 【与 [set] 的区别】[set] 走 `setAppVolumePercentage`（应用级音量），
  ///   本工程 mpv 走 native OHAudio 自带输出 ⇒ 该路**静默失效**；
  ///   本方法才是真正改系统音量的通路。
  ///
  /// 【返回值] null 表示「平台不支持/调用异常」；否则返回原生回执
  ///   （含是否成功、实际走的通路、错误码），由调用方决定是否降级。
  static Future<SystemVolumeWriteResult?> setSystemVolume(double volume) async {
    final v = volume.clamp(0.0, 1.0);
    if (!Platform.isOhos) {
      // 非鸿蒙平台：直接用系统音量控制器（安卓/桌面）。
      try {
        await VolumeController.instance.setVolume(v);
        return SystemVolumeWriteResult.ok(method: 'volume_controller');
      } catch (e) {
        debugPrint('VolumeOhos: 设置系统音量失败: $e');
        return SystemVolumeWriteResult.failure('$e');
      }
    }
    try {
      final raw = await _systemChannel.invokeMapMethod<String, dynamic>(
        'setSystemVolume',
        {'volume': v},
      );
      if (raw == null) return SystemVolumeWriteResult.failure('原生无回执');
      return SystemVolumeWriteResult(
        ok: raw['ok'] == true,
        method: raw['method']?.toString() ?? '',
        error: raw['error']?.toString() ?? '',
        step: (raw['step'] as num?)?.toInt() ?? -1,
        max: (raw['max'] as num?)?.toInt() ?? -1,
      );
    } catch (e) {
      debugPrint('VolumeOhos: 鸿蒙设置系统音量失败: $e');
      return SystemVolumeWriteResult.failure('$e');
    }
  }

  /// 🔴 2026-11-03：读**系统媒体音量**（0.0..1.0）。
  ///
  /// 返回 `null` 表示「读不到」（读失败或平台不支持）⇒ 调用方应视为
  /// 「无法确认系统音量是否写进去了」。
  static Future<double?> getSystemVolume() async {
    if (!Platform.isOhos) {
      try {
        return (await VolumeController.instance.getVolume()).clamp(0.0, 1.0);
      } catch (e) {
        debugPrint('VolumeOhos: 读取系统音量失败: $e');
        return null;
      }
    }
    try {
      final v = await _systemChannel.invokeMethod<num>('getSystemVolume');
      if (v == null) return null;
      final level = v.toDouble();
      // 原生读不到时返回 -1 ⇒ 视为「读不到」。
      if (level < 0) return null;
      return level.clamp(0.0, 1.0);
    } catch (e) {
      debugPrint('VolumeOhos: 鸿蒙读取系统音量失败: $e');
      return null;
    }
  }
}

/// 系统音量写入回执（2026-11-04）。
///
/// 原生侧会回传：是否成功（ok）、实际走的通路（method）、错误描述（error）、
/// 换算出的设备档位（step）与最大档位（max）。
/// 调用方据此决定是否降级为「只调播放增益」。
class SystemVolumeWriteResult {
  const SystemVolumeWriteResult({
    required this.ok,
    this.method = '',
    this.error = '',
    this.step = -1,
    this.max = -1,
  });

  /// 成功构造。
  factory SystemVolumeWriteResult.ok({String method = '', int step = -1, int max = -1}) =>
      SystemVolumeWriteResult(ok: true, method: method, step: step, max: max);

  /// 失败构造。
  factory SystemVolumeWriteResult.failure(String error) =>
      SystemVolumeWriteResult(ok: false, error: error);

  /// 系统是否接受了这次写入。
  final bool ok;

  /// 实际生效的通路：`audioManager` / `panel(fallback)` / `volume_controller`。
  final String method;

  /// 失败时的错误描述（含原生错误码）。
  final String error;

  /// 换算出的设备档位（0..max）。
  final int step;

  /// 设备最大档位。
  final int max;

  @override
  String toString() =>
      'SystemVolumeWriteResult(ok=$ok, method=$method, step=$step/$max, error=$error)';
}
