// 🔴🔴🔴 2026-11-06（HeinPlay 本地 fork，**方案 A**）：**本地裁剪 M3U8**
// 的裁剪 / 绝对化逻辑回归测试。
//
// 【为什么必须有这个测试】
// 方案 A 的产物是一份**本地文件**（file://），由 AVPlayer 通过
// `createMediaSourceWithUrl(fd://…)` + `setMimeType(APPLICATION_M3U8)` 解析。
// 与代理裁剪相比，本地裁剪多了两个**必须绝对化**的义务：
//
//   ① 分片 URI —— 相对路径会按**本地文件的基址**解析 ⇒ 必然 404；
//   ② `#EXT-X-KEY` 的 URI —— 否则 AVPlayer 取不到 key ⇒ 解密失败。
//
// 容器内 curl 实测的两个真实源正是这两种情况：
//   源1 bfikuncdn：playlist 在 bfikuncdn，分片在 kkzycdn.com:65（**跨主机**）
//   源2 fengbao12：分片是**相对路径** `0000000.ts`
//
// 另外必须锁死「第 0 片必有 #EXTINF」这条不变量
// （与代理裁剪同因：首片时长缺失 ⇒ 索引损坏 ⇒ 5400103）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/local_trimmed_m3u8.dart';

/// 构造一份 media playlist（相对路径分片 + AES-128 KEY）。
String _buildMediaPlaylist({
  String base = 'https://fengbao12.com/video/jiaofeng/6a7da1feb052/',
  List<String> files = const ['0000000.ts', '0000001.ts', '0000002.ts', '0000003.ts'],
  List<String> extinf = const ['3', '3', '5.52', '2.96'],
  bool withKey = true,
}) {
  final lines = <String>[
    '#EXTM3U',
    '#EXT-X-VERSION:3',
    '#EXT-X-TARGETDURATION:6',
    '#EXT-X-PLAYLIST-TYPE:VOD',
    '#EXT-X-MEDIA-SEQUENCE:0',
    if (withKey)
      '#EXT-X-KEY:METHOD=AES-128,URI="key.key",IV=0x00',
  ];
  for (var i = 0; i < files.length; i++) {
    lines.add('#EXTINF:${extinf[i]},');
    lines.add(files[i]);
  }
  lines.add('#EXT-X-ENDLIST');
  return lines.join('\n');
}

/// 找出「没有对应 #EXTINF」的孤儿分片 URL 行下标。
List<int> _orphanSegmentIndexes(String playlist) {
  final lines = playlist.split('\n');
  final orphans = <int>[];
  for (var i = 0; i < lines.length; i++) {
    final t = lines[i].trim();
    if (t.isEmpty || t.startsWith('#')) continue;
    var j = i - 1;
    while (j >= 0 && lines[j].trim().isEmpty) {
      j--;
    }
    final prev = j >= 0 ? lines[j].trim() : '';
    if (!prev.startsWith('#EXTINF')) orphans.add(i);
  }
  return orphans;
}

void main() {
  // path_provider 需要 Flutter 绑定（取应用沙盒目录）。
  TestWidgetsFlutterBinding.ensureInitialized();

  // ─────────────────────────────────────────────────────────────
  // 1. 落点裁剪 + 分片 URI 绝对化
  // ─────────────────────────────────────────────────────────────
  test('方案 A：落点裁剪后，第 0 片是落点片且分片 URI 全部绝对化', () async {
    final playlist = _buildMediaPlaylist();
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://fengbao12.com/video/jiaofeng/6a7da1feb052/index.m3u8',
      headers: const {},
      startAtMs: 6000, // 第 2 片（0+3+3 = 6000ms）
      httpGet: (url, headers) async => playlist,
    );

    expect(trimmed, isNotNull, reason: '应能生成裁剪列表');
    final text = await File(trimmed!.filePath).readAsString();
    final lines = text.split('\n');

    // 第 0 个分片 URL 前面必须是 #EXTINF（索引完整性不变量）。
    final firstUrlIdx = lines.indexWhere(
      (l) => l.trim().isNotEmpty && !l.trim().startsWith('#'),
    );
    expect(firstUrlIdx, greaterThan(0));
    expect(
      lines[firstUrlIdx - 1].trim(),
      startsWith('#EXTINF'),
      reason: '第 0 片必须有 #EXTINF（否则 seek 索引损坏 → 5400103）',
    );

    // 全文没有孤儿分片 URL。
    expect(_orphanSegmentIndexes(text), isEmpty);

    // 所有分片 URI 都是绝对 https（本地文件基址解析必然失败）。
    final segLines = lines
        .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'))
        .toList();
    expect(segLines, isNotEmpty);
    for (final s in segLines) {
      expect(
        s.trim(),
        startsWith('https://'),
        reason: '分片 URI 必须绝对化，否则会按本地文件基址解析而 404：$s',
      );
    }

    // 落点片确实是第 2 片（0000002.ts）。
    expect(trimmed!.startIndex, 2);
    expect(segLines.first.trim(), contains('0000002.ts'));
  });

  test('方案 A：#EXT-X-KEY 的 URI 必须绝对化（否则取不到 key ⇒ 解密失败）', () async {
    final playlist = _buildMediaPlaylist(withKey: true);
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://fengbao12.com/video/jiaofeng/6a7da1feb052/index.m3u8',
      headers: const {},
      startAtMs: 0,
      httpGet: (url, headers) async => playlist,
    );
    expect(trimmed, isNotNull);
    final text = await File(trimmed!.filePath).readAsString();

    expect(text, contains('#EXT-X-KEY:METHOD=AES-128'));
    expect(
      text,
      contains('URI="https://fengbao12.com/video/jiaofeng/6a7da1feb052/key.key"'),
      reason: 'KEY 的 URI 必须绝对化',
    );
    expect(text, isNot(contains('URI="key.key"')),
        reason: '相对 KEY URI 残留 ⇒ AVPlayer 取不到 key');
  });

  test('方案 A：跨主机分片（绝对 URL）不得被改写', () async {
    // 源1 的形态：playlist 在 bfikuncdn，分片在 kkzycdn.com:65。
    final playlist = _buildMediaPlaylist(
      base: 'https://bfikuncdn.com/20241129/kK0yqtfz/4390kb/hls/',
      files: const [
        'https://kkzycdn.com:65/20241129/kK0yqtfz/4390kb/hls/YjBimTGI.ts',
        'https://kkzycdn.com:65/20241129/kK0yqtfz/4390kb/hls/YNPeADln.ts',
      ],
      extinf: const ['3.337', '1.668'],
      withKey: false,
    );
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://bfikuncdn.com/20241129/kK0yqtfz/4390kb/hls/index.m3u8',
      headers: const {},
      startAtMs: 0,
      httpGet: (url, headers) async => playlist,
    );
    expect(trimmed, isNotNull);
    final text = await File(trimmed!.filePath).readAsString();
    expect(
      text,
      contains('https://kkzycdn.com:65/20241129/kK0yqtfz/4390kb/hls/YjBimTGI.ts'),
      reason: '跨主机绝对分片 URI 必须原样保留',
    );
  });

  test('方案 A：裁剪偏移 = 落点片在原始名义轴上的起点', () async {
    final playlist = _buildMediaPlaylist();
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://fengbao12.com/video/jiaofeng/6a7da1feb052/index.m3u8',
      headers: const {},
      startAtMs: 6000,
      httpGet: (url, headers) async => playlist,
    );
    expect(trimmed, isNotNull);
    // 原始轴：片0 起 0ms、3ms 片1 起 3000ms、6s 片2 起 6000ms
    expect(trimmed!.trimOffsetMs, 6000);
  });

  test('方案 A：startAtMs=0 表示从片头播，不裁剪（offset=0）', () async {
    final playlist = _buildMediaPlaylist();
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://fengbao12.com/video/jiaofeng/6a7da1feb052/index.m3u8',
      headers: const {},
      startAtMs: 0,
      httpGet: (url, headers) async => playlist,
    );
    expect(trimmed, isNotNull);
    expect(trimmed!.trimOffsetMs, 0);
    expect(trimmed.startIndex, 0);
  });

  test('方案 A：下载失败返回 null（调用方必须回退直连）', () async {
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://example.com/index.m3u8',
      headers: const {},
      startAtMs: 1000,
      httpGet: (url, headers) async => null,
    );
    expect(trimmed, isNull, reason: '下载失败必须返回 null，让调用方回退');
  });

  test('方案 A：内容不是 M3U8 时返回 null', () async {
    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://example.com/index.m3u8',
      headers: const {},
      startAtMs: 1000,
      httpGet: (url, headers) async => '<html><body>not a playlist</body></html>',
    );
    expect(trimmed, isNull);
  });

  test('方案 A：master → media 两级展开，选最高清晰度变体', () async {
    const master = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
low/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1920x1080
high/index.m3u8
''';
    const media = '#EXTM3U\n#EXTINF:3,\nseg0.ts\n#EXTINF:3,\nseg1.ts\n#EXT-X-ENDLIST';

    final trimmed = await LocalTrimmedM3u8Builder.build(
      playlistUrl: 'https://cdn.example.com/master.m3u8',
      headers: const {},
      startAtMs: 0,
      httpGet: (url, headers) async =>
          url.contains('high') ? media : master,
    );
    expect(trimmed, isNotNull);
    final text = await File(trimmed!.filePath).readAsString();
    expect(text, contains('seg0.ts'));
    expect(
      text,
      contains('https://cdn.example.com/high/seg0.ts'),
      reason: '变体相对路径必须按 media playlist 的 URL 解析',
    );
  });
}
