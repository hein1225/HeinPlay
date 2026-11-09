import 'package:flutter/rendering.dart';

import 'package:flutter/widgets.dart';

/// 鸿蒙系统音量面板（原生 `AVVolumePanel` 的 PlatformView 封装）。
///
/// 【鸿蒙上如何改系统音量（2026-11-04 真机 hilog 校正）】
/// 三方应用改**系统媒体音量**有两条公开通路：
///   ① `AudioManager.setVolume(AudioVolumeType.MEDIA, step)`
///      ——需 `ohos.permission.ACCESS_NOTIFICATION_POLICY`
///      （availableLevel: normal ⇒ 三方可申请）；
///   ② `AVVolumePanel.volumeLevel`（@Prop，"Sets the device volume through
///      the volume panel."）。
///   ⚠️ ② 的生效前提是**音量面板被系统真正加载（即组件可见）**：
///      真机对照显示，原生 B 站手势调节时系统侧会出现
///      `VolumePanelEntry --> loadVolumePanel isShowView` +
///      `VolumePanelModel --> onVolumeChange, type 3 ...`；
///      而面板被 `Opacity(0)` 隐藏时，系统**从不** loadVolumePanel，
///      volumeLevel 变更被静默丢弃 ⇒ 手势音量完全无效。
///      ⇒ 因此手势调节音量时必须让本面板**真正可见**（原生 App 的音量条 HUD）。
///
/// 【本组件的两条用途】
///   ① 用户可见：控制栏点「系统音量」展开原生音量条，直接拖动改系统音量；
///   ② **常驻桥接**：播放页手势调音量时，Dart 通过
///      `hain_tv/system_volume.setSystemVolume` → 原生 `AppStorage` →
///      本组件的 `@StorageLink` → `AVVolumePanel.volumeLevel`。
///      本组件必须**一直挂在组件树里**（不可见时用 Opacity 0 隐藏），
///      否则手势写入无人接收。
///
/// 【与播放增益的关系】
/// 系统音量模式下，播放器流音量固定为 1.0（避免「系统音量 × 播放增益」双重衰减）；
/// 仅当原生明确报错时才降级为「只调播放增益」。
///
/// 【鸿蒙无 TV】
/// 官方文档曾写 AVVolumePanel「暂不支持 TV 设备」，但 `hain_tv_ohos` 是纯手机
/// 工程（无 TV flavor），该限制不适用。
class SystemVolumePanel extends StatelessWidget {
  const SystemVolumePanel({super.key, this.width = 300, this.height = 48});

  /// 面板宽度（逻辑像素）。
  final double width;

  /// 面板高度（逻辑像素）。
  final double height;

  /// 原生侧注册的 PlatformView 类型，与
  /// `entry/src/main/ets/plugins/VolumePanelPlugin.ets` 的 `VIEW_TYPE` 一致。
  static const String viewType = 'heinplay_volume_panel';

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: height,
      child: OhosView(
        viewType: viewType,
        // 半透明：面板只占自身区域，其余触摸穿透回播放页手势层。
        hitTestBehavior: PlatformViewHitTestBehavior.translucent,
      ),
    );
  }
}
