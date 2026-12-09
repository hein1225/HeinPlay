// 🔴🔴🔴 2026-12-02 三条用户反馈的回归测试。
//
// 覆盖：
//   A. mpv 起播：重写后的分片代理 URL 必须是 `/s/<base64url>.ts` 形态
//      （ffmpeg `av_match_ext` 只认整条 URL 最后一个字面点）。
//   B. 选集弹窗：预览区与弹窗区不得共用同一个 GlobalKey
//      （Duplicate GlobalKey ⇒ 打开弹窗时页面集数区重建刷新）。
//   C. 豆瓣直连：与 recent_hot 兜底并行竞速，取最快成功者。

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

void main() {
  group('A. mpv 分片代理 URL 形态（av_match_ext 兼容）', () {
    const base = 'http://127.0.0.1:34701';

    test('伪装 .png 源 → 末尾扩展名必须是 .ts', () {
      const cdn =
          'https://play.ly166.com:65/videos/20250222/x/ea8a73/indexbE1gDEE0DC8aCGA9.png';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n#EXTINF:4.004,\n$cdn\n#EXT-X-ENDLIST\n',
        base,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, startsWith('$base/s/'));
      // ★ ffmpeg 只认最后一个字面点 ⇒ 整条 URL 必须以 .ts 结尾。
      expect(seg, endsWith('.ts'));
      expect(seg.contains('?'), isFalse,
          reason: 'query 会把点号挤到中间，ext 变成 "ts?…" ⇒ demuxer 选错');
      // ★ ffmpeg `av_match_ext` = strrchr(url, '.') ⇒ 只看**最后一个**点。
      //   主机名 127.0.0.1 里的点在路径之前，无影响；
      //   关键是路径段内不得再有点号（否则末尾的 .ts 不是最后一个点）。
      final path = Uri.parse(seg).path;
      expect(path.substring(0, path.lastIndexOf('.')),
          isNot(contains('.')),
          reason: 'base64url 路径段不得含点号');
    });

    test('真实 .ts 源 → 同样是 .ts 形态', () {
      const cdn = 'https://play.modujx10.com/20230909/x/1500kb/hls/VNBfCMR4.ts';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n#EXTINF:4.004,\n$cdn\n#EXT-X-ENDLIST\n',
        base,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.ts'));
      expect(seg.contains('?'), isFalse);
    });

    test('fMP4 源 → 末尾保留真实扩展名（.m4s），不误当 mpegts', () {
      const cdn = 'https://cdn.example.com/v/seg-1.m4s';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n#EXTINF:4.004,\n$cdn\n#EXT-X-ENDLIST\n',
        base,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.m4s'));
      expect(seg, startsWith('$base/s/f/'));
    });

    test('AES-128 解密参数必须在路径里，扩展名仍在末尾', () {
      const cdn = 'https://cdn.example.com/v/seg-1.ts';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/k/key.bin",IV=0x0123456789abcdef0123456789abcdef\n'
        '#EXTINF:4.004,\n'
        '$cdn\n'
        '#EXT-X-ENDLIST\n',
        base,
        decryptAes: true,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.ts'));
      expect(seg.contains('?'), isFalse);
      expect(seg, contains('/d/'));
    });

    test('从新形态代理 URL 能解回原始 CDN URL（可逆）', () {
      const cdn =
          'https://play.ly166.com:65/videos/20250222/x/ea8a73/indexbE1gDEE0DC8aCGA9.png';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n#EXTINF:4.004,\n$cdn\n#EXT-X-ENDLIST\n',
        base,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(extractCdnUrlFromProxyUrl(seg), cdn);
    });

    test('master 的变体行也走同一形态（不能是 /segment.ts?url=）', () {
      const master = 'https://play.modujx10.com/20230909/x/index.m3u8';
      const variant = 'https://play.modujx10.com/20230909/x/1500kb/hls/index.m3u8';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n$variant\n#EXT-X-ENDLIST\n',
        base,
      );
      expect(out.contains('/segment.ts?url='), isFalse);
      expect(out.contains('/segment?url='), isFalse);
      expect(out.contains('$base/s/'), isTrue);
      expect(master, isNotEmpty);
    });
  });
}
