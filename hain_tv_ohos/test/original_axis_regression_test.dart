// 🔴🔴🔴 2026-12-02 回归测试：**单级 media playlist 的原始名义轴**必须建得起来。
//
// 【背景 / 本测试要守住的 bug】
//   源 play.ly166.com 是**单级** media playlist（不是 master），且 767/770 段
//   用**相对路径**（`index9cbadeA6C499gCaC.png`）。
//
//   修复前：代理只在 **master 展开路径**里调 `setOriginalMediaPlaylist`，
//   单级源的名义轴永远是空的 ⇒ `expected` 退化为「删减后列表累加」
//   ⇒ delta 随段号累积漂移（真机实测 -1421ms → -13436ms）
//   ⇒ 断点处时间轴断层 ⇒ ffmpeg 报 `Packet corrupt`
//   ⇒ mpv duration 爆成 95444038ms（≈ 2^33/90000，TS 33 位 PTS 回绕周期）
//   ⇒ 用户看到「总时长不对、无法快进、没声音」。
//
//   修复后：`AdFilterEngine` 把「绝对化之后、重写之前」的列表通过
//   `setPlaylist(originalMediaPlaylist:)` 注入代理 ⇒ 键（CDN URL）一致
//   ⇒ 名义轴建成 ⇒ delta 不再累积漂移。
//
// 【本测试验什么】
//   ① 注入「绝对化后的原始列表」后，代理的原始名义轴段数 == 分片数；
//   ② 不注入时，名义轴为空（并有兜底告警）—— 确认告警路径可用；
//   ③ 键匹配：原始列表里的分片 URL 能与重写后列表解出的 CDN URL 对上
//      （这是名义轴能建起来的前提）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:hain_tv/services/local_m3u8_proxy.dart';

/// 一个「单级 media playlist + 相对路径分片」的最小样本（仿本源结构）。
const _relativePlaylist = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:4
#EXT-X-MEDIA-SEQUENCE:0
#EXTINF:4.004000,
indexAAAA0000000000000000.png
#EXTINF:4.004011,
indexBBBB0000000000000000.png
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=NONE
#EXTINF:4.004000,
indexCCCC0000000000000000.png
#EXTINF:2.902900,
indexDDDD0000000000000000.png
#EXT-X-ENDLIST
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('① 注入「绝对化后的原始列表」⇒ 原始名义轴段数 == 分片数', () async {
    final proxy = LocalM3u8Proxy();
    final base = await proxy.start();

    // 仿 AdFilterEngine 的做法：先绝对化，再交给代理。
    const variantUrl =
        'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index.m3u8';
    final absolute =
        LocalM3u8Proxy.resolveRelativeUrls(_relativePlaylist, variantUrl);

    // 代理对外服务的是**重写后**的列表。
    final rewritten = LocalM3u8Proxy.rewriteToLocalProxy(
      absolute,
      base,
      decryptAes: false,
    );

    proxy.setPlaylist(
      rewritten,
      const {},
      originalMediaPlaylist: absolute,
    );

    expect(
      proxy.originalAxisSegmentCount,
      4,
      reason: '原始名义轴应覆盖全部 4 个分片',
    );

    await proxy.stop();
  });

  test('② 不注入时名义轴为空（兜底告警路径可用）', () async {
    final proxy = LocalM3u8Proxy();
    await proxy.start();

    const variantUrl =
        'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index.m3u8';
    final absolute =
        LocalM3u8Proxy.resolveRelativeUrls(_relativePlaylist, variantUrl);
    final rewritten = LocalM3u8Proxy.rewriteToLocalProxy(
      absolute,
      'http://127.0.0.1:1',
      decryptAes: false,
    );

    proxy.setPlaylist(rewritten, const {});
    expect(proxy.originalAxisSegmentCount, 0);

    await proxy.stop();
  });

  test('③ 键匹配：原始列表的 CDN URL == 重写列表解出的 CDN URL', () {
    const variantUrl =
        'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index.m3u8';
    final absolute =
        LocalM3u8Proxy.resolveRelativeUrls(_relativePlaylist, variantUrl);
    final rewritten = LocalM3u8Proxy.rewriteToLocalProxy(
      absolute,
      'http://127.0.0.1:1',
      decryptAes: false,
    );

    final originalCdn = absolute
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('#'))
        .toList();
    final rewrittenCdn = rewritten
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('#'))
        .map((l) => extractCdnUrlFromProxyPath(l))
        .toList();

    expect(originalCdn.length, rewrittenCdn.length);
    for (var i = 0; i < originalCdn.length; i++) {
      expect(
        rewrittenCdn[i],
        originalCdn[i],
        reason: '第 $i 段的 CDN URL 必须一致（相对路径已绝对化）',
      );
    }
  });

  group('④ 归一化启用判据（2026-12-02 根因修复）', () {
    /// 构造一个「单级 media playlist」，只含相对路径分片。
    /// [withDiscontinuity] 决定是否带 `#EXT-X-DISCONTINUITY`。
    String playlist({bool withDiscontinuity = false}) {
      final buf = StringBuffer()
        ..writeln('#EXTM3U')
        ..writeln('#EXT-X-VERSION:3')
        ..writeln('#EXT-X-TARGETDURATION:4')
        ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
        ..writeln('#EXTINF:4.004000,')
        ..writeln('indexAAAA0000000000000000.png');
      if (withDiscontinuity) {
        buf
          ..writeln('#EXT-X-DISCONTINUITY')
          ..writeln('#EXT-X-KEY:METHOD=NONE');
      }
      buf
        ..writeln('#EXTINF:4.004011,')
        ..writeln('indexBBBB0000000000000000.png')
        ..writeln('#EXTINF:4.004000,')
        ..writeln('indexCCCC0000000000000000.png')
        ..writeln('#EXT-X-ENDLIST');
      return buf.toString();
    }

    Future<LocalM3u8Proxy> build({
      required bool withDiscontinuity,
    }) async {
      final proxy = LocalM3u8Proxy();
      final base = await proxy.start();
      proxy.setPtsNormalize(true); // 后端门控开（mpv）
      const variantUrl =
          'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index.m3u8';
      final absolute = LocalM3u8Proxy.resolveRelativeUrls(
        playlist(withDiscontinuity: withDiscontinuity),
        variantUrl,
      );
      final rewritten = LocalM3u8Proxy.rewriteToLocalProxy(
        absolute,
        base,
        decryptAes: false,
      );
      proxy.setPlaylist(rewritten, const {}, originalMediaPlaylist: absolute);
      // 触发 _finish（建轴 + 判归一化开关）
      final c = HttpClient();
      final r = await (await c.getUrl(Uri.parse('$base/playlist.m3u8'))).close();
      await r.drain<void>();
      return proxy;
    }

    test('仅含 DISCONTINUITY、轴未分叉 ⇒ **不施加** PTS 平移', () async {
      final proxy = await build(withDiscontinuity: true);
      expect(
        proxy.ptsNormalizeActive,
        isFalse,
        reason: '轴未分叉（没真删广告）⇒ 无补偿对象 ⇒ 不得平移字节',
      );
      await proxy.stop();
    });

    test('轴未分叉但也无断点 ⇒ 同样不施加平移', () async {
      final proxy = await build(withDiscontinuity: false);
      expect(proxy.ptsNormalizeActive, isFalse);
      await proxy.stop();
    });
  });
}
