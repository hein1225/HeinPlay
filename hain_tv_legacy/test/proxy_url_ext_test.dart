import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_m3u8_proxy.dart';

void main() {
  const base = 'http://127.0.0.1:6141';
  const cdn =
      'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index9cbadeA6C499gCaC.png';

  String lastExt(String u) {
    final i = u.lastIndexOf('.');
    return i < 0 ? '' : u.substring(i + 1);
  }

  test('分片 URL 扩展名必须是最后的 ts（无 query 污染）', () {
    final u = LocalM3u8Proxy.proxyUrlForTest(base, cdn);
    expect(u.contains('?'), isFalse);
    expect(lastExt(u), 'ts');
    expect(u.startsWith('$base/s/'), isTrue);
  });

  test('base64url 编解码往返', () {
    final e = LocalM3u8Proxy.encodeBase64Url(cdn);
    expect(e.contains('.'), isFalse);
    expect(LocalM3u8Proxy.decodeBase64Url(e), cdn);
  });

  test('从新形态解回 CDN 原始 URL', () {
    final u = LocalM3u8Proxy.proxyUrlForTest(base, cdn);
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(u), cdn);
  });

  test('旧 /segment?url= 形态仍可解，且其 ext 确实是 png（对照）', () {
    final old = '$base/segment?url=${Uri.encodeComponent(cdn)}';
    expect(LocalM3u8Proxy.extractCdnUrlFromProxyUrl(old), cdn);
    expect(lastExt(old), 'png');
  });
}
