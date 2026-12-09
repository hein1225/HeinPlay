import { FlutterAbility, FlutterEngine, MethodChannel, MethodCall, MethodResult } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { MpvPlugin, setVideoRefreshEnabled } from '@mpv-ohos/mpv-arkts/MpvBridge';
import {
  VolumePanelPlugin,
  SYSTEM_VOLUME_KEY,
  readSystemVolumeNormalized,
  readSystemVolumeSteps,
  writeSystemVolumeByAudioManager
} from '../plugins/VolumePanelPlugin';
import common from '@ohos.app.ability.common';
import bundleManager from '@ohos.bundle.bundleManager';
import window from '@ohos.window';
import audio from '@ohos.multimedia.audio';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

/// 与安卓 MainActivity.kt 中 SPLASH_CHANNEL 完全一致的 channel 名。
/// Dart 侧 SplashScreen._notifyCoverReady 用同一名字调用，无需按平台分支。
const SPLASH_CHANNEL = 'hain_tv/splash';

/// eventHub 事件名。必须与 pages/Index.ets 中监听的名称严格一致。
/// EntryAbility 持有 FlutterEngine（能注册 channel），Index 页面持有
/// 「是否显示覆盖层」的 UI 状态，用 eventHub 在两者之间中转解耦。
const EVENT_SPLASH_COVER_READY = 'heinplay_splash_cover_ready';

/// 屏幕常亮通道。Dart 侧 ScreenWakeOhos 用同一名字调用。
/// 鸿蒙没有 wakelock_plus 的原生实现（仅 android/ios/web/win/linux/macos），
/// 故用原生 window.setWindowKeepScreenOn 实现；参数 { keep: bool }。
const SCREEN_WAKE_CHANNEL = 'hain_tv/screen_wake';

/// 🔴 2026-10-06 新增：应用级音量通道。
///
/// 【为什么需要它】Dart 侧手势音量用的是 `volume_controller` 插件，但该插件的
/// plugin.platforms **只有 android/ios/macos/linux/windows，没有 ohos**
/// （实测 volume_controller 3.5.0 的 pubspec 已确认）。于是鸿蒙上
/// `VolumeController.instance.setVolume()` 走的是**默认空实现** —— 只改了 Dart
/// 本地变量、不调用任何系统 API，表现为「音量提示条在动、实际音量不变」。
/// 安卓因有原生实现而正常，故鸿蒙需自建等价通道。
///
/// 【为什么用 setAppVolumePercentage 而非系统音量】
/// 鸿蒙当前 SDK（compatibleSdkVersion 6.1.0(23)）里 `AudioVolumeGroupManager`
/// **只有 getVolume* 读接口、没有 setVolume**（编译期已实测报错
/// "Property 'setVolume' does not exist on type 'AudioVolumeGroupManager'"）；
/// 旧版 `AudioVolumeManager.setVolume` 自 API 9 起已废弃且标注 @systemapi。
/// 系统音量写入属系统应用能力，三方应用不可用。
/// 因此改用 **应用级音量** `AudioVolumeManager.setAppVolumePercentage`
/// （0..100，Promise）：只调整本应用输出音量，三方应用可用，且对用户而言
/// 「滑动调音量生效」的体验一致。
///
/// 【语义】Dart 侧传 0..1 归一化音量；原生侧换算为 0..100 百分比。
const VOLUME_CHANNEL = 'hain_tv/volume';

/// 🔴 2026-11-03 新增：**系统媒体音量**通道（与应用音量通道分开）。
///
/// 【为什么分开】`hain_tv/volume` 的 setVolume 走 `setAppVolumePercentage`
///   （应用级音量，本工程 mpv 走 native OHAudio 输出 ⇒ 静默失效）；
///   而系统媒体音量只能通过 `AVVolumePanel.volumeLevel` 写入，
///   需要独立的 AppStorage 桥 ⇒ 独立 channel，避免同名 channel 的
///   handler 互相覆盖（flutter_ohos 的 MethodChannel 按名字存 handler）。
const SYSTEM_VOLUME_CHANNEL = 'hain_tv/system_volume';

/// 🔴 2026-10-31 新增：本地视频选择通道。
///
/// 【用途】让用户在**无服务器**（游客态）下也能添加本机视频文件并播放。
///   本应用为单机使用工具，不接入任何第三方服务，本地媒体是核心能力之一。
///
/// 【实现】用系统 DocumentViewPicker 让用户从「文件管理」中选一个视频文件，
///   选中后把文件**复制到应用私有目录**（filesDir/local_media/），
///   再把沙箱内绝对路径回传给 Dart —— 这样播放器（AVPlayer / mpv）
///   可以直接按普通文件路径读取，不依赖任何临时授权或第三方库。
///
/// 【为什么不申请 READ_IMAGEVIDEO 等媒体权限】
///   系统文件选择器对用户明确选中的单个文件授予一次性访问权，
///   本应用不需要长期读取相册/媒体库，因此不申请任何媒体读取权限，
///   也就不需要在隐私政策里声明敏感权限（保持单机工具的最小权限面）。
const LOCAL_MEDIA_CHANNEL = 'hain_tv/local_media';

/// 🔴🔴 2026-11-30 新增：**视频播放期屏幕刷新率通道**。
///
/// 【为什么需要】
///   本机面板硬件 120Hz，但 Flutter 引擎的 vsync 投票在**无触摸**时恒定落到
///   60Hz 分支（引擎源码 ohos_vsync_voting_mgr.cpp:314：
///   `touch_voting == FPS_NO_VOTING → FPS_60 → break`，
///   这一条**早于** platformview 的 120Hz 分支）。
///   于是播放页（无论 AVPlayer 还是 mpv）里，视频纹理都被 Flutter 以 60Hz 采样：
///   24fps 源每帧占 2.5 个采样槽（2-3-2-3 交替）⇒ 3:2 judder，
///   观感就是用户说的「播放视频帧数有问题、不流畅」。
///   24fps 源在 120Hz 下每帧正好占 5 个槽 ⇒ 完全均匀 ⇒ 无 judder。
///
/// 【怎么做到】
///   引擎暴露了 `LTPODispatchHighFrameRate()`（flutter_ohos 的 FlutterNapi）：
///   它内部等价于「投一次 touch-up 票」，从而让投票走 120Hz 分支。
///   但 touch 票会在 3 秒后被引擎回收（TOUCH_UP_MILLIS_TIME_OUT_FPS_60），
///   所以这里**周期性重投**，让播放期间一直维持 120Hz。
///
/// 【与 mpv 的关系】
///   mpv 的 vsync 栅格必须与合成节奏同频，否则会重演 2026-10-28 的
///   「mpv 以为 120Hz、合成器仍 60Hz」错位（vsync-ratio 冲到 20、A/V 失同步）。
///   故这里调用同一个 `setVideoRefreshEnabled()` 开关把 mpv 侧一起切到 120Hz，
///   **两侧由同一次开关动作驱动**，不会出现单边错位。
///
/// 【参数】方法 setVideoRefreshRate，参数 { fps: number }（120 或 60）。
const VIDEO_REFRESH_CHANNEL = 'hain_tv/video_refresh';

/// 🔴🔴 2026-12-01 新增：**应用信息**通道（版本号 / 构建号）。
///
/// 【为什么需要】
///   `package_info_plus` 在鸿蒙上**没有原生实现**（其 plugin.platforms
///   不含 ohos），于是 `PackageInfo.fromPlatform()` 抛 `MissingPluginException`
///   —— 真机 hilog 2026-12-01 12:34 实锤：
///     `AppInfoService 初始化失败: MissingPluginException(No implementation found for method getAll on channel plugins.flutter.io/package_info)`
///   ⇒ 版本号只能落到**兜底常量** `_fallbackVersion = '1.4.1'`。
///   后果：改版本号后鸿蒙包显示的仍是旧版本（且各端版本号会悄悄漂移）。
///
/// 【实现】
///   原生用 `bundleManager.getBundleInfoForSelfSync` 直接读当前包的
///   `versionName` / `versionCode`，经 MethodChannel 回给 Dart。
///
/// 【参数】无参调用 `getAppInfo`，返回 { versionName: string, versionCode: number }。
const APP_INFO_CHANNEL = 'hain_tv/app_info';

/// 日志导出通道（2026-12-03）。Dart 侧 OtherSettingsPage 用同一名字调用。
/// 方法：exportLog({srcPath, fileName}) → 弹系统保存选择器，把日志复制到用户选的文件夹。
const LOG_EXPORT_CHANNEL = 'hain_tv/log_export';

export default class EntryAbility extends FlutterAbility {
  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    GeneratedPluginRegistrant.registerWith(flutterEngine)

    // ── mpv 播放内核注册（2026-09-30 新增）────────────────────────────
    //
    // ⚠️ 必须在这里注册，不能写进 GeneratedPluginRegistrant.ets：
    //    该文件由 `flutter build hap` 依据 pubspec.yaml 的 plugins 自动生成
    //    （文件头即写着 "Generated file. Do not edit."），手工加的注册会被
    //    下次构建直接覆盖掉。
    //    mpv-arkts 是原生 har 模块（不是 Flutter 插件，无 pubspec 声明），
    //    因此只能在此手动注册。
    //
    // MpvPlugin 负责：
    //   1) 注册 PlatformView 工厂（viewType = 'heinplay_mpv'）
    //   2) 建立控制通道 hain_tv/mpv（Dart 侧 MpvBackend 按 viewId 路由调用）
    //   3) 每个视图建立独立事件通道 hain_tv/mpv_events_<viewId>
    flutterEngine.getPlugins()?.add(new MpvPlugin());

    // ── 系统音量面板注册（2026-11-03 新增）─────────────────────────
    //
    // 【为什么需要】鸿蒙 NEXT 三方应用**无法程序化写系统媒体音量**
    //   （AudioVolumeManager 只有读接口 + setAppVolumePercentage 应用音量；
    //    AudioVolumeGroupManager 无 setVolume；AudioManager.setVolume 已废弃
    //    且需系统级权限）。官方唯一能让用户改**系统**音量的通路是
    //    `AVVolumePanel` —— 用户拖动它，系统才真正写入音量。
    //   故把该组件挂成 PlatformView（viewType = 'heinplay_volume_panel'），
    //   由 Dart 侧播放页嵌入，用户在应用内即可拖动系统音量条。
    //
    // ⚠️ 与 mpv 插件同理：不能写进 GeneratedPluginRegistrant.ets
    //    （该文件由 flutter build hap 自动生成，手工注册会被覆盖）。
    flutterEngine.getPlugins()?.add(new VolumePanelPlugin());

    // ── 启动封面交接通道（2026-09-28 新增，修复「打开先闪全屏大图标」）──────
    //
    // 对齐安卓 MainActivity.kt 的 SPLASH_CHANNEL 处理：
    //   Dart 侧「Flutter 封面已解码完成」→ 原生移除全屏启动封面覆盖层。
    //
    // 鸿蒙侧多一步 eventHub 中转，原因见 Index.ets 顶部说明：
    // 覆盖层的显示状态归 Index 页面（@State），而 channel 必须挂在引擎上。
    //
    // ⚠️ result.success(null) 绝不能漏：flutter_ohos 引擎的 PlatformChannel.ets
    // 就有因漏掉 success 导致 Dart 侧 await 永久挂起的先例
    // （SystemChrome.setEnabledSystemUIMode，见 main_ohos.dart 注释）。
    // 这里即使 Dart 侧不 await，也按规范回执。
    const splashChannel = new MethodChannel(flutterEngine.dartExecutor, SPLASH_CHANNEL);

    splashChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'coverReady') {
          const ctx = this.context as common.UIAbilityContext;
          ctx.eventHub.emit(EVENT_SPLASH_COVER_READY);
          console.info('[HeinPlay] 收到 coverReady，已通知 Index 移除启动封面');
          result.success(null);
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 屏幕常亮通道 ───────────────────────────────────────────────
    //
    // 鸿蒙上 wakelock_plus 无原生实现（只覆盖 android/ios/web/win/linux/macos），
    // 其 enable() 在 ohos 会抛 PlatformException 失败，屏幕不会常亮。
    // 这里用原生 window.setWindowKeepScreenOn 实现。
    //
    // ⚠️ result.success(null) 必须回执（见上方 SPLASH_CHANNEL 注释，
    //   漏 success 会让 Dart 侧 await 永久挂起）。
    const wakeChannel = new MethodChannel(flutterEngine.dartExecutor, SCREEN_WAKE_CHANNEL);

    wakeChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'setKeepScreenOn') {
          const keep: boolean = call.argument('keep') as boolean;
          const ctx = this.context as common.UIAbilityContext;
          window.getLastWindow(ctx).then((win) => {
            return win.setWindowKeepScreenOn(keep);
          }).then(() => {
            console.info(`[HeinPlay] setWindowKeepScreenOn(${keep}) 成功`);
            result.success(null);
          }).catch((err: Error) => {
            console.error(`[HeinPlay] setWindowKeepScreenOn(${keep}) 失败: ${err}`);
            result.error('KEEP_SCREEN_ON_FAILED', err?.message ?? 'unknown', null);
          });
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 本地视频选择通道（2026-10-31 新增）────────────────────────
    //
    // 方法：
    //   pickVideo  → 弹出系统文件选择器，选中视频后复制进沙箱，
    //                 返回 { path, name, size }；用户取消返回 null。
    //   deleteFile → 删除沙箱内已复制的视频文件（参数 path）。
    //
    // ⚠️ result.success(null) / result.error(...) 必须回执，
    //    漏掉回执会让 Dart 侧 await 永久挂起（见上方 SPLASH_CHANNEL 注释）。
    const localMediaChannel = new MethodChannel(flutterEngine.dartExecutor, LOCAL_MEDIA_CHANNEL);

    localMediaChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'pickVideo') {
          const ctx = this.context as common.UIAbilityContext;
          const docPicker = new picker.DocumentViewPicker();
          const options: picker.DocumentSelectOptions = {
            maxSelectNumber: 1,
            fileSuffixFilters: ['Video|.mp4,.mkv,.mov,.avi,.ts,.flv,.wmv,.webm,.m4v,.3gp,.rmvb']
          };
          docPicker.select(options).then((uris: string[]) => {
            if (!uris || uris.length === 0) {
              result.success(null);
              return;
            }
            const uri = uris[0];
            // 取文件名（URI 末段，可能带百分号编码）
            let rawName = uri.substring(uri.lastIndexOf('/') + 1);
            let fileName = 'local_video.mp4';
            try {
              fileName = decodeURIComponent(rawName);
            } catch (e) {
              fileName = rawName;
            }
            if (!fileName || fileName.length === 0) {
              fileName = 'local_video.mp4';
            }
            try {
              const dir = `${ctx.filesDir}/local_media`;
              if (!fs.accessSync(dir)) {
                fs.mkdirSync(dir, true);
              }
              // 加时间戳避免同名覆盖
              const stamp = Date.now();
              const destPath = `${dir}/${stamp}_${fileName}`;
              const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
              try {
                fs.copyFileSync(src.fd, destPath, 0);
              } finally {
                fs.closeSync(src);
              }
              const stat = fs.statSync(destPath);
              console.info(`[HeinPlay] 已复制本地视频到沙箱: ${destPath}`);
              result.success({ path: destPath, name: fileName, size: stat.size });
            } catch (err) {
              const e = err as Error;
              console.error(`[HeinPlay] 复制本地视频失败: ${e?.message ?? e}`);
              result.error('COPY_LOCAL_VIDEO_FAILED', e?.message ?? 'unknown', null);
            }
          }).catch((err: Error) => {
            // 用户取消选择也走这里（Picker 取消会 reject）
            console.info(`[HeinPlay] 用户取消选择本地视频: ${err?.message ?? err}`);
            result.success(null);
          });
        } else if (call.method === 'deleteFile') {
          const path = call.argument('path') as string;
          try {
            if (path && fs.accessSync(path)) {
              fs.unlinkSync(path);
            }
            result.success(null);
          } catch (err) {
            const e = err as Error;
            console.error(`[HeinPlay] 删除本地视频失败: ${e?.message ?? e}`);
            result.success(null);
          }
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 应用级音量通道（2026-10-06 新增）────────────────────────────
    //
    // 修复「鸿蒙播放页右侧上下滑动调音量只显示提示、实际不生效」：
    // volume_controller 插件无 ohos 实现，这里用 @ohos.multimedia.audio 补上。
    //
    // 两个方法：
    //   · getVolume → 返回 0..1 归一化当前应用音量（供手势起点读取）
    //   · setVolume → 入参 0..1，换算为 0..100 百分比后设置应用音量
    //
    // ⚠️ 全部走 Promise 回执，绝不能漏 success/error（漏了 Dart 侧 await 永久挂起，
    //    与本文件其它通道同一教训）。
    const volumeChannel = new MethodChannel(flutterEngine.dartExecutor, VOLUME_CHANNEL);

    volumeChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'getVolume') {
          try {
            const am: audio.AudioManager = audio.getAudioManager();
            am.getVolumeManager().getAppVolumePercentage().then((pct: number) => {
              // 0..100 → 0..1
              result.success(pct / 100.0);
            }).catch((err: Error) => {
              console.error(`[HeinPlay] getVolume 失败: ${err?.message ?? err}`);
              result.error('GET_VOLUME_FAILED', err?.message ?? 'unknown', null);
            });
          } catch (err) {
            const e = err as Error;
            console.error(`[HeinPlay] getVolume 异常: ${e?.message ?? e}`);
            result.error('GET_VOLUME_FAILED', e?.message ?? 'unknown', null);
          }
        } else if (call.method === 'setVolume') {
          const v: number = (call.argument('volume') as number) ?? 0;
          try {
            const clamped = v < 0 ? 0 : (v > 1 ? 1 : v);
            const pct = clamped * 100.0;
            const am: audio.AudioManager = audio.getAudioManager();
            am.getVolumeManager().setAppVolumePercentage(pct).then(() => {
              result.success(null);
            }).catch((err: Error) => {
              console.error(`[HeinPlay] setVolume(${v}) 失败: ${err?.message ?? err}`);
              result.error('SET_VOLUME_FAILED', err?.message ?? 'unknown', null);
            });
          } catch (err) {
            const e = err as Error;
            console.error(`[HeinPlay] setVolume(${v}) 异常: ${e?.message ?? e}`);
            result.error('SET_VOLUME_FAILED', e?.message ?? 'unknown', null);
          }
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 系统音量通道（2026-11-03 新增）─────────────────────────────────
    //
    // 【为什么单独开一个通道】上面的 setVolume 走的是 `setAppVolumePercentage`，
    //   那是**应用级音量**：本工程 mpv 走 native OHAudio 自带输出
    //   （volumeMode 非 APP_INDIVIDUAL）⇒ 调用成功但**音量纹丝不动**（静默失效）。
    //
    // 【这里的通路】鸿蒙三方应用能改**系统媒体音量**的公开通路只有
    //   `AVVolumePanel.volumeLevel`（SDK 原文："Sets the device volume through
    //   the volume panel."，@Prop，@since 12）。
    //   本工程把 AVVolumePanel 挂成常驻 PlatformView（见 VolumePanelPlugin.ets），
    //   用 AppStorage 做「Dart → ArkUI 组件」的数据桥：
    //     Dart setSystemVolume → AppStorage.setAndProp → @StorageLink →
    //     AVVolumePanel.volumeLevel 变化 ⇒ 系统音量被真正改写。
    //
    // 【方法】
    //   · setSystemVolume → 入参 0..1，写入 AppStorage（立即返回 true）
    //   · getSystemVolume → 读系统媒体流当前档位，归一化 0..1 返回
    //     （读不到返回 -1，Dart 侧据此判定「本机读不到系统音量」⇒ 降级）
    //
    // ⚠️ 与本文件其它通道同一教训：必须回执，绝不能漏 success/error。
    const systemVolumeChannel = new MethodChannel(flutterEngine.dartExecutor, SYSTEM_VOLUME_CHANNEL);

    systemVolumeChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'setSystemVolume') {
          const v: number = (call.argument('volume') as number) ?? 0;
          const clamped = v < 0 ? 0 : (v > 1 ? 1 : v);
          // 🔴🔴 2026-11-04 改为主通路：`AudioManager.setVolume(MEDIA, step)`。
          //   上一轮只走 AppStorage → AVVolumePanel.volumeLevel，真机实测系统音量
          //   **完全没变**（系统侧无任何 onVolumeChange 记录）⇒ 官方所说
          //   「改变 volumeLevel 触发音量面板才生效」在三方应用内不成立。
          //   本次同时保留 AVVolumePanel 路径作为**备选**（面板可见时可能生效）。
          const steps = readSystemVolumeSteps();
          const max = steps[1] > 0 ? steps[1] : 15;
          let step = Math.round(clamped * max);
          if (step < 0) {
            step = 0;
          }
          if (step > max) {
            step = max;
          }
          writeSystemVolumeByAudioManager(step).then((r: string) => {
            const ok = r === 'ok';
            let method = 'audioManager';
            // 🔴🔴 2026-11-04：无论主路成不成功，都同步一次 AppStorage，
            //   让常驻的 AVVolumePanel 的 volumeLevel 跟随（面板可见时，
            //   系统会真正加载音量面板 ⇒ 这是原生 B 站手势能改系统音量的机制）。
            try {
              AppStorage.setAndProp(SYSTEM_VOLUME_KEY, clamped);
            } catch (e) {
              console.warn(`[HeinPlay] 同步 AppStorage 音量失败: ${(e as Error)?.message ?? e}`);
            }
            if (!ok) {
              method = 'panel(fallback)';
            }
            console.info(`[HeinPlay] setSystemVolume(${clamped}) step=${step}/${max} 主路=${r} 实际=${method}`);
            result.success({
              ok: ok,
              method: method,
              error: ok ? '' : r,
              step: step,
              max: max
            });
          }).catch((err: Error) => {
            const e = err;
            console.error(`[HeinPlay] setSystemVolume(${v}) 异常: ${e?.message ?? e}`);
            result.error('SET_SYSTEM_VOLUME_FAILED', e?.message ?? 'unknown', null);
          });
        } else if (call.method === 'getSystemVolume') {
          try {
            const level = readSystemVolumeNormalized();
            console.info(`[HeinPlay] getSystemVolume => ${level}`);
            result.success(level);
          } catch (err) {
            const e = err as Error;
            console.error(`[HeinPlay] getSystemVolume 失败: ${e?.message ?? e}`);
            result.error('GET_SYSTEM_VOLUME_FAILED', e?.message ?? 'unknown', null);
          }
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 系统音量变化监听（2026-11-04 新增）──────────────────────────
    //
    // 【为什么需要】手势起点必须等于**当前真实系统音量**，否则会出现
    //   「系统音量为 0，轻滑一下直接跳到 100%」这类错位（真机反馈）。
    //   仅靠「页面加载时读一次」不够：用户随时可能用音量键 / 系统音量条
    //   改音量，本应用的缓存会失真。
    //
    // 【做法】`AudioVolumeManager.on('volumeChange')`（@since 9，公开 API）监听
    //   音量变化；**不直接信任事件里的数值**（该事件的 volume 字段在部分
    //   版本是百分比、部分是档位，口径不一致），而是收到事件后**重新读一次
    //   真实档位**再归一化，回推给 Dart（method: onSystemVolumeChanged）。
    //
    // ⚠️ 回推失败（通道未就绪）不应抛异常打断播放，只记日志。
    try {
      const am: audio.AudioManager = audio.getAudioManager();
      // ⚠️ `volumeChange` 事件挂在 **AudioVolumeManager**（am.getVolumeManager()）上，
      //   不是 AudioManager（后者只有 audioSceneChange / deviceChange）。
      am.getVolumeManager().on('volumeChange', (ev: audio.VolumeEvent) => {
        try {
          if (!ev || ev.volumeType !== audio.AudioVolumeType.MEDIA) {
            return;
          }
          const steps = readSystemVolumeSteps();
          if (steps[0] < 0) {
            return;
          }
          const max = steps[1] > 0 ? steps[1] : 15;
          const normalized = Math.min(1.0, Math.max(0.0, steps[0] / max));
          console.info(`[HeinPlay] 系统音量变化 → level=${steps[0]}/${max} (${normalized})`);
          systemVolumeChannel.invokeMethod('onSystemVolumeChanged', {
            volume: normalized,
            max: max,
            step: steps[0]
          });
        } catch (e) {
          console.warn(`[HeinPlay] 处理音量变化事件失败: ${(e as Error)?.message ?? e}`);
        }
      });
      console.info('[HeinPlay] 已注册系统音量变化监听 volumeChange');
    } catch (err) {
      console.warn(`[HeinPlay] 注册音量变化监听失败（不影响主功能）: ${(err as Error)?.message ?? err}`);
    }

    // ── 视频播放期屏幕刷新率通道（2026-11-30 新增）──────────────────
    //
    // 【作用】让 Flutter 合成器在播放期间真的跑 120Hz，从而消除
    //   24fps 源在 60Hz 采样下的 3:2 judder（详见 VIDEO_REFRESH_CHANNEL 注释）。
    //
    // 【实现要点】
    //   ① 引擎的 `LTPODispatchHighFrameRate()` 相当于投一次「touch-up」票，
    //      使投票走 120Hz 分支；但该票 3 秒后被引擎回收，
    //      故这里用一个 2 秒的定时器**持续重投**，播放期间维持 120Hz。
    //   ② 同一时刻调用 mpv 侧的 `setVideoRefreshEnabled(true)`，
    //      让 mpv 的 vsync 栅格与合成器同频（120Hz），避免单边错位。
    //
    // 【回执】必须 success，否则 Dart 侧 await 永久挂起（本文件既有教训）。
    const videoRefreshChannel = new MethodChannel(flutterEngine.dartExecutor, VIDEO_REFRESH_CHANNEL);
    let highFpsTimer: number = -1;

    this.stopVideoRefreshTimer = (): void => {
      if (highFpsTimer >= 0) {
        clearInterval(highFpsTimer);
        highFpsTimer = -1;
      }
    };

    const startHighFpsTimer = (): void => {
      this.stopVideoRefreshTimer();
      highFpsTimer = setInterval(() => {
        try {
          flutterEngine.getFlutterNapi()?.LTPODispatchHighFrameRate();
        } catch (e) {
          console.warn(`[HeinPlay] 请求 120Hz 失败: ${(e as Error)?.message ?? e}`);
        }
      }, 2000);
      console.info('[HeinPlay] 已启动 120Hz 刷新率请求（每 2s 重投一次）');
    };

    videoRefreshChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'setVideoRefreshRate') {
          const fps: number = (call.argument('fps') as number) ?? 60;
          const wantHigh = fps >= 120;
          // mpv 侧先切（栅格），再切合成器；顺序反了会出现短暂的错位窗口。
          setVideoRefreshEnabled(wantHigh);
          if (wantHigh) {
            startHighFpsTimer();
          } else {
            this.stopVideoRefreshTimer();
          }
          console.info(`[HeinPlay] 视频刷新率切换 → ${fps}Hz`);
          result.success(null);
        } else {
          result.notImplemented();
        }
      }
    });

    // ── 应用信息通道（2026-12-01 新增）──────────────────────────────
    //
    // 【为什么需要】`package_info_plus` 在鸿蒙上**没有原生实现**
    //   （其 plugin.platforms 不含 ohos）⇒ `PackageInfo.fromPlatform()` 抛
    //   `MissingPluginException`（真机 hilog 2026-12-01 12:34 实锤：
    //   `AppInfoService 初始化失败: MissingPluginException(...)`）
    //   ⇒ 版本号只能落到兜底常量 ⇒ 改版本号后鸿蒙包显示的仍是旧版本。
    //
    // 【实现】用 bundleManager 直接读当前包的 versionName / versionCode。
    //
    // 【回执】必须 success/error，不能既不 success 也不 error
    //   —— 否则 Dart 侧 await 永久挂起（见本文件既有教训）。
    const appInfoChannel = new MethodChannel(flutterEngine.dartExecutor, APP_INFO_CHANNEL);
    appInfoChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method === 'getAppInfo') {
          try {
            const info = bundleManager.getBundleInfoForSelfSync(
              bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
            );
            console.info(`[HeinPlay] 应用信息: versionName=${info.versionName} versionCode=${info.versionCode}`);
            result.success({
              versionName: info.versionName,
              versionCode: info.versionCode
            });
          } catch (e) {
            console.warn(`[HeinPlay] 读取应用信息失败: ${(e as Error)?.message ?? e}`);
            result.error('APP_INFO_FAILED', `${(e as Error)?.message ?? e}`, null);
          }
        } else {
          result.notImplemented();
        }
      }
    });

    this.setupLogExportChannel(flutterEngine);
  }

  /**
   * ── 日志导出通道（2026-12-03 新增）──────────────────────────────────
   *
   * 【为什么需要】
   * 鸿蒙移动版的日志落在 `getExternalStorageDirectory()/app_logs/`
   * （见 `lib/utils/app_logger.dart` 的 ohos 分支），路径形如
   * `/storage/Users/currentUser/...`。该目录虽然「用户可见」，但鸿蒙文件
   * 管理器不给三方应用直接写入**其它**目录的权限，用户想把日志挪到
   * 「下载」或自建文件夹时无从下手 —— 设置页只显示了路径，没有任何导出动作。
   *
   * 【本通道】
   *   · `exportLog` 入参 `{ srcPath, fileName }`，弹系统
   *     `DocumentViewPicker.save()` 让用户在文件管理里**任选文件夹**，
   *     再把沙箱里的日志文件复制过去。返回 `{ ok, uri, name }`；
   *     用户取消返回 `{ ok: false, cancelled: true }`（不是 error，
   *     避免 Dart 侧把「用户主动取消」当失败弹红条）。
   *
   * 【为什么不自己拼 URI 直接写】
   * 鸿蒙的媒体/文件库（photoAccessHelper / fileIo on user file URI）都要
   * 走系统授权后的 URI，绕开 Picker 自己拼 `file://media/...` 会因无权限
   * 直接抛 13900001。故唯一合规通路就是 Picker 拿 URI 再 copyFileSync。
   *
   * ⚠️ 与本文件其它通道同一教训：必须回执，绝不能漏 success/error，
   *    否则 Dart 侧 await 永久挂起。
   */
  private setupLogExportChannel(flutterEngine: FlutterEngine): void {
    const logExportChannel = new MethodChannel(flutterEngine.dartExecutor, LOG_EXPORT_CHANNEL);
    logExportChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        if (call.method !== 'exportLog') {
          result.notImplemented();
          return;
        }
        const srcPath = (call.argument('srcPath') as string) ?? '';
        let fileName = (call.argument('fileName') as string) ?? '';
        if (fileName.length === 0) {
          fileName = 'hain_tv_log.txt';
        }
        if (srcPath.length === 0 || !fs.accessSync(srcPath)) {
          console.warn(`[HeinPlay] 导出日志失败: 源文件不存在 ${srcPath}`);
          result.error('LOG_SOURCE_MISSING', `日志文件不存在: ${srcPath}`, null);
          return;
        }
        const ctx = this.context as common.UIAbilityContext;
        const docPicker = new picker.DocumentViewPicker(ctx);
        const options: picker.DocumentSaveOptions = {
          newFileNames: [fileName],
          fileSuffixChoices: ['日志文件|.log,.txt']
        };
        docPicker.save(options).then((uris: string[]) => {
          if (!uris || uris.length === 0) {
            console.info('[HeinPlay] 用户取消导出日志');
            result.success({ ok: false, cancelled: true, uri: '', name: '' });
            return;
          }
          const uri = uris[0];
          try {
            // Picker 会先创建一个空文件并返回其 URI，直接覆盖写入即可。
            const dest = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
            try {
              fs.copyFileSync(srcPath, dest.fd);
            } finally {
              fs.closeSync(dest);
            }
            const stat = fs.statSync(uri);
            console.info(`[HeinPlay] 导出日志成功: ${uri} 大小=${stat.size}`);
            result.success({ ok: true, cancelled: false, uri: uri, name: fileName, size: stat.size });
          } catch (err) {
            const e = err as Error;
            const code = (e as BusinessError)?.code ?? -1;
            console.error(`[HeinPlay] 复制日志失败 code=${code}: ${e?.message ?? e}`);
            result.error('LOG_EXPORT_FAILED', `${code}:${e?.message ?? e}`, null);
          }
        }).catch((err: Error) => {
          // 用户取消选择同样走 reject，按「取消」而非「失败」处理。
          console.info(`[HeinPlay] 导出日志 Picker 取消/异常: ${err?.message ?? err}`);
          result.success({ ok: false, cancelled: true, uri: '', name: '' });
        });
      }
    });
  }

  /** 页面销毁时停掉高刷定时器（避免后台继续投票）。 */
  onDestroy(): void {
    this.stopVideoRefreshTimer();
    super.onDestroy();
  }

  /** 停止高刷定时器（由 configureFlutterEngine 里的闭包赋值）。 */
  private stopVideoRefreshTimer: () => void = (): void => {};
}
