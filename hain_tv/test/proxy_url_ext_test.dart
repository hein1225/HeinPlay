import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

void main() {
  const base = 'http://127.0.0.1:6140';
  const cdn =
      'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index9cbadeA6C499gCaC.png';

  String lastExt(String u) {
    final i = u.lastIndexOf('.');
    return i < 0 ? '' : u.substring(i + 1);
  }

  test('分片 URL 的扩展名必须是最后的 ts（无 query 污染）', () {
    final u = LocalM3u8Proxy.proxyUrlForTest(base, cdn);
    expect(u.contains('?'), isFalse, reason: '不能有 query，否则 ext 被污染');
    expect(lastExt(u), 'ts');
    expect(u.startsWith('$base/s/'), isTrue);
    expect(u.endsWith('.ts'), isTrue);
  });

  test('base64url 编解码往返', () {
    final e = LocalM3u8Proxy.encodeBase64Url(cdn);
    expect(e.contains('.'), isFalse);
    expect(e.contains('/'), isFalse);
    expect(e.contains('+'), isFalse);
    expect(LocalM3u8Proxy.decodeBase64Url(e), cdn);
  });

  test('从新形态解回 CDN 原始 URL', () {
    final u = LocalM3u8Proxy.proxyUrlForTest(base, cdn);
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(u), cdn);
  });

  test('带 hseg 路径参数仍是 ts 结尾且可解回', () {
    final u = LocalM3u8Proxy.proxyUrlWithPathParamsForTest(base, cdn, hseg: 7);
    expect(lastExt(u), 'ts');
    expect(u.contains('?'), isFalse);
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(u), cdn);
  });

  test('带 AES 路径参数仍是 ts 结尾且可解回', () {
    const key =
        'https://play.ly166.com:65/videos/aaa/enc.key';
    final u = LocalM3u8Proxy.proxyUrlWithPathParamsForTest(base, cdn,
        aesKeyUri: key, aesIvHex: '0123456789abcdef0123456789abcdef');
    expect(lastExt(u), 'ts');
    expect(u.contains('?'), isFalse);
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(u), cdn);
  });

  test('兼容旧 /segment?url= 形态（老缓存列表）', () {
    final old = '$base/segment?url=${Uri.encodeComponent(cdn)}';
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(old), cdn);
    // 旧形态的 ext 确实是 png —— 这正是修复前 mpv 判错的原因，留作对照。
    expect(lastExt(old), 'png');
  });
}
