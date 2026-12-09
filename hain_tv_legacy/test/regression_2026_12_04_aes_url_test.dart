// 🔴🔴🔴 2026-12-04 回归测试（tvLegacy）：AES-128 加密源在 mpv 上播不了。
//
// 缺陷本体（hain_tv_legacy/lib/services/local_m3u8_proxy.dart）：
//   旧实现把解密参数拼在 **query** 里：
//       proxySeg += '&decrypt=aes128&key=…&iv=…';
//   分片 URL 变成 `…/s/<b64>.ts&decrypt=aes128&key=…&iv=…`
//   ⇒ ffmpeg `av_match_ext()` 取整条 URL 最后一个字面点之后的内容，
//     得到 `"ts&decrypt=aes128&key=…"` ⇒ **匹配不到 mpegts demuxer**
//   ⇒ tvLegacy 唯一后端就是 mpv ⇒ AES-128 源必然播不了。
//
// 修复：解密参数搬进**路径** —— `/s/<cdnB64>/d/<keyB64>/<ivHex>.ts`
//   · base64url 字符集无点 ⇒ 路径中无字面点
//   · 末尾固定 `.ts` ⇒ ext = "ts" ⇒ 稳定命中 mpegts
//
// 与鸿蒙 2026-12-04 的 URL 粘连缺陷同源同治（同一铁律：扩展名必须在 URL 最末尾）。

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

const _base = 'http://127.0.0.1:6141';

const _aesPlaylist = '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:10\n'
    '#EXT-X-MEDIA-SEQUENCE:0\n'
    '#EXT-X-KEY:METHOD=AES-128,URI="https://play.xluuss.com/play/BeX6Qm8b/enc.key",IV=0x00000000000000000000000000000000\n'
    '#EXTINF:3.708333,\n'
    'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts\n'
    '#EXTINF:6.833333,\n'
    'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist1.ts\n'
    '#EXT-X-ENDLIST\n';

String _lastExt(String u) {
  final i = u.lastIndexOf('.');
  return i < 0 ? '' : u.substring(i + 1);
}

void main() {
  group('2026-12-04 tvLegacy · AES-128 加密源分片 URL', () {
    test('A. 扩展名必须是干净的 "ts"（query 形态已被彻底移除）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(_aesPlaylist, _base);
      final segs = out
          .split('\n')
          .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'))
          .toList();
      expect(segs.length, 2);
      for (final s in segs) {
        expect(s.contains('?'), isFalse,
            reason: 'query 会让 av_match_ext 取到 "ts&decrypt=…" ⇒ 选错 demuxer');
        expect(s.contains('&'), isFalse);
        expect(_lastExt(s), 'ts');
      }
    });

    test('B. 解密参数走路径 /d/<keyB64>/<ivHex>', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(_aesPlaylist, _base);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(
        Uri.parse(seg).path,
        matches(RegExp(
            r'^/s/[A-Za-z0-9_-]+/d/[A-Za-z0-9_-]+/[0-9a-fA-F]+\.ts$')),
      );
    });

    test('C. 代理侧能解回 key URI 与 IV', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(_aesPlaylist, _base);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      final p = LocalM3u8Proxy.extractDecryptParamsFromProxyPath(seg);
      expect(p.$1, 'https://play.xluuss.com/play/BeX6Qm8b/enc.key');
      expect(p.$2, '00000000000000000000000000000000');
    });

    test('D. 代理侧能解回 CDN 原始 URL（预取分片表可收集）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(_aesPlaylist, _base);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(
        LocalM3u8Proxy.extractCdnUrlFromProxyUrl(seg),
        'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts',
      );
    });

    test('E. EXT-X-KEY 被剥离（播放器不再拉 key，代理已解密）', () {
      final out = LocalM3u8Proxy.rewriteToLocalProxy(_aesPlaylist, _base);
      expect(out.contains('#EXT-X-KEY'), isFalse);
    });

    test('F. 非加密源行为不变：仍是 /s/<b64>.ts', () {
      const plain = '#EXTM3U\n#EXTINF:4.004,\n'
          'https://play.ly166.com:65/videos/x/index9cbadeA6C499gCaC.png\n'
          '#EXT-X-ENDLIST\n';
      final out = LocalM3u8Proxy.rewriteToLocalProxy(plain, _base);
      final seg = out
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'));
      expect(seg, endsWith('.ts'));
      expect(seg.contains('?'), isFalse);
      expect(
        LocalM3u8Proxy.extractCdnUrlFromProxyUrl(seg),
        'https://play.ly166.com:65/videos/x/index9cbadeA6C499gCaC.png',
      );
    });

    test('G. 旧 query 形态仍能被解析（向后兼容）', () {
      const b64 =
          'aHR0cHM6Ly9nLnhsenlkLmNvbTo5OTk5L2hscy82ODQvMjAyNTA3MjMvMTgxOTczL3BsaXN0MC50cw';
      const old = '$_base/s/$b64.ts?decrypt=aes128&key=enc.key&iv=00000000000000000000000000000000';
      expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(old),
          'https://g.xlzyd.com:9999/hls/684/20250723/181973/plist0.ts');
    });
  });
}
