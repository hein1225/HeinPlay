// 🔴 2026-12-02：验证「代理分片 URL → ffmpeg av_match_ext 选出的 demuxer」。
//
// 【为什么需要这个脚本】
//   mpv 起播失败的根因是 ffmpeg 用 `av_match_ext()`（libavformat/format.c）
//   选分片 demuxer：
//       int av_match_ext(const char *filename, const char *extensions)
//       { ext = strrchr(filename, '.'); ... }   // ★ 整串最后一个字面点
//   而 `hls.c` 的 `read_data()` 把**分片 URL 整个**传给
//   `av_probe_input_buffer(&pls->pb.pub, &in_fmt, url, NULL, 0, 0)`
//   ⇒ **query 参数里的点号会决定 demuxer**。
//
//   本脚本用**纯 Dart**复刻 av_match_ext 的判据（`strrchr` 语义），
//   并验证新形态 URL：
//   ① 唯一字面点落在 `.ts` ⇒ ext == "ts" ⇒ 命中 mpegts；
//   ② base64url 往返无损（回源 URL 不变）；
//   ③ 旧形态 `/segment?url=…png` 确实会误判成 png（复现 bug）。
//
// 运行：dart run tool/verify_proxy_segment_url.dart
import 'dart:convert';
import 'dart:io';

/// 复刻 ffmpeg `av_match_ext` 的扩展名提取：`strrchr(filename, '.')`。
/// ⚠️ 不做 URL 解析 —— 这正是 bug 的根源。
String? ffExtOf(String filename) {
  final i = filename.lastIndexOf('.');
  if (i < 0) return null;
  return filename.substring(i + 1);
}

/// 复刻 ffmpeg 的 `av_match_name`（逗号分隔的扩展名列表，忽略大小写）。
bool ffMatchExt(String filename, String extensions) {
  final ext = ffExtOf(filename);
  if (ext == null) return false;
  final lower = ext.toLowerCase();
  for (final e in extensions.split(',')) {
    if (e.trim().toLowerCase() == lower) return true;
  }
  return false;
}

String encodeBase64Url(String plain) {
  final b64 = base64Url.encode(utf8.encode(plain));
  return b64.replaceAll('=', '');
}

String decodeBase64Url(String encoded) {
  if (encoded.isEmpty) return '';
  var s = encoded.replaceAll('-', '+').replaceAll('_', '/');
  while (s.length % 4 != 0) {
    s += '=';
  }
  return utf8.decode(base64.decode(s), allowMalformed: true);
}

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
  const cdn =
      'https://play.ly166.com:65/videos/20250222/67b9b1b5f5f9018dbffef080/166f07/index9cbadeA6C499gCaC.png';
  const base = 'http://127.0.0.1:40277';

  // ---- ① 旧形态：复现 bug ----
  final oldUrl = '$base/segment?url=${Uri.encodeComponent(cdn)}';
  final oldExt = ffExtOf(oldUrl);
  check(
    '旧形态复现 bug',
    oldExt == 'png' && ffMatchExt(oldUrl, 'png,apng'),
    'ext=$oldExt（ffmpeg 会选 image2）',
  );

  // ---- ①b 上一版「只改路径」也无效 ----
  final prevUrl = '$base/segment.ts?url=${Uri.encodeComponent(cdn)}';
  final prevExt = ffExtOf(prevUrl);
  check(
    '上一版 /segment.ts 仍无效',
    prevExt == 'png',
    'ext=$prevExt（点号在 query 里，路径的 .ts 被忽略）',
  );

  // ---- ② 新形态：base64url ----
  final newUrl = '$base/s/${encodeBase64Url(cdn)}.ts';
  final newExt = ffExtOf(newUrl);
  check(
    '新形态 ext == ts',
    newExt == 'ts',
    'ext=$newExt',
  );
  check(
    '新形态命中 mpegts',
    ffMatchExt(newUrl, 'ts,m2t,m2ts,mts,mpg,m4s,mpeg,mpegts,cmfv,cmfa'),
    'mpegts 扩展名列表匹配成功',
  );
  check(
    '新形态不再命中 image2',
    !ffMatchExt(newUrl, 'png,apng,jpg,jpeg'),
    'image2 扩展名列表不匹配',
  );

  // ---- ③ base64url 往返无损 ----
  final b64 = RegExp(r'^/s/([A-Za-z0-9_-]+)\.ts$')
      .firstMatch(Uri.parse(newUrl).path)!
      .group(1)!;
  check(
    'base64url 往返无损',
    decodeBase64Url(b64) == cdn,
    '解回原始 CDN URL',
  );

  // ---- ④ URL 里只有「一个」字面点 ----
  final pathDotCount = '.'.allMatches(Uri.parse(newUrl).path).length;
  check(
    '新形态路径只含 1 个字面点',
    pathDotCount == 1,
    '路径点数=$pathDotCount（该点即 .ts 的那个）',
  );

  // ---- ⑤ 解密参数也不能引入点号 ----
  final withKey =
      '$base/s/${encodeBase64Url(cdn)}/d/${encodeBase64Url(cdn)}/0123456789abcdef.ts';
  check(
    '带解密参数时 ext 仍为 ts',
    ffExtOf(withKey) == 'ts',
    'ext=${ffExtOf(withKey)}',
  );

  // ---- ⑥ 非伪装源（.ts 分片）也不受影响 ----
  const cdnTs = 'https://cdn.example.com/a/b/seg1.ts';
  final newUrlTs = '$base/s/${encodeBase64Url(cdnTs)}.ts';
  check(
    '普通 .ts 源 ext == ts',
    ffExtOf(newUrlTs) == 'ts',
    'ext=${ffExtOf(newUrlTs)}',
  );

  // ---- ⑦ fMP4 / AAC 源：必须保留**真实**扩展名 ----
  for (final e in ['m4s', 'mp4', 'aac', 'm4a']) {
    final u = '$base/s/f/${encodeBase64Url('https://c.example.com/x.$e')}.$e';
    final ext = ffExtOf(u);
    check(
      '.$e 源保留真实扩展名',
      ext == e,
      'ext=$ext',
    );
  }

  // ---- ⑧ 伪装扩展名（.png）必须映射成 ts ----
  final disguised = '$base/s/${encodeBase64Url(cdn)}.ts';
  check(
    '伪装 .png 源映射为 ts',
    ffExtOf(disguised) == 'ts' && ffMatchExt(disguised, 'ts,m2t,m2ts,mts,mpg,m4s,mpeg,mpegts'),
    'ext=${ffExtOf(disguised)}',
  );

  stdout.writeln('');
  if (failures == 0) {
    stdout.writeln('全部通过 ✅');
  } else {
    stdout.writeln('$failures 项失败 ❌');
    exit(1);
  }
}
