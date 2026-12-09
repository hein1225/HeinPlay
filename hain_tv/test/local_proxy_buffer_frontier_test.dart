import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

/// 🔴 2026-11-21：VLC 缓存条右端（代理侧统计）回归测试。
///
/// 【背景】用户实测：Windows 上 VLC 播放时**没有缓存条**，而 mpv 有。
///
/// 【根因】
///   ① VLC 后端用 `value.bufferingProgress` 当缓冲位置 —— 那是 libvlc 的
///      *本次缓冲动作百分比*（0~100，仅在缓冲瞬间有值），不是时间轴位置；
///      绝大多数时间为 null ⇒ 回落到 `value.position` ⇒ 缓冲条与播放条
///      完全重合 ⇒ 视觉上「没有缓存条」。
///   ② libvlc 没有「缓冲右端位置」API ⇒ 改由本地代理统计：播放器按顺序
///      请求分片，「本地已就绪的最大分片下标」≈ 缓冲右端。
///
/// 【被测语义】[LocalM3u8Proxy.computeDeliveredEndMs]
///   · 无任何就绪分片时返回 null（调用方回落到用播放位置）；
///   · 就绪分片下标 → 该分片**结束**的时间轴位置（名义轴 ms）；
///   · 下标越界时返回 null（防止脏状态画出错误的条）。
void main() {
  group('LocalM3u8Proxy.computeDeliveredEndMs', () {
    // 典型分片表：每段 2 秒（真机该源每段约 1.7~3.3 秒）。
    const starts = [0, 2000, 4000, 6000, 8000];

    test('无就绪分片（下标 -1）时返回 null', () {
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, -1), isNull);
    });

    test('分片表为空时返回 null', () {
      expect(LocalM3u8Proxy.computeDeliveredEndMs(const [], 0), isNull);
    });

    test('就绪下标越界时返回 null（脏状态不画错条）', () {
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, 5), isNull);
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, 99), isNull);
    });

    test('就绪右端 = 该分片的结束位置（= 下一分片起点）', () {
      // 就绪到第 0 段（0~2000ms）⇒ 右端 2000
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, 0), 2000);
      // 就绪到第 2 段（4000~6000ms）⇒ 右端 6000
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, 2), 6000);
    });

    test('最后一段无后继起点时按 +2 秒估算', () {
      expect(LocalM3u8Proxy.computeDeliveredEndMs(starts, 4), 10000);
    });

    test('右端严格大于该分片起点（保证缓冲条有可见长度）', () {
      for (var i = 0; i < starts.length; i++) {
        final end = LocalM3u8Proxy.computeDeliveredEndMs(starts, i)!;
        expect(end, greaterThan(starts[i]));
      }
    });
  });

  group('LocalM3u8Proxy.deliveredEndMs（实例状态）', () {
    test('新实例没有任何就绪分片时返回 null', () {
      final proxy = LocalM3u8Proxy();
      expect(proxy.deliveredEndMs, isNull);
    });
  });
}
