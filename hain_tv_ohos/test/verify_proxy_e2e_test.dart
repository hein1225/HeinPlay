// 🔴 2026-12-02：端到端验证「本地代理分片 URL → 真实回源 → 字节正确」。
//
// 跑法：
//   flutter test test/verify_proxy_e2e_test.dart
//
// 它会：
//   ① 起一个 LocalM3u8Proxy；
//   ② 用 rewriteToLocalProxy 把真源 m3u8 重写成代理 URL；
//   ③ 打印重写后的分片行，并用 ffmpeg 的 av_match_ext 判据算出 demuxer；
//   ④ 实际请求代理分片，校验：字节是纯 TS（188 对齐）、Content-Type 是 video/mp2t。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'dart:io';

import 'package:hain_tv/services/local_m3u8_proxy.dart';

/// ffmpeg `av_match_ext` 的扩展名提取（libavformat/format.c）。
String? ffExtOf(String filename) {
  final i = filename.lastIndexOf('.');
  if (i < 0) return null;
  return filename.substring(i + 1);
}

bool ffMatchExt(String filename, String extensions) {
  final ext = ffExtOf(filename)?.toLowerCase();
  if (ext == null) return false;
  return extensions.split(',').any((e) => e.trim().toLowerCase() == ext);
}

const mpegtsExts = 'ts,m2t,m2ts,mts,mpg,m4s,mpeg,mpegts,cmfv,cmfa';

int failures = 0;
void check(String label, bool ok, String detail) {
  if (ok) {
    stdout.writeln('✅ $label  $detail');
  } else {
    failures++;
    stdout.writeln('❌ $label  $detail');
  }
}


void main() {
  test('代理分片 URL → ffmpeg demuxer 选择 → 字节正确', () async {
  const src =
      'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index.m3u8';

  // 拉真源 m3u8
  final client = HttpClient();
  final req = await client.getUrl(Uri.parse(src));
  final resp = await req.close();
  final body = await resp.transform(utf8.decoder).join();
  stdout.writeln('源 m3u8: ${resp.statusCode}, ${body.length} 字节');

  // 起代理
  final proxy = LocalM3u8Proxy();
  final base = await proxy.start();
  stdout.writeln('代理: $base\n');

  // 重写
  final resolved = LocalM3u8Proxy.resolveRelativeUrls(body, src);
  final rewritten = LocalM3u8Proxy.rewriteToLocalProxy(resolved, base);
  final lines = rewritten.split('\n');
  final segLines = lines.where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#')).toList();
  stdout.writeln('重写后媒体行 ${segLines.length} 条，前 2 条：');
  for (final l in segLines.take(2)) {
    stdout.writeln('  $l');
  }

  // ① 扩展名判据
  final first = segLines.first;
  final ext = ffExtOf(first);
  check(
    '分片 URL 的 ffmpeg 扩展名 == ts',
    ext == 'ts',
    'ext=$ext',
  );
  check(
    '命中 mpegts demuxer',
    ffMatchExt(first, mpegtsExts),
    '匹配 $mpegtsExts',
  );
  check(
    '不命中 image2',
    !ffMatchExt(first, 'png,apng,jpg,jpeg'),
    'image2 扩展名列表不匹配',
  );

  // ② 路径里没有别的字面点
  final path = Uri.parse(first).path;
  final pathDots = '.'.allMatches(path).length;
  check(
    '路径只含 1 个字面点',
    pathDots == 1,
    '路径点数=$pathDots，路径=$path',
  );

  // ③ 实际请求代理分片
  final c = HttpClient();
  final r = await c.getUrl(Uri.parse(first));
  final rs = await r.close();
  final bytes = await rs.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
  final ctype = rs.headers.value('content-type') ?? '';
  stdout.writeln('代理分片响应: ${rs.statusCode}, ${bytes.length} 字节, '
      'Content-Type=$ctype');

  check('代理分片可取到', bytes.isNotEmpty, '${bytes.length} 字节');
  check(
    'Content-Type 是 video/mp2t',
    ctype.toLowerCase().contains('video/mp2t'),
    ctype,
  );
  check(
    '首字节是 TS 同步字节 0x47',
    bytes.isNotEmpty && bytes[0] == 0x47,
    bytes.isEmpty ? '空' : '0x${bytes[0].toRadixString(16)}',
  );
  // 188 对齐校验（抽前 500 个包）
  final n = (bytes.length ~/ 188).clamp(0, 500);
  var aligned = 0;
  for (var i = 0; i < n; i++) {
    if (bytes[i * 188] == 0x47) aligned++;
  }
  check(
    'TS 包 188 对齐',
    n == 0 || aligned >= n * 0.9,
    '$aligned/$n 包同步字节对齐',
  );

  // ④ CDN URL 往返无损
  final cdn = extractCdnUrlFromProxyUrl(first);
  check(
    'CDN URL 往返无损',
    cdn.startsWith('https://play.ly166.com:65/'),
    cdn,
  );

  await proxy.stop();
  client.close();
  c.close();

  stdout.writeln('');
  if (failures == 0) {
    stdout.writeln('全部通过 ✅');
  } else {
    stdout.writeln('$failures 项失败 ❌');
    exit(1);
  }
  });
}
