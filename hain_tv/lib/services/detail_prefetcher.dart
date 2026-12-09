import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'segment_fetcher.dart';
import 'ts_pts_normalizer.dart';

/// 🔴 2026-11-09：详情页「首段预取」缓存。
///
/// 【为什么独立于 LocalM3u8Proxy 的 prime 缓存】
///   `LocalM3u8Proxy.setPlaylist()` 在**每次播放会话开始时**都会调用
///   `_clearPrefetchCache()` 清掉 prime 缓存（防跨源串流）。
///   详情页预取发生在**播放会话之前**，若把字节存在 prime 缓存里，
///   用户点播放的那一刻就会被清掉 ⇒ 预取白做。
///   故这里用**独立缓存**（键 = 真实 CDN 分片 URL）：
///   · 键是 URL ⇒ 换源/换集天然不串流（旧源分片 URL 不同）；
///   · 独立于会话 ⇒ 不被 setPlaylist 清掉；
///   · 有字节上限 ⇒ 不会无限增长。
class DetailSegmentCache {
  DetailSegmentCache._();

  static final DetailSegmentCache instance = DetailSegmentCache._();

  /// 缓存总字节上限（默认 16MB，约可放 5~8 个 2 秒分片）。
  static const int maxBytes = 16 * 1024 * 1024;

  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  int _bytes = 0;

  int get length => _cache.length;
  int get totalBytes => _bytes;

  /// 取已预取的分片字节（未命中返回 null）。
  Uint8List? get(String cdnUrl) => _cache[cdnUrl];

  /// 存入分片字节（超上限则拒绝）。
  void put(String cdnUrl, Uint8List body) {
    if (body.isEmpty) return;
    if (_cache.containsKey(cdnUrl)) return;
    if (_bytes + body.length > maxBytes) return;
    _cache[cdnUrl] = body;
    _bytes += body.length;
  }

  void clear() {
    _cache.clear();
    _bytes = 0;
  }
}

/// 🔴🔴 2026-11-14：**播放列表文本**缓存（键 = 变体/媒体列表的绝对地址）。
///
/// 【为什么独立于 [DetailSegmentCache]】
///   `LocalM3u8Proxy.setPlaylist()` 在每次播放会话开始时都会清掉 prime 缓存
///   （防跨源串流），而详情页预取发生在**播放会话之前** ⇒ 放在会话缓存里
///   会被清掉。
///
/// 【解决什么问题】
///   该源的 master 只有 100 字节，但它指向的**变体列表有 125KB**。
///   代理展开 master 时必须下载这份变体列表，而这一次下载**串行压在
///   播放器的 `/playlist.m3u8` 请求之前** ⇒ 播放器要干等十几秒才拿到
///   播放列表（Windows 真机日志 2026-11-14，VLC 后端：
///     20:39:22 open → 20:39:32 master 展开完成（下载 10343ms））。
///
///   详情页本来就要展开 master 拿首段 ⇒ 顺手把这份 125KB 文本也存下来，
///   播放时代理直接复用 ⇒ **展开耗时归零**。
class DetailPlaylistCache {
  DetailPlaylistCache._();

  static final DetailPlaylistCache instance = DetailPlaylistCache._();

  /// 缓存总字符数上限（约 6 份 125KB 列表）。
  static const int maxChars = 800 * 1024;

  final Map<String, String> _cache = <String, String>{};
  int _chars = 0;

  int get length => _cache.length;

  /// 取缓存的播放列表文本（未命中返回 null）。
  String? get(String url) => _cache[url];

  /// 存入播放列表文本（超上限则拒绝）。
  void put(String url, String text) {
    if (url.isEmpty || text.isEmpty) return;
    if (_cache.containsKey(url)) return;
    if (_chars + text.length > maxChars) return;
    _cache[url] = text;
    _chars += text.length;
  }

  void clear() {
    _cache.clear();
    _chars = 0;
  }
}

/// 🔴 2026-11-09：视频详情页「首段预取」。
///
/// 【目标】
///   用户在详情页看到剧集列表时，就已经在后台把**首段媒体分片**下载好了；
///   点「播放」时 mpv/exo 的第一个分片请求**直接命中本地缓存**，
///   省掉一次 CDN 往返（RTT 0.5~3 秒）⇒ 起播更快。
///
/// 【工作流程】
///   ① 下载播放列表（m3u8）；
///   ② 若是 master（含 `#EXT-X-STREAM-INF`）⇒ 展开第一个变体子列表；
///   ③ 解析出前 N 个媒体分片 URL（相对地址按播放列表 URL 解析）；
///   ④ 并发下载这些分片 → 存入 [DetailSegmentCache]。
///
/// 【为什么走常驻下载器 Isolate】
///   与 `LocalM3u8Proxy` 的回源一致：dart:io 的 TLS 握手在主 isolate
///   同步执行，弱机上单次 0.5~3 秒。详情页预取若在主 isolate 做，
///   会拖慢页面滚动 ⇒ 统一走 [SegmentFetcher]（常驻 worker isolate）。
class DetailPrefetcher {
  DetailPrefetcher._();

  static final DetailPrefetcher instance = DetailPrefetcher._();

  static const int _kMaxPlaylistDepth = 3;
  static const int _kSegmentDownloadConcurrency = 2;

  /// 正在进行的预取任务（同 URL 去重，避免重复下载）。
  static final Map<String, Future<int>> _inflight = <String, Future<int>>{};

  /// 对给定播放地址做首段预取。返回成功预取的分片数（0 表示没成功）。
  ///
  /// 失败一律静默返回 0 —— 预取是**优化**，绝不能影响详情页/播放主流程。
  static Future<int> prefetchFirstSegments(
    String originalUrl, {
    Map<String, String> headers = const {},
    int segmentCount = 2,
  }) {
    if (originalUrl.trim().isEmpty) return Future<int>.value(0);
    final key = originalUrl.trim();
    final existing = _inflight[key];
    if (existing != null) return existing;
    final future = _run(key, headers, segmentCount);
    _inflight[key] = future;
    future.whenComplete(() {
      _inflight.remove(key);
    });
    return future;
  }

  static Future<int> _run(
    String originalUrl,
    Map<String, String> headers,
    int segmentCount,
  ) async {
    try {
      final reqHeaders = _withDefaultHeaders(originalUrl, headers);
      final playlist = await _fetchPlaylist(originalUrl, reqHeaders, 0);
      if (playlist == null) return 0;
      // 🔴🔴 2026-11-14：把**播放列表文本**一并存进 [DetailPlaylistCache]。
      //   代理展开 master 时要再下一次这份 125KB 变体列表，而那次下载
      //   串行压在播放器的 `/playlist.m3u8` 请求之前（Windows 真机日志
      //   2026-11-14：open → master 展开完成耗时 10343ms）。
      //   详情页已经下过了 ⇒ 播放时直接复用，展开耗时归零。
      DetailPlaylistCache.instance.put(playlist.url, playlist.content);
      final segments = _extractSegmentUrls(playlist.content, playlist.url);
      if (segments.isEmpty) return 0;
      final take = segments.take(segmentCount).toList();

      var ok = 0;
      // 小批量并发（2 路）——再多会与用户真正点播放时的下载抢带宽。
      for (var i = 0; i < take.length; i += _kSegmentDownloadConcurrency) {
        final batch = take.skip(i).take(_kSegmentDownloadConcurrency).toList();
        final results = await Future.wait(
          batch.map((u) => _fetchSegment(u, reqHeaders)),
        );
        for (var k = 0; k < batch.length; k++) {
          final body = results[k];
          if (body == null) continue;
          DetailSegmentCache.instance.put(batch[k], body);
          ok++;
        }
      }
      debugPrint('[DetailPrefetcher] 首段预取完成 $originalUrl: '
          '$ok/${take.length} 段, 缓存 ${DetailSegmentCache.instance.totalBytes} bytes');
      return ok;
    } catch (e) {
      debugPrint('[DetailPrefetcher] 首段预取失败 $originalUrl: $e');
      return 0;
    }
  }

  /// 下载播放列表；若是 master 则展开变体，直到拿到 media playlist。
  static Future<({String url, String content})?> _fetchPlaylist(
    String url,
    Map<String, String> headers,
    int depth,
  ) async {
    if (depth >= _kMaxPlaylistDepth) return null;
    final resp = await SegmentFetcher.instance.fetchResponse(url, headers);
    if (resp == null ||
        resp.statusCode < 200 ||
        resp.statusCode >= 300) {
      return null;
    }
    final content = utf8.decode(resp.body, allowMalformed: true);
    if (!content.contains('#EXTM3U')) return null;

    // master ⇒ 取第一个变体继续展开。
    if (content.contains('#EXT-X-STREAM-INF')) {
      final variant = _firstVariantUrl(content, url);
      if (variant == null) return null;
      return _fetchPlaylist(variant, headers, depth + 1);
    }
    return (url: url, content: content);
  }

  /// 取 master 里**第一个**变体的 URI（绝对化）。
  static String? _firstVariantUrl(String content, String baseUrl) {
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (!t.startsWith('#EXT-X-STREAM-INF')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final u = lines[j].trim();
        if (u.isEmpty || u.startsWith('#')) continue;
        return _resolve(u, baseUrl);
      }
    }
    return null;
  }

  /// 从 media playlist 里提取媒体分片 URL（绝对化）。
  static List<String> _extractSegmentUrls(String content, String baseUrl) {
    final out = <String>[];
    final lines = content.split('\n');
    for (final raw in lines) {
      final t = raw.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      // 跳过子列表（再次嵌套的 m3u8）
      if (t.contains('.m3u8') || t.contains('.m3u')) continue;
      out.add(_resolve(t, baseUrl));
    }
    return out;
  }

  static String _resolve(String url, String baseUrl) {
    try {
      return Uri.parse(baseUrl).resolve(url).toString();
    } catch (_) {
      return url;
    }
  }

  static Future<Uint8List?> _fetchSegment(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final resp = await SegmentFetcher.instance.fetchResponse(url, headers);
      if (resp == null ||
          resp.statusCode < 200 ||
          resp.statusCode >= 300) {
        return null;
      }
      // 🔴🔴🔴 2026-12-03：详情页预取的是**媒体分片**，同样可能是「伪装容器」
      //   分片（如 `play.ly166.com` 的 `.png` 里塞 188 对齐 TS 栅格）。
      //   这里不剥，缓存里就留了带 PNG 头的字节，播放时经
      //   `DetailSegmentCache` 直接吐出 ⇒ mpv 的 hls demuxer 按内容探测
      //   判成 png ⇒ 总时长爆成 PTS 回绕周期、无法快进。
      return stripDisguisedContainerPrefix(resp.body);
    } catch (_) {
      return null;
    }
  }

  /// 补齐 CDN 常用的请求头（Origin/Referer/User-Agent）。
  ///
  /// ⚠️ 必须与代理侧 [_segmentRequestHeaders] 的口径一致，否则部分 CDN
  ///   会因 Referer 不匹配拒绝预取请求（403）。
  static Map<String, String> _withDefaultHeaders(
    String url,
    Map<String, String> headers,
  ) {
    final out = Map<String, String>.from(headers);
    try {
      final uri = Uri.parse(url);
      out.putIfAbsent('Origin', () => '${uri.scheme}://${uri.host}');
      out.putIfAbsent('Referer', () => '${uri.scheme}://${uri.host}/');
    } catch (_) {
      // URL 解析失败就不加
    }
    out.putIfAbsent(
      'User-Agent',
      () =>
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36'
              ' (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
    );
    out.putIfAbsent('Accept', () => '*/*');
    return out;
  }
}
