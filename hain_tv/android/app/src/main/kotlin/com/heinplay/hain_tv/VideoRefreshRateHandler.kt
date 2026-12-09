package com.heinplay.hain_tv

import android.app.Activity
import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Build
import android.util.Log
import android.view.Display
import android.view.WindowManager

/**
 * Android 播放期**屏幕刷新率**控制。
 *
 * 【为什么需要】
 *   24fps 片源在 60Hz 屏上每帧要跨 2.5 个刷新周期 ⇒ 呈现节奏被迫在
 *   「2 个 vsync / 3 个 vsync」间交替（3:2 judder），肉眼即「一卡一卡」。
 *   24fps × 120Hz = 5.0 整除 ⇒ 每帧正好占 5 个 vsync，间隔完全均匀。
 *
 * 【实现口径】
 *   Android 切换刷新率的标准做法是给窗口指定 `preferredDisplayModeId`
 *   （API 23+，本工程 minSdk 24 满足）：
 *     ① 枚举 `Display.supportedModes`，按「刷新率最接近请求值」挑选；
 *     ② 设置 `WindowManager.LayoutParams.preferredDisplayModeId`；
 *     ③ **回读实际生效值**（`display.refreshRate`）并返回给 Dart，
 *        由 mpv 的 `display-fps-override` 与之对齐。
 *
 *   ⚠️ ③ 这步不能省：鸿蒙 2026-10-28 的教训是「只有 mpv 以为是 120、
 *   合成器实际仍是 60」⇒ 模型与现实错位 ⇒ vsync-ratio 冲到 20、
 *   mistimed 每秒 +24、A/V 失同步。必须回读真实值。
 *
 *   ⚠️ 与鸿蒙的语义差异：Android 侧本工程用 `video-sync=audio`（不锁刷新率），
 *   所以这个值只影响 mpv 的帧节奏估算与插帧相位，不构成同步闭环 ⇒
 *   即使切换失败（返回 0）也不会造成音画不同步，只是回到 60Hz 的 3:2 judder。
 *
 * 【为什么取「最接近请求值的模式」而不是硬编码某个 modeId】
 *   面板支持的 mode 列表因机型而异（可能只有 60/90，也可能 60/90/120/144），
 *   且同一刷新率可能对应多个分辨率模式。硬编码会选到错误模式。
 */
class VideoRefreshRateHandler(private val activity: Activity) {

    companion object {
        private const val TAG = "HeinPlayRefresh"
    }

    /**
     * 设置刷新率。
     *
     * @param fps 请求的刷新率（Hz）。传 60 表示恢复默认。
     * @return **实际生效**的刷新率（Hz），0 表示无法确定。
     */
    fun setVideoRefreshRate(fps: Int): Int {
        val window = activity.window ?: return 0
        val attrs = window.attributes

        if (fps <= 60) {
            // 恢复默认：清除偏好模式，让系统按省电策略走默认刷新率。
            attrs.preferredDisplayModeId = 0
            window.attributes = attrs
            val actual = currentRefreshRate()
            Log.i(TAG, "恢复默认刷新率 ⇒ 实际 ${actual}Hz")
            return actual
        }

        val display = currentDisplay() ?: return 0
        val modes = display.supportedModes ?: return 0
        if (modes.isEmpty()) return 0

        // 选刷新率最接近请求值的模式。
        // 平手时保留面板的**默认/最大**分辨率那一档（避免为了省电切到低分辨率模式）。
        val target = modes.minByOrNull { kotlin.math.abs(it.refreshRate - fps) } ?: return 0
        val actualModeFps = Math.round(target.refreshRate)

        // 若面板根本没有高于 60 的模式，不做无用切换（保持现状）。
        if (actualModeFps <= 60) {
            Log.i(
                TAG,
                "面板无高刷模式（支持 ${modes.joinToString { it.refreshRate.toString() }}Hz）" +
                    " ⇒ 保持当前 ${currentRefreshRate()}Hz"
            )
            return currentRefreshRate()
        }

        attrs.preferredDisplayModeId = target.modeId
        window.attributes = attrs

        // 回读实际值：设置 preferredDisplayModeId 后系统可能仍以当前模式合成，
        // 必须重新取 display.refreshRate 才是真实值。
        val applied = currentRefreshRate()
        Log.i(
            TAG,
            "请求 ${fps}Hz ⇒ 选中 modeId=${target.modeId} " +
                "(${target.physicalWidth}x${target.physicalHeight}@${target.refreshRate}Hz)" +
                " ⇒ 实际生效 ${applied}Hz"
        )
        return applied
    }

    @Suppress("DEPRECATION")
    private fun currentDisplay(): Display? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            val wm = activity.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            wm?.defaultDisplay
        }
    }

    private fun currentRefreshRate(): Int {
        val display = currentDisplay() ?: return 0
        // ⚠️ Display.refreshRate 是 **Float**：`rate.isFinite()` 走的是 Float 的
        //   扩展，`Math.round(Float)` 返回 Int。不要写成 Double 字面量，
        //   否则类型推断会冲突（编译报 "expected 'Int', actual 'Long'"）。
        val rate: Float = display.refreshRate
        return if (rate.isFinite() && rate > 0f) Math.round(rate) else 0
    }
}
