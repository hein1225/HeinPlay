// 🔴🔴🔴 2026-12-04 回归测试：鸿蒙 mpv 播 AES-128 加密源。
//
// 缺陷本体（hain_tv_ohos/lib/services/local_m3u8_proxy.dart，rewriteToLocalProxy）：
//   媒体行原写作
//       finalSeg +=
//           finalSeg = '$proxyBaseUrl/s/<cdnB64>/d/<keyB64>/<ivHex>.ts';
//   Dart 里 `a += (a = b)` 等价于 `a = a + b` ⇒ 最终 URL 内出现**两段完整地址**：
//       http://127.0.0.1:45841/s/xxx.tshttp://127.0.0.1:45841/s/xxx/d/k/iv.ts
//   后果有两处（真机 hilog 2026-12-04 实锤）：
//     ① ffmpeg hls demuxer 加载首段失败 → mpv 起播即失败
//        （`Error when loading first segment` → `avformat_open_input() failed`）
//     ② 代理侧 `extractCdnUrlFromProxyPath` 正则匹配不上粘连路径
//        ⇒ `_collectSegmentUrls` 收集到 0 个分片 ⇒ 预取整源失效
//        ⇒ 加密源起播明显变慢
//
// 本测试锁死修复后的三条硬约束：
//   A. 分片 URL 只出现一个 `http://`（不粘连）
//   B. 分片 URL 以 `.ts` 结尾、无 query（av_match_ext 铁律）
//   C. 分片 URL 能被代理侧解回 CDN 原始 URL（预取分片表能收集）

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

const _base = 'http://127.0.0.1:45841';

const _aesPlaylist = '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:10\n'
    '#EXT-X-MEDIA-SEQUENCE:0\n'
    '#EXT-X-KEY:METHOD=AES-128,URI="enc.key",IV=0x00000000000000000000000000000000\n'
    '#EXTINF:3.708333,\n'
    'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts\n'
    '#EXTINF:6.833333,\n'
    'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist1.ts\n'
    '#EXT-X-ENDLIST\n';

void main() {
  group('2026-12-04 鸿蒙 mpv · AES-128 加密源分片 URL', () {
    test('A. 绝不出现两段地址（旧 `finalSeg +=` 粘连回归）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: true,
      );
      for (final line in out.split('\n')) {
        final t = line.trim();
        if (t.isEmpty || t.startsWith('#')) continue;
        expect(
          'http://'.allMatches(t).length,
          1,
          reason: '分片 URL 出现多段地址 ⇒ URL 粘连：$t',
        );
        expect(t, startsWith('$_base/s/'));
      }
    });

    test('B. 以 .ts 结尾、无 query（ffmpeg av_match_ext 铁律）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: true,
      );
      final segs = out
          .split('\n')
          .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'))
          .toList();
      expect(segs.length, 2);
      for (final s in segs) {
        expect(s, endsWith('.ts'));
        expect(s.contains('?'), isFalse,
            reason: 'query 会把点号挤到中间 ⇒ ext 变成 "ts?…" ⇒ demuxer 选错');
      }
    });

    test('C. 代理侧能解回 CDN URL ⇒ 预取分片表不再为 0', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: true,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(
        extractCdnUrlFromProxyPath(seg),
        'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts',
      );
    });

    test('D. 解密参数走路径 /d/<keyB64>/<ivHex>，代理侧可解析', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: true,
      );
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      final path = Uri.parse(seg).path;
      expect(path, matches(RegExp(r'^/s/[A-Za-z0-9_-]+/d/[A-Za-z0-9_-]+/[0-9a-fA-F]+\.ts$')));
      final params = extractDecryptParamsFromProxyPath(seg);
      expect(params.$1, 'enc.key');
      expect(params.$2, '00000000000000000000000000000000');
    });

    test('E. EXT-X-KEY 在代理解密模式下被剥离（播放器不再拉 key）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: true,
      );
      expect(out.contains('#EXT-X-KEY'), isFalse);
    });

    test('F. 非代理解密模式（avplayer）行为不变：保留 KEY，URL 仍是 /s/<b64>.ts', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(
        _aesPlaylist,
        _base,
        decryptAes: false,
      );
      expect(out.contains('#EXT-X-KEY'), isTrue);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.ts'));
      expect('http://'.allMatches(seg).length, 1);
      expect(extractCdnUrlFromProxyPath(seg),
          'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts');
    });

    test('G. 非加密源不受影响', () {
      const plain = '#EXTM3U\n#EXTINF:4.004,\n'
          'https://play.ly166.com:65/videos/x/index9cbadeA6C499gCaC.png\n'
          '#EXT-X-ENDLIST\n';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(plain, _base);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.ts'));
      expect('http://'.allMatches(seg).length, 1);
      expect(extractCdnUrlFromProxyPath(seg),
          'https://play.ly166.com:65/videos/x/index9cbadeA6C499gCaC.png');
    });
  });
}
