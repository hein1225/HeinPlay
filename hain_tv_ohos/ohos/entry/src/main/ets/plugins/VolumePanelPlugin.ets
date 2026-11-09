/**
 * HeinPlay 鸿蒙系统音量面板（PlatformView）+ **系统音量写入通道**
 *
 * 【背景：为什么需要它】
 * 鸿蒙 NEXT 上三方应用能改**系统媒体音量**的公开通路只有一条：`AVVolumePanel`。
 * SDK 权威原文（@ohos.multimedia.avVolumePanel.d.ets，@since 12）：
 *   · `volumeLevel` 是 @Prop，文档写 "Sets the device volume through the volume panel."
 *     ⇒ **父级改变该 Prop 即写入系统音量**（不是「初始档位」那么简单）。
 *   · 其余 API 均不可用：
 *     - `AudioVolumeManager.setVolume` 自 API 9 起废弃且 @systemapi，
 *       需 ohos.permission.ACCESS_NOTIFICATION_POLICY（三方拿不到）
 *     - `AudioVolumeGroupManager` 只有 get*，无 setVolume
 *     - `setAppVolumePercentage` 只作用于 volumeMode == APP_INDIVIDUAL 的
 *       AudioRenderer（本工程 mpv 走 native OHAudio 自带输出 ⇒ 调用成功但无效）
 *
 * 【写入通路（本次新增）】
 * Dart 播放页手势 → `hain_tv/volume.setSystemVolume` → 本文件的
 * `AppStorage.setAndProp(SYSTEM_VOLUME_KEY, level)` → 常驻挂载的
 * `VolumePanelComponent` 的 `@StorageLink` 自动同步 →
 * `AVVolumePanel.volumeLevel` 变化 ⇒ **系统音量真的被改写**。
 *
 * 【为什么要常驻挂载】
 * `@StorageLink` 只在组件**存在于组件树**时才会把变更同步给 AVVolumePanel。
 * 若面板只在用户点开时才创建，手势写入将无人接收 ⇒ 系统音量不动。
 * 故播放页把面板**常驻挂载**（不可见时用 Opacity 0 + IgnorePointer 隐藏），
 * 可见性只影响透明度，不影响组件存活 ⇒ 手势写系统音量始终有效。
 *
 * 【档位换算】
 * SDK 明确："The value should be between minimum and maximum current device
 * volume, otherwise it will be discarded." ⇒ 传给 AVVolumePanel 的必须是
 * **设备档位整数**（0..max），不是 0..1 归一化值。
 * 故 AppStorage 里存归一化值（0..1，便于 Dart 侧），本组件负责换算成档位。
 *
 * 【与播放增益的关系】
 * 系统音量模式下，播放器流音量固定为 1.0（避免「系统音量 × 播放增益」双重衰减）；
 * 若系统音量在本机写不进（读回校验失败），自动降级为「只调播放增益」。
 *
 * 【鸿蒙无 TV】
 * 官方文档曾写 AVVolumePanel「暂不支持 TV 设备」，但本工程 hain_tv_ohos 是
 * 纯手机工程（无 TV flavor），该限制不影响本组件。
 */

import PlatformView, { Params } from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformView';
import PlatformViewFactory from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformViewFactory';
import PlatformViewRegistry from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformViewRegistry';
import { FlutterPlugin, FlutterPluginBinding, StandardMessageCodec } from '@ohos/flutter_ohos';
import { audio, AVVolumePanel } from '@kit.AudioKit';
import common from '@ohos.app.ability.common';

const VIEW_TYPE = 'heinplay_volume_panel';

const LOG_TAG = 'HeinPlayVolumePanel';

/**
 * AppStorage 键：系统媒体音量（归一化 0..1）。
 *
 * Dart 侧通过 `hain_tv/volume.setSystemVolume` 写入本键；
 * `VolumePanelComponent` 用 `@StorageLink` 订阅本键。
 */
export const SYSTEM_VOLUME_KEY: string = 'heinplay_system_volume';

/**
 * 读系统媒体音量档位（多源探测）。
 *
 * 【为什么要多源】上一轮只读 `getVolumeByStream(STREAM_USAGE_MEDIA)`，
 * 真机恒返回 0（该 usage 与系统音量条控制的流并不对应）⇒ 读回校验误判
 * 「系统音量写不进」而降级。系统音量条控制的是 **AudioVolumeType.MEDIA
 * （枚举值 3）**，与系统日志 `VolumePanelModel --> onVolumeChange, type 3`
 * 一致，须用音量组管理器读。
 *
 * 依次尝试：① 音量组 `getVolumeGroupManagerSync(DEFAULT_VOLUME_GROUP_ID)
 * .getVolumeSync(AudioVolumeType.MEDIA)`（首选，同口径）② STREAM_USAGE_MEDIA
 * ③ STREAM_USAGE_MUSIC。取第一个 > 0 的当前档位；最大档位同理。
 *
 * @returns [当前档位, 最大档位]；全部读不到返回 [-1, -1]。
 */
export function readSystemVolumeSteps(): number[] {
  let cur: number = -1;
  let max: number = -1;
  let source: string = 'none';
  try {
    const am = audio.getAudioManager();
    const vm = am.getVolumeManager();
    try {
      const gm = vm.getVolumeGroupManagerSync(audio.DEFAULT_VOLUME_GROUP_ID);
      const g = gm.getVolumeSync(audio.AudioVolumeType.MEDIA);
      const gmax = gm.getMaxVolumeSync(audio.AudioVolumeType.MEDIA);
      if (gmax > 0) {
        max = gmax;
      }
      // 🔴🔴 2026-11-04 修正：**0 是合法档位**（用户把系统音量调到 0）。
      //   上一版用 `if (g > 0)` 判定有效性 ⇒ 音量 0 时返回 -1（"读不到"）
      //   ⇒ Dart 侧手势起点退化为 1.0 ⇒ 轻滑即 100%。
      //   正确口径：>= 0 即有效（-1 才表示异常/不可读）。
      if (g >= 0) {
        cur = g;
        source = 'group/MEDIA';
      }
    } catch (e) {
      console.warn(`[${LOG_TAG}] 音量组读取失败: ${(e as Error)?.message ?? e}`);
    }
    if (cur < 0) {
      try {
        const v = vm.getVolumeByStream(audio.StreamUsage.STREAM_USAGE_MEDIA);
        if (v > 0) {
          cur = v;
          source = 'stream/MEDIA';
        }
      } catch (e) {
        console.warn(`[${LOG_TAG}] STREAM_USAGE_MEDIA 读取失败: ${(e as Error)?.message ?? e}`);
      }
    }
    if (cur < 0) {
      try {
        const v = vm.getVolumeByStream(audio.StreamUsage.STREAM_USAGE_MUSIC);
        if (v > 0) {
          cur = v;
          source = 'stream/MUSIC';
        }
      } catch (e) {
        console.warn(`[${LOG_TAG}] STREAM_USAGE_MUSIC 读取失败: ${(e as Error)?.message ?? e}`);
      }
    }
    if (max <= 0) {
      try {
        const m = vm.getMaxVolumeByStream(audio.StreamUsage.STREAM_USAGE_MEDIA);
        if (m > 0) {
          max = m;
        }
      } catch (e) {
        console.warn(`[${LOG_TAG}] 最大档位读取失败: ${(e as Error)?.message ?? e}`);
      }
    }
    console.warn(`[${LOG_TAG}] 读取系统音量档位 cur=${cur} max=${max} 来源=${source}`);
    return [cur, max];
  } catch (e) {
    const err = e as Error;
    console.warn(`[${LOG_TAG}] 读取系统音量档位失败: ${err?.message ?? err}`);
    return [-1, -1];
  }
}

/**
 * 🔴🔴 2026-11-04：**直接写系统媒体音量**（主通路）。
 *
 * 【为什么新增】上一轮走 `AVVolumePanel.volumeLevel` 写回通路，真机实测
 * **系统音量纹丝不动**（日志：写入返回 ok，读回恒 0，系统侧无任何
 * `VolumePanelModel.onVolumeChange` ⇒ prop 变更根本没触发系统音量面板）。
 * 官方文档亦写明：「音量面板设置 volumeLevel 初始值是不生效的，只有改变
 * volumeLevel 值**触发音量面板**，才会改变当前系统音量」——依赖「面板被
 * 触发」，在三方应用内不可靠。
 *
 * 【本函数】改用 `AudioManager.setVolume(AudioVolumeType.MEDIA, step)`：
 * 该 API 自 API 9 标记 @deprecated 但**仍在公开 SDK**（三方可调用），
 * 所需权限 `ohos.permission.ACCESS_NOTIFICATION_POLICY` 在
 * PermissionDefinitions.json 中为 `availableLevel: normal` ⇒ **三方可申请**。
 * `AudioVolumeType.MEDIA`(=3) 正是系统音量条控制的类型。
 *
 * @param step 设备档位整数（0..max）。
 * @returns 'ok' 表示系统接受；否则 'error:<code>:<msg>'。
 */
export async function writeSystemVolumeByAudioManager(step: number): Promise<string> {
  try {
    const am = audio.getAudioManager();
    await am.setVolume(audio.AudioVolumeType.MEDIA, step);
    console.warn(`[${LOG_TAG}] AudioManager.setVolume(MEDIA, ${step}) 成功`);
    return 'ok';
  } catch (e) {
    const err = e as Error;
    const code = (err as BusinessError)?.code ?? -1;
    const msg = err?.message ?? String(err);
    console.warn(`[${LOG_TAG}] AudioManager.setVolume(MEDIA, ${step}) 失败 code=${code} msg=${msg}`);
    return `error:${code}:${msg}`;
  }
}

/**
 * 读系统媒体流音量并归一化成 0..1；读取失败返回 -1（表示「读不到」）。
 */
export function readSystemVolumeNormalized(): number {
  const steps = readSystemVolumeSteps();
  const cur = steps[0];
  const max = steps[1];
  if (max <= 0 || cur < 0) {
    return -1;
  }
  return Math.min(1.0, Math.max(0.0, cur / max));
}

/**
 * 音量条组件。
 *
 * `volumeLevel` 用 `@StorageLink` 绑定到 AppStorage 键：
 *   · Dart 手势写入 ⇒ 系统音量被改写（本次新增能力）
 *   · 用户拖动原生音量条 ⇒ 系统自己写音量（AppStorage 里的值随之失真，
 *     下次手势会以手势起点值重新校准，不影响正确性）
 */
@Component
struct VolumePanelComponent {
  @StorageLink(SYSTEM_VOLUME_KEY) systemVolume: number = 0.5;

  @State maxStep: number = 15;

  aboutToAppear(): void {
    try {
      const steps = readSystemVolumeSteps();
      if (steps[1] > 0) {
        this.maxStep = steps[1];
      }
      // 用系统当前音量初始化 AppStorage（键不存在时才写，避免覆盖已有值）。
      if (AppStorage.has(SYSTEM_VOLUME_KEY)) {
        const stored = AppStorage.get<number>(SYSTEM_VOLUME_KEY) as number;
        console.warn(`[${LOG_TAG}] 已有系统音量档位 stored=${stored} max=${this.maxStep}`);
      } else {
        const normalized = readSystemVolumeNormalized();
        const init = normalized >= 0 ? normalized : 0.5;
        AppStorage.setAndProp(SYSTEM_VOLUME_KEY, init);
        console.warn(`[${LOG_TAG}] 初始化系统音量档位 level=${init} max=${this.maxStep}`);
      }
    } catch (e) {
      const err = e as Error;
      console.warn(`[${LOG_TAG}] 初始化系统音量失败: ${err?.message ?? err}`);
    }
  }

  /**
   * 归一化 0..1 → 设备档位整数（AVVolumePanel 会丢弃超范围的值）。
   */
  private stepValue(): number {
    const max = this.maxStep > 0 ? this.maxStep : 15;
    let step = Math.round(this.systemVolume * max);
    if (step < 0) {
      step = 0;
    }
    if (step > max) {
      step = max;
    }
    return step;
  }

  build() {
    // ⚠️ ArkTS 不允许对自定义组件直接链式通用属性（报 "does not meet UI
    // component syntax"），故用容器承载尺寸，AVVolumePanel 自身不加链式。
    Stack() {
      AVVolumePanel({ volumeLevel: this.stepValue() })
    }
    .width('100%')
    .height('100%')
  }
}

@Builder
function VolumePanelBuilder(params: Params) {
  VolumePanelComponent()
}

/** PlatformView 实例：把 ArkUI 组件交给 flutter-ohos 合成。 */
export class VolumePanelView extends PlatformView {
  constructor(context: common.Context, viewId: number, args: Object) {
    super();
  }

  getView(): WrappedBuilder<[Params]> {
    return new WrappedBuilder(VolumePanelBuilder);
  }

  dispose(): void {
  }
}

/** 工厂：按 viewType 创建视图。 */
export class VolumePanelFactory extends PlatformViewFactory {
  constructor() {
    super(new StandardMessageCodec());
  }

  public create(context: common.Context, viewId: number, args: Object): PlatformView {
    return new VolumePanelView(context, viewId, args);
  }
}

/** 插件：注册工厂。 */
export class VolumePanelPlugin implements FlutterPlugin {
  private factory: VolumePanelFactory | null = null;

  getUniqueClassName(): string {
    return 'VolumePanelPlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.factory = new VolumePanelFactory();
    const registry: PlatformViewRegistry = binding.getPlatformViewRegistry();
    const ok = registry.registerViewFactory(VIEW_TYPE, this.factory);
    console.warn(`[${LOG_TAG}] 注册视图工厂 viewType=${VIEW_TYPE} ok=${ok}`);
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.factory = null;
  }
}
