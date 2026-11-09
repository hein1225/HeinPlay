/// 🔴🔴🔴 2026-11-06（HeinPlay 本地 fork，**方案 A**）：**本地裁剪 M3U8**。
///
/// ## 它解决什么
///
/// 真机 hilog 2026-10-24 起播裁剪机制依赖「本地代理返回裁剪后的列表」。
/// 但 `AdFilterEngine.filterM3u8` 在**去广告关闭**时直接 `return null`
/// ⇒ 代理实例从未创建 ⇒ 起播裁剪 / 分片预热 / 缓存复用**全部失效**。
/// 后果：AVPlayer 从**第 0 片（片头）**起播，再 seek 到续播点 ⇒
/// 用户看到「闪一下片头」；且鸿蒙 PREPARED 态 seek ⇒ 5400103 死结。
///
/// ## 方案 A（不用全局代理）
///
/// 不启本地代理，改为在**应用沙盒里生成一份裁剪后的 m3u8 文件**，
/// 把分片 URI 与 `#EXT-X-KEY` 的 URI 全部**绝对化**为 https，
/// 让 AVPlayer 播这个本地文件：
///
/// ```
/// file:///data/storage/el2/base/haps/entry/files/trimmed/xxxx.m3u8
/// ```
///
/// ⇒ 列表第 0 片 = 落点片 ⇒ AVPlayer **直接起播、完全不需要 seek**
/// ⇒ 不闪开头，也不踩 PREPARED 态 seek 的 5400103 死结。
///
/// ## 为什么必须绝对化分片 URI（真机/容器实测）
///
/// 容器内 curl 两个真实源：
///
/// ```
/// 源1 bfikuncdn：playlist 在 bfikuncdn，分片在 kkzycdn.com:65（**跨主机**）
///     #EXTINF:3.337,
///     https://kkzycdn.com:65/20241129/kK0yqtfz/4390kb/hls/YjBimTGI.ts
/// 源2 fengbao12：分片是**相对路径**
///     #EXTINF:3,
///     0000000.ts
/// ```
///
/// ⇒ 分片 URI 一旦保持相对，就会按**本地文件的基址**解析（file:// 目录），
/// 必然 404；跨主机的相对路径同理。**必须全部绝对化**。
///
/// ## 鸿蒙 SDK 契约（方案 A 的原生前置条件）
///
/// 官方《使用AVPlayer设置播放URL(ArkTS)》"情况四/五"明确支持
/// 「本地 m3u8 文件播放在线流媒体资源」，但**必须**走：
///
/// ```ts
/// let mediaSource = media.createMediaSourceWithUrl(fdUrl, headers);
/// mediaSource.setMimeType(media.AVMimeTypes.APPLICATION_M3U8);
/// await avPlayer.setMediaSource(mediaSource, playbackStrategy);
/// ```
///
/// ⚠️ **不能**用 `avPlayer.url = "fd://N"` —— 那走本地 demuxer 管线，
/// 不做 m3u8 解析（MIME type 正是 HLS 解析器的开关）。
///
/// ## 为什么分片仍能带上请求头
///
/// 官方本地 m3u8 示例里**刻意传了 headers**（本地 playlist 无网络请求，
/// header 唯一的用处就是拉远程分片）⇒ 分片/密钥请求继承 MediaSource header
/// 是官方设计意图。本实现把 Referer/UA/Cookie 一并下发。
///
/// ## 时间轴换算（关键不变量）
///
/// 裁剪后列表的第 0 片 = 落点片 ⇒ 播放器的 position/duration 是
/// **相对落点**的轴。宿主侧对外暴露的 position 必须是**用户轴**
/// ⇒ 需要一个固定偏移 `trimOffsetMs`（= 落点片在原始名义轴上的起点）。
///
/// 与代理模式的 `LocalM3u8Proxy.trimOffsetMs` 语义完全一致，
/// 这样 `video_player_backend_impl.dart` 的换算逻辑可以复用同一套口径。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../utils/windows_logger.dart';
import 'hls_prefetch_window.dart';

/// 一份「已裁剪、已绝对化」的本地 M3U8。
class TrimmedM3u8 {
  /// 本地文件路径（**不是** file:// URL）。
  final String filePath;

  /// 落点片在**原始名义轴**上的起点（毫秒）。
  ///
  /// 播放器读到的是「相对落点」的轴，宿主侧要换算回用户轴，
  /// 靠的就是这个偏移（与代理模式的 `trimOffsetMs` 同语义）。
  final int trimOffsetMs;

  /// 裁剪后列表里的分片 URL（绝对 https），下标与播放列表一一对应。
  final List<String> segmentUrls;

  /// 每个分片在**裁剪后列表名义轴**上的起点（毫秒），与 [segmentUrls] 同序等长。
  final List<int> segmentStartMs;

  /// 落点片在**原始列表**里的下标（用于诊断）。
  final int startIndex;

  const TrimmedM3u8({
    required this.filePath,
    required this.trimOffsetMs,
    required this.segmentUrls,
    required this.segmentStartMs,
    required this.startIndex,
  });

  /// 供播放器使用的 file:// URL。
  String get fileUri => Uri.file(filePath).toString();
}

/// 🔴 方案 A 的核心：**下载 → 展开 → 裁剪 → 绝对化 → 落盘**。
///
/// 返回 null 表示**失败**，调用方必须回退到原始 URL（直连）
/// —— 宁可闪开头，也不要播不出来。
class LocalTrimmedM3u8Builder {
  LocalTrimmedM3u8Builder._();

  /// 🔴 裁剪结果的**短期缓存**。
  ///
  /// 【为什么需要】详情页预载（PrecacheService）会提前把裁剪列表生成好；
  /// 起播时再生成一次就是重复下载 master（真机实测 ~3 秒）。
  /// ⇒ 预载与起播共用同一份缓存 ⇒ 起播**零下载、零展开**。
  ///
  /// 键 = `原始地址|落点`，落点不同则裁剪结果不同，必须分开缓存。
  static final Map<String, TrimmedM3u8> _cache = {};

  /// 缓存条目上限（防止无限增长）。
  static const int _kCacheMax = 8;

  /// 🔴🔴🔴 **当前生效的裁剪偏移**（毫秒）。
  ///
  /// 【为什么需要】方案 A 下**没有本地代理实例**，而播放后端原来是从
  /// `LocalM3u8Proxy.currentInstance?.trimOffsetMs` 取这个偏移的
  /// （用于把播放器的「相对落点轴」换算回「用户轴」）。
  /// ⇒ 方案 A 必须另设一个通道，否则 position/duration 会整体偏移一个落点。
  ///
  /// 语义与代理模式的 `trimOffsetMs` **完全一致** ⇒ 换算逻辑可复用同一套口径。
  static int _activeTrimOffsetMs = 0;

  /// 当前生效的裁剪偏移（毫秒）；0 表示未裁剪。
  static int get activeTrimOffsetMs => _activeTrimOffsetMs;

  /// 🔴🔴🔴 2026-11-06：**原始源地址**（用于给分片请求派生正确的 Referer）。
  ///
  /// 【为什么需要】方案 A 下播放器拿到的是 `file://` 本地列表，
  /// 而分片实际来自**远程 CDN** ⇒ Referer/Origin 必须按**原始源**给，
  /// 否则 CDN 校验失败（403）。
  static String? _activeSourceUrl;

  /// 当前生效的原始源地址（http/https）；null 表示无。
  static String? get sourceUrl => _activeSourceUrl;

  /// 记录当前生效的裁剪偏移（供播放后端换算轴）。
  static void setActiveTrim(int ms, {String? sourceUrl}) {
    _activeTrimOffsetMs = ms;
    if (sourceUrl != null) {
      _activeSourceUrl = sourceUrl;
    }
  }

  /// 清空裁剪偏移（换源/销毁时调用）。
  ///
  /// ⚠️ **只清「生效状态」，不清缓存** —— 缓存是详情页预载与起播之间的
  ///   复用机制（预载生成好、起播零下载），清掉就白预载了。
  ///   缓存条目本身有上限（[_kCacheMax]）与过期文件清理，不会无限增长。
  static void clearActiveTrim() {
    _activeTrimOffsetMs = 0;
    _activeSourceUrl = null;
  }

  /// 清空**全部**状态（含缓存）—— 退出播放页时调用。
  static void clearAll() {
    clearActiveTrim();
    _cache.clear();
  }

  static String _cacheKey(String playlistUrl, int startAtMs) =>
      '$playlistUrl|$startAtMs';

  /// 🔴 **预热**：提前生成裁剪列表（详情页预载用）。
  ///
  /// 失败只记录日志，不抛 —— 预载失败不影响详情页打开。
  static Future<void> prime({
    required String playlistUrl,
    required Map<String, String> headers,
    required int startAtMs,
  }) async {
    try {
      await build(
        playlistUrl: playlistUrl,
        headers: headers,
        startAtMs: startAtMs,
      );
    } catch (e) {
      WindowsLogger.log('LocalTrimmedM3u8', '预热失败（忽略）: $e');
    }
  }

  /// 生成裁剪后的本地 m3u8 文件。
  ///
  /// - [playlistUrl] —— 原始 master/media playlist 地址；
  /// - [headers] —— 请求头（Referer/UA/Cookie 等），下载与分片请求共用；
  /// - [startAtMs] —— 起播落点（用户轴，毫秒）；≤0 表示从片头播（不裁剪）；
  /// - [httpGet] —— 下载函数（便于测试注入；默认用 dart:io HttpClient）。
  ///
  /// 返回 null ⇒ 失败（调用方回退直连）。
  static Future<TrimmedM3u8?> build({
    required String playlistUrl,
    required Map<String, String> headers,
    required int startAtMs,
    Future<String?> Function(String url, Map<String, String> headers)? httpGet,
  }) async {
    final key = _cacheKey(playlistUrl, startAtMs);
    final cached = _cache[key];
    if (cached != null) {
      WindowsLogger.log(
        'LocalTrimmedM3u8',
        '命中裁剪缓存: ${cached.filePath}',
      );
      return cached;
    }
    final result = await _buildUncached(
      playlistUrl: playlistUrl,
      headers: headers,
      startAtMs: startAtMs,
      httpGet: httpGet,
    );
    if (result != null) {
      if (_cache.length >= _kCacheMax) {
        _cache.remove(_cache.keys.first);
      }
      _cache[key] = result;
    }
    return result;
  }

  static Future<TrimmedM3u8?> _buildUncached({
    required String playlistUrl,
    required Map<String, String> headers,
    required int startAtMs,
    Future<String?> Function(String url, Map<String, String> headers)? httpGet,
  }) async {
    final get = httpGet ?? _defaultGet;
    try {
      // ── 1. 下载 master ──
      final masterText = await get(playlistUrl, headers);
      if (masterText == null || masterText.trim().isEmpty) {
        WindowsLogger.log(
          'LocalTrimmedM3u8',
          'master 下载失败: $playlistUrl',
        );
        return null;
      }
      if (!masterText.trim().startsWith('#EXTM3U')) {
        WindowsLogger.log(
          'LocalTrimmedM3u8',
          '内容不是 M3U8，跳过（按直连处理）',
        );
        return null;
      }

      // ── 2. master → media 两级展开 ──
      //    只取**最高清晰度**变体（与既有行为一致：AVPlayer 的 ABR 在
      //    裁剪后的单层列表上无法再做 ABR，故这里必须选定一个变体）。
      final baseUri = Uri.parse(playlistUrl);
      var mediaUrl = playlistUrl;
      var mediaText = masterText;
      final variantUri = _pickBestVariantUri(masterText, baseUri);
      if (variantUri != null) {
        final variantText = await get(variantUri, headers);
        if (variantText != null && variantText.trim().startsWith('#EXTM3U')) {
          mediaUrl = variantUri;
          mediaText = variantText;
        } else {
          WindowsLogger.log(
            'LocalTrimmedM3u8',
            '变体下载失败，回退用 master: $variantUri',
          );
        }
      }

      // ── 3. 解析分片表（原始名义轴） ──
      final parsed = _parseSegments(mediaText, mediaUrl);
      if (parsed.urls.isEmpty) {
        WindowsLogger.log('LocalTrimmedM3u8', '未解析到任何分片，跳过');
        return null;
      }

      // ── 4. 定位落点片 ──
      var startIndex = 0;
      var trimOffsetMs = 0;
      if (startAtMs > 0) {
        final idx = indexForPosition(parsed.starts, startAtMs);
        if (idx < 0) {
          WindowsLogger.log('LocalTrimmedM3u8', '落点定位失败，跳过');
          return null;
        }
        startIndex = idx;
        trimOffsetMs = parsed.starts[idx];
        WindowsLogger.log(
          'LocalTrimmedM3u8',
          '落点定位: ${startAtMs}ms ⇒ 第 $startIndex 片，'
          'offset=${trimOffsetMs}ms',
        );
      }

      // ── 5. 裁剪 + 绝对化 → 落盘 ──
      final trimmedText = _trimAndAbsolutize(
        mediaText,
        mediaUrl,
        startIndex,
      );
      if (trimmedText == null) {
        WindowsLogger.log('LocalTrimmedM3u8', '裁剪失败，跳过');
        return null;
      }

      final filePath = await _writeTempPlaylist(trimmedText);

      // 裁剪后的分片表（用于宿主侧换算与诊断）。
      final trimmedParsed = _parseSegments(trimmedText, mediaUrl);

      WindowsLogger.log(
        'LocalTrimmedM3u8',
        '已生成本地裁剪列表: $filePath '
        '（第 $startIndex 片起，${trimmedParsed.urls.length} 段）',
      );
      // 🔴🔴🔴 2026-11-06：**分片可达性探测**（诊断用，不影响播放路径）。
      //
      // 【为什么需要】真机故障（hilog 2026-11-06 15:01:37）：AVPlayer 报
      //   `5411003 BusinessError: IO Network Abnormal … 0000474.ts`
      //   ⇒ 分片下载失败。但**无法区分**「源/网络不可达」与「AVPlayer 网络栈
      //   的问题」——因为分片是 AVPlayer 自己拉的，dart 栈从没试过。
      //   用 dart 栈（Range 请求 1KB）探一次，落点分片能拉到 ⇒ 源没问题，
      //   问题在播放器网络栈；拉不到 ⇒ 源/网络本身不通（换源才能解决）。
      if (trimmedParsed.urls.isNotEmpty) {
        unawaited(
          probeSegmentReachable(
            trimmedParsed.urls.first,
            headers,
          ),
        );
      }
      return TrimmedM3u8(
        filePath: filePath,
        trimOffsetMs: trimOffsetMs,
        segmentUrls: trimmedParsed.urls,
        segmentStartMs: trimmedParsed.starts,
        startIndex: startIndex,
      );
    } catch (e) {
      WindowsLogger.log('LocalTrimmedM3u8', '构建失败（回退直连）: $e');
      return null;
    }
  }

  /// 🔴🔴🔴 2026-11-06：**分片可达性探测**（纯诊断，不改变播放行为）。
  ///
  /// 用 dart:io HttpClient 发一个 **Range: bytes=0-1023** 的请求（只取 1KB，
  /// 流量可忽略），判断「该源的分片在当前设备网络上能不能下载」。
  ///
  /// 【判读】
  ///  · 探测成功 ⇒ 源与网络都通 ⇒ 播放器拉分片失败是**播放器网络栈/请求头**问题；
  ///  · 探测失败 ⇒ **源或网络本身不通** ⇒ 换源才有可能播出来，
  ///    重试播放器、重建播放器都没用。
  static Future<bool> probeSegmentReachable(
    String segmentUrl,
    Map<String, String> headers,
  ) async {
    HttpClient? client;
    try {
      client = HttpClient();
      final uri = Uri.parse(segmentUrl);
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      headers.forEach((k, v) {
        try {
          req.headers.set(k, v);
        } catch (_) {
          // 忽略单个非法 header。
        }
      });
      try {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1023');
      } catch (_) {
        // 忽略 Range 不被支持的情况。
      }
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final ok = resp.statusCode == 200 || resp.statusCode == 206;
      await resp.drain<void>();
      WindowsLogger.log(
        'LocalTrimmedM3u8',
        ok
            ? '分片可达性探测：✅ 成功（dart 栈能拉到该分片，源/网络正常）'
            : '分片可达性探测：❌ 失败 status=${resp.statusCode} '
                  '⇒ 该源分片在当前网络不可达（换源才可能播出）',
      );
      return ok;
    } catch (e) {
      WindowsLogger.log(
        'LocalTrimmedM3u8',
        '分片可达性探测：❌ 异常（$e）⇒ 该源分片在当前网络不可达'
        '（换源才可能播出）',
      );
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// 默认下载实现：用 dart:io HttpClient（不引入 http 包依赖）。
  static Future<String?> _defaultGet(
    String url,
    Map<String, String> headers,
  ) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse(url);
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 15));
      headers.forEach((k, v) {
        // 忽略非法 header 名/值，避免整个请求失败。
        try {
          req.headers.set(k, v);
        } catch (_) {
          // 忽略单个非法 header。
        }
      });
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) return null;
      return await resp.transform(utf8.decoder).join();
    } catch (e) {
      WindowsLogger.log('LocalTrimmedM3u8', '下载异常 $url: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 选出最高清晰度变体（绝对 URL）；非 master 返回 null。
  static String? _pickBestVariantUri(String content, Uri baseUri) {
    final lines = content.replaceAll('\r\n', '\n').split('\n');
    final variants = <({String uri, int bandwidth, int height})>[];
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (!t.startsWith('#EXT-X-STREAM-INF')) continue;
      final bandwidth =
          int.tryParse(_attr(t, 'BANDWIDTH') ?? '') ??
              int.tryParse(_attr(t, 'AVERAGE-BANDWIDTH') ?? '') ??
              0;
      final res = _attr(t, 'RESOLUTION');
      int height = 0;
      if (res != null) {
        final parts = res.toLowerCase().split('x');
        if (parts.length == 2) height = int.tryParse(parts[1]) ?? 0;
      }
      // 变体 URI：标准写法在下一行；行内写法在 URI="..." 属性里。
      String? uri;
      final inline = RegExp(r'URI="([^"]+)"').firstMatch(t);
      if (inline != null) {
        uri = inline.group(1);
      } else if (i + 1 < lines.length) {
        final next = lines[i + 1].trim();
        if (next.isNotEmpty && !next.startsWith('#')) uri = next;
      }
      if (uri == null || uri.isEmpty) continue;
      variants.add((uri: uri, bandwidth: bandwidth, height: height));
    }
    if (variants.isEmpty) return null;
    // 优先按分辨率、再按码率排序（与既有 M3u8Utils 口径一致）。
    variants.sort((a, b) {
      if (a.height != b.height) return b.height.compareTo(a.height);
      return b.bandwidth.compareTo(a.bandwidth);
    });
    final best = variants.first.uri;
    if (best.startsWith('http://') || best.startsWith('https://')) return best;
    return baseUri.resolve(best).toString();
  }

  static String? _attr(String line, String name) {
    final m = RegExp('$name=("?)([^",]*)\\1').firstMatch(line);
    return m?.group(2);
  }

  /// 解析分片表：返回绝对 URL 与**原始名义轴**起点。
  static ({List<String> urls, List<int> starts}) _parseSegments(
    String content,
    String baseUrl,
  ) {
    final baseUri = Uri.parse(baseUrl);
    final lines = content.replaceAll('\r\n', '\n').split('\n');
    final urls = <String>[];
    final starts = <int>[];
    var accMs = 0;
    var pendingMs = 0;
    var hasPending = false;
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.isEmpty) continue;
      if (t.startsWith('#EXTINF')) {
        final m = RegExp(r'#EXTINF:\s*([\d.]+)').firstMatch(t);
        pendingMs = m != null ? (double.parse(m.group(1)!) * 1000).round() : 0;
        hasPending = true;
        continue;
      }
      if (t.startsWith('#')) {
        // master 的变体行不是分片。
        if (t.startsWith('#EXT-X-STREAM-INF') && i + 1 < lines.length) {
          i++; // 跳过下一行的变体 URI。
        }
        continue;
      }
      // 媒体分片行。
      final abs = (t.startsWith('http://') || t.startsWith('https://'))
          ? t
          : baseUri.resolve(t).toString();
      urls.add(abs);
      starts.add(accMs);
      accMs += hasPending ? pendingMs : 0;
      hasPending = false;
      pendingMs = 0;
    }
    return (urls: urls, starts: starts);
  }

  /// 裁剪到 [startIndex] 片，并把分片 URI 与 `#EXT-X-KEY` URI 全部绝对化。
  ///
  /// 🔴 **关键不变量**：裁剪后列表的**第 0 片必须有对应的 `#EXTINF`**。
  ///
  /// 真机实证根因（hilog 2026-10-24 21:50:14）：AVPlayer 的 seek 需要
  /// 完整索引（每片时长 → 累计时间 → 定位关键帧），首片时长缺失 ⇒
  /// 索引损坏 ⇒ 定位失败 ⇒ 媒体服务报 5400103。
  /// ⇒ 必须从落点片**最近的 #EXTINF 行**开始保留（不是从 URL 行开始）。
  static String? _trimAndAbsolutize(
    String content,
    String baseUrl,
    int startIndex,
  ) {
    final baseUri = Uri.parse(baseUrl);
    final lines = content.replaceAll('\r\n', '\n').split('\n');

    // 定位落点片所在的**行号**（按解析后的分片顺序数）。
    var cut = -1;
    var segIdx = -1;
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      segIdx++;
      if (segIdx == startIndex) {
        cut = i;
        break;
      }
    }
    if (cut < 0) return null;

    // 回退到最近的 #EXTINF 行（保住「第 0 片有 #EXTINF」的不变量）。
    var start = cut;
    while (start > 0 && !lines[start].trim().startsWith('#EXTINF')) {
      start--;
    }
    if (start >= cut) start = cut;

    final out = <String>[];

    // 头部标签：从头保留到第一个 #EXTINF 之前。
    for (var i = 0; i < start; i++) {
      final t = lines[i].trim();
      if (t.startsWith('#EXTINF')) break;
      if (t.startsWith('#EXT-X-ENDLIST')) continue;
      if (t.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        out.add('#EXT-X-MEDIA-SEQUENCE:$startIndex');
        continue;
      }
      out.add(_absolutizeUriAttrs(t, baseUri));
    }

    // 分片主体：从落点片的 #EXTINF 开始，逐行处理。
    for (var i = start; i < lines.length; i++) {
      final raw = lines[i];
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (t.startsWith('#EXTINF')) {
        out.add(raw);
        continue;
      }
      if (t.startsWith('#')) {
        out.add(_absolutizeUriAttrs(raw, baseUri));
        continue;
      }
      // 分片 URI 行 ⇒ 绝对化。
      out.add(_absolutize(t, baseUri));
    }

    // 兜底：若首片仍无 #EXTINF（异常列表），放弃裁剪，返回完整列表。
    if (out.isEmpty) return null;
    final firstSegIdx = out.indexWhere(
      (l) => l.trim().isNotEmpty && !l.trim().startsWith('#'),
    );
    if (firstSegIdx <= 0) {
      final hasExtinfBefore = out
          .take(firstSegIdx < 0 ? out.length : firstSegIdx)
          .any((l) => l.trim().startsWith('#EXTINF'));
      if (!hasExtinfBefore) {
        // 首个分片前没有任何 #EXTINF ⇒ 索引会损坏 ⇒ 不裁剪。
        return null;
      }
    }
    return out.join('\n');
  }

  /// 绝对化一行里的 `URI="..."` 属性（用于 `#EXT-X-KEY` 等）。
  static String _absolutizeUriAttrs(String line, Uri baseUri) {
    if (!line.contains('URI=')) return line;
    return line.replaceAllMapped(
      RegExp(r'URI="([^"]+)"'),
      (m) {
        final raw = m.group(1)!;
        return 'URI="${_absolutize(raw, baseUri)}"';
      },
    );
  }

  /// 绝对化一个 URI（已是 http/https 的原样返回）。
  static String _absolutize(String uri, Uri baseUri) {
    if (uri.startsWith('http://') || uri.startsWith('https://')) return uri;
    if (uri.startsWith('data:')) return uri;
    try {
      return baseUri.resolve(uri).toString();
    } catch (_) {
      return uri;
    }
  }

  /// 把裁剪后的列表写到应用沙盒，返回文件路径。
  static Future<String> _writeTempPlaylist(String text) async {
    final dir = await _trimDir();
    final name =
        'trimmed_${DateTime.now().millisecondsSinceEpoch}_${text.hashCode.abs()}.m3u8';
    final file = File('${dir.path}/$name');
    await file.writeAsString(text, flush: true);
    return file.path;
  }

  static Directory? _cachedDir;

  static Future<Directory> _trimDir() async {
    if (_cachedDir != null) return _cachedDir!;
    Directory dir;
    try {
      final base = await getApplicationSupportDirectory();
      dir = Directory('${base.path}/trimmed_m3u8');
    } catch (e) {
      WindowsLogger.log('LocalTrimmedM3u8', '沙盒目录获取失败，改用临时目录: $e');
      // 🔴 2026-11-06：临时目录也可能失败（单元测试环境无平台通道），
      //   此时退到系统临时目录 ⇒ 保证「写文件」这一步永远不失败。
      try {
        dir = Directory('${(await getTemporaryDirectory()).path}/trimmed_m3u8');
      } catch (_) {
        dir = Directory('${Directory.systemTemp.path}/trimmed_m3u8');
      }
    }
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cachedDir = dir;
    return dir;
  }

  /// 清理过期的裁剪文件（避免沙盒无限增长）。
  static Future<void> cleanupOldFiles({Duration maxAge = const Duration(minutes: 30)}) async {
    try {
      final dir = await _trimDir();
      final now = DateTime.now();
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final stat = await entity.stat();
        if (now.difference(stat.modified) > maxAge) {
          try {
            await entity.delete();
          } catch (_) {
            // 忽略删除失败（文件可能仍被播放器占用）。
          }
        }
      }
    } catch (e) {
      WindowsLogger.log('LocalTrimmedM3u8', '清理失败（忽略）: $e');
    }
  }
}
