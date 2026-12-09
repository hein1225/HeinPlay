import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'ad_filter_service.dart';
import 'local_m3u8_proxy.dart';
import 'm3u8_ad_filter.dart';
import 'm3u8_utils.dart';
import 'user_data_service.dart';
import '../utils/app_logger.dart';
import '../platform/device_utils.dart';
import '../player/player_backend_factory.dart';
import '../utils/windows_logger.dart';

/// 短期解析缓存条目（1.4.2 F1）。
class _CachedPlaylist {
  final String playlistUrl;
  final DateTime at;
  _CachedPlaylist({required this.playlistUrl, required this.at});

  int get ageMs => DateTime.now().difference(at).inMilliseconds;

  /// 是否已被真正的起播流程**消费**（命中缓存并交给播放器）。
  ///
  /// 用于「详情页预取后用户没播放就离开」时的代理回收：
  /// 已被消费 ⇒ 说明用户确实在播，绝不能回收代理。
  bool consumed = false;
}

class AdFilterEngine {
  static LocalM3u8Proxy? _proxy;

  // ===== 🔴 2026-11-04（1.4.2 F1）：短期解析缓存 =====
  //
  // 【为什么需要】1.4.2 新增「详情页首段预取」后，同一个源的 M3U8 会被解析两次：
  //   详情页预取一次、真正起播时再一次。若第二次又从头下载 + 过滤 + 重写 +
  //   setPlaylist：① 白白多一次 M3U8 下载与过滤；② setPlaylist 会把刚预热的
  //   缓存清掉 ⇒ 详情页预取完全白做，起播反而更慢。
  //
  // 【修法】按 (源类型 + 原始 URL + 后端 + 去广告开关) 记一份短期缓存，
  //   命中时直接返回同一个代理地址，不再重复解析 ⇒ 预热成果得以保留。
  //
  // 【安全边界】key 含原始 URL ⇒ 换集/换源不会串；TTL 90s ⇒ 列表变化自动失效；
  //   还要求代理仍挂着同一份播放列表 ⇒ 换源后自动失效。
  static final Map<String, _CachedPlaylist> _playlistCache = {};
  static const Duration _playlistCacheTtl = Duration(seconds: 90);

  /// 释放代理：仅当当前代理播放的仍是 [playlistUrl] 时才释放。
  static Future<void> disposeIfUnchanged(String playlistUrl) async {
    final proxy = _proxy;
    if (proxy == null) return;
    final current = proxy.playlistUrl;
    if (current != null && current != playlistUrl) return;
    // 已被起播流程消费过 ⇒ 用户确实在播，绝不能回收代理。
    final consumed = _playlistCache.values.any((c) => c.consumed);
    if (consumed) return;
    _playlistCache.clear();
    _proxy = null;
    await proxy.stop();
  }

  /// 🔴🔴 2026-11-04（1.4.2 F1）：预取阶段预热「起播关键段」。
  ///
  /// 【为什么需要】详情页首段预取（PrecacheService）只把**播放列表**解析好了，
  ///   但**分片字节**还没下载 ⇒ 起播时播放器仍要现拉头部段（4 段串行 ≈ 2.7s）。
  ///   本方法把「落点段 + 建索引头部段」提前预热，起播时首次请求直接命中缓存。
  ///
  /// [position]：续播落点（毫秒）。
  static void primeStartSegments({Duration? position}) {
    try {
      _proxy?.primeStartSegments(position: position);
    } catch (e) {
      AppLogger.log('AdFilterEngine', '起播关键段预热失败（忽略）: $e');
    }
  }

  /// 🔴🔴 2026-11-06（方案甲）：去广告关闭时，是否仍应走**本地代理透传**？
  ///
  /// 【判据】用户开启了「详情页首段预取」——
  ///   该收益**只能**通过本地代理的缓存兑现：预热下来的分片字节只在代理
  ///   出口命中，播放器直连 CDN 时那份缓存永远用不上。
  ///
  /// 【与去广告开关的关系】去广告开关管「要不要删广告片段」，本方法管
  ///   「要不要走代理链路」——两个维度，合并会让用户无法表达
  ///   「不要删广告，但也想要起播加速」。
  ///
  /// 【读取失败时按直连处理】宁可少一次预载，也不要在异常时把播放链路
  ///   意外切到代理上。
  static Future<bool> shouldUsePassthroughProxy() async {
    try {
      if (await UserDataService.getPrecacheOnDetail()) return true;
    } catch (e) {
      WindowsLogger.log(
        'AdFilterEngine',
        ' 透传代理开关读取失败（按直连处理）: $e',
      );
    }
    return false;
  }

  static Future<String?> filterM3u8({
    required String sourceType,
    required String originalUrl,
    Map<String, String> headers = const {},
    /// 🔴 2026-11-04（1.4.2）本次实际生效的播放后端。
    ///
    /// 详情页首段预取必须与起播用**同一后端**解析，否则预取的播放列表与
    /// 分片字节与起播要的**逐字节不同** ⇒ 缓存命中不了 ⇒ 预取白做。
    /// 传 null 时回退到全局默认（保持旧行为）。
    PlayerBackendType? backend,
  }) async {
    final enabled = await AdFilterService.isEnabled();
    final isComputer = DeviceUtils.isComputer;
    // 去广告后残留的孤立 EXT-X-DISCONTINUITY 会让 mpv 重置时间轴、从头重播，
    // 但本工程唯一后端恒为 mpv —— 改前此处按 `useFvp`（= 后端 == fvp）判定，
    // 而 fvp 已整体移除且 `availableBackends` 恒为 [mpv]，故该判定恒为 false：
    // 「清理断点」在本工程**从未开启**，保持不变。
    final selBackend = backend ?? await UserDataService.getPlayerBackend();
    final effectiveBackend =
        PlayerBackendFactory.availableBackends.contains(selBackend)
            ? selBackend
            : PlayerBackendFactory.platformDefault;

    // 🔴🔴 2026-11-06（方案甲）：**透传代理模式**。
    //
    // 【为什么需要】去广告关闭时本函数原先直接 `return null` ⇒ 播放器直连 CDN，
    //   而「详情页首段预取」预热出来的分片字节存在**本地代理的缓存**里，
    //   直连路径根本不过代理 ⇒ 这份缓存永远用不上 ⇒ 预载开关形同虚设。
    //
    // 【本模式做什么】去广告关闭、但用户开启了「详情页首段预取」时仍走代理：
    //     · 代理内**不做广告过滤**（filterEnabled=false ⇒ 原样转发列表）；
    //     · **不做 PTS 平移**（见下方 setPtsNormalize ⇒ 整段缓冲/改字节全免，
    //       这也是 11-04 规律性卡顿那条路的根因，必须关）；
    //     · 不做 discontinuity 清理（过滤分支才生效，透传天然不做）。
    //   其余代理配置与「去广告开着但源里没广告」一致 ⇒ 风险面已知。
    final usePassthroughProxy = !enabled && await shouldUsePassthroughProxy();
    // 🔴🔴 2026-11-04（1.4.2 F1）：短期解析缓存命中 ⇒ 直接复用代理地址，
    //   不再重复解析，也不再 setPlaylist（保留已预热的头部段字节）。
    final cacheKey = '$sourceType|$originalUrl|${effectiveBackend.name}|$enabled';
    final cached = _playlistCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.at) < _playlistCacheTtl) {
      final proxy = _proxy;
      if (proxy != null && proxy.playlistUrl == cached.playlistUrl) {
        // 🔴 标记已被起播流程消费 ⇒ 后续「详情页预取超时回收」不得再释放代理。
        cached.consumed = true;
        WindowsLogger.log(
          'AdFilterEngine',
          ' 命中短期解析缓存（${cached.ageMs}ms 前解析过），复用代理播放列表：'
          '${cached.playlistUrl}',
        );
        return cached.playlistUrl;
      }
      _playlistCache.remove(cacheKey);
    }
    WindowsLogger.log(
      'AdFilterEngine',
      '去广告开关=$enabled, 电脑版=$isComputer, 后端=$effectiveBackend, 清理断点=false',
    );

    // 改前此处按「后端 == 已移除的 fvp」判定是否强制走本地代理透传。
    // 该后端已整体移除且 `availableBackends` 恒为 [mpv]，
    // 判定恒为 false ⇒ 本工程**从不**强制代理透传，保持原行为（相关分支已删除）。

    final lowerUrl = originalUrl.toLowerCase();
    var isM3u8 =
        lowerUrl.contains('.m3u8') ||
        lowerUrl.contains('/hls/') ||
        lowerUrl.contains('application/vnd.apple.mpegurl') ||
        lowerUrl.contains('audio/x-mpegurl');
    // 透传平台即便 URL 没有 .m3u8 后缀（如 catchup
    // 回放地址 ?playbackbegin=...）也可能返回 M3U8/TS 流，需要下载后按内容判定，
    // 不能仅凭后缀就跳过；其余平台保持历史行为：不像 M3U8 直接跳过。
    // 🔴🔴 2026-10-23：**HTML 播放器页入口**也不能跳过。
    //
    // 实测（Windows 真机，jinyingzy.com 源）：
    //   播放地址 `https://hd.kuktxu.com/play/eXD5yD8e` 无 .m3u8 后缀，
    //   服务器返回 1593 字节的 HTML（content-type: text/html），
    //   页面内用 hls.js 播放 `.../eXD5yD8e/index.m3u8`。
    //
    // 旧逻辑在这里直接 return null → 播放器**直连 HTML**：
    //   mpv 把 HTML 当媒体打开 → **画面卡住、总时长读不出来**。
    //
    // 现在改为：像直链媒体文件（.mp4/.ts/…）的 URL 才直接跳过；
    // 其余（无后缀/未知后缀）先限量嗅探内容，确认是 HTML 就把内嵌的
    // m3u8 取出来继续走代理流程。
    final skipByExtension = M3u8Utils.looksLikeDirectMediaUrl(originalUrl);
    if (!isM3u8 && skipByExtension) {
      WindowsLogger.log('AdFilterEngine', ' 直链媒体地址，跳过');
      return null;
    }

    // 去广告关闭时：直连正常的后端直接播放原始 URL，
    // 恢复历史行为；即便关闭去广告也不强制走本地代理透传。
    if (!enabled && !usePassthroughProxy) {
      WindowsLogger.log('AdFilterEngine', ' 去广告已关闭，直接播放原始 URL');
      return null;
    }
    if (usePassthroughProxy) {
      WindowsLogger.log(
        'AdFilterEngine',
        ' 去广告已关闭，但预载需要代理缓存兑现 ⇒ 走本地代理透传'
        '（不删广告、不做 PTS 平移）',
      );
    }

    // 构造下载请求头（去广告开启时用于解析 master playlist 选择最高清晰度变体）。
    final originUri = Uri.parse(originalUrl);
    final origin = '${originUri.scheme}://${originUri.host}';
    final requestHeaders = Map<String, String>.from(headers);
    requestHeaders.putIfAbsent('Origin', () => origin);
    requestHeaders.putIfAbsent('Referer', () => '$origin/');
    requestHeaders.putIfAbsent('Accept', () => '*/*');
    requestHeaders.putIfAbsent(
      'User-Agent',
      () =>
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36'
          ' (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
    );

    try {
      String fetchUrl = originalUrl;
      final proxyUrl = await UserDataService.getM3u8ProxyUrl();
      if (proxyUrl.isNotEmpty) {
        fetchUrl = '$proxyUrl${Uri.encodeComponent(originalUrl)}';
        WindowsLogger.log('AdFilterEngine', ' 使用 M3U8 代理下载: $fetchUrl');
      }

      var effectiveUrl = originalUrl;
      var effectiveContent = '';

      if (isM3u8) {
        // URL 已带 .m3u8 特征 → 直接完整下载（M3U8 文本很小）。
        WindowsLogger.log('AdFilterEngine', ' 开始下载 M3U8: $fetchUrl (去广告=$enabled)');
        final response = await http
            .get(Uri.parse(fetchUrl), headers: requestHeaders)
            .timeout(const Duration(seconds: 15));
        WindowsLogger.log(
          'AdFilterEngine',
          ' M3U8 下载完成 status=${response.statusCode} length=${response.bodyBytes.length}',
        );
        if (response.statusCode != 200) {
          WindowsLogger.log('AdFilterEngine', ' 下载 M3U8 失败 ${response.statusCode}');
          return null;
        }
        effectiveContent = utf8.decode(response.bodyBytes, allowMalformed: true);
      } else {
        // 🔴🔴 2026-10-23：**限量嗅探**（最多 64KB），不整份下载。
        //
        // 为什么要限量：URL 不带 .m3u8 后缀时，可能是
        //   (a) HTML 播放器页 → 里面藏着真正的 m3u8；
        //   (b) 直链媒体（mp4/flv…）→ 整份下载可能几百 MB，绝不能这么干。
        // 所以先只读 64KB 判断内容类型，再决定下一步。
        WindowsLogger.log(
          'AdFilterEngine',
          ' 开始嗅探内容: $fetchUrl (去广告=$enabled)',
        );
        final head = await _fetchHeadBytes(
          fetchUrl,
          requestHeaders,
          64 * 1024,
        );
        if (head == null) {
          WindowsLogger.log('AdFilterEngine', ' 嗅探失败，跳过代理');
          return null;
        }
        if (!M3u8Utils.looksLikeM3u8Content(head.text)) {
          // 🔴🔴 2026-10-23：HTML 播放器页 → 取出内嵌的真正 m3u8。
          //
          // 实测（jinyingzy.com）：`https://hd.kuktxu.com/play/eXD5yD8e` 返回
          // 1593 字节的 HTML 播放器页，真正的 m3u8 是页面里 hls.js 用的
          // `https://hd.kuktxu.com/play/eXD5yD8e/index.m3u8`。
          //
          // 不处理的话：mpv 直连 HTML → 画面卡住、总时长读不出来。
          final embedded = M3u8Utils.extractM3u8FromHtml(
            head.text,
            baseUrl: originalUrl,
          );
          if (embedded == null) {
            WindowsLogger.log(
              'AdFilterEngine',
              ' 内容不是 M3U8 且未内嵌 m3u8，跳过代理（按原 URL 直连）',
            );
            return null;
          }
          WindowsLogger.log('AdFilterEngine', ' HTML 播放器页 → 内嵌 m3u8: $embedded');
          effectiveUrl = embedded;
          final m3u8Response = await http
              .get(Uri.parse(embedded), headers: requestHeaders)
              .timeout(const Duration(seconds: 15));
          if (m3u8Response.statusCode != 200) {
            WindowsLogger.log(
              'AdFilterEngine',
              ' 内嵌 m3u8 下载失败 ${m3u8Response.statusCode}',
            );
            return null;
          }
          effectiveContent = utf8.decode(
            m3u8Response.bodyBytes,
            allowMalformed: true,
          );
        } else {
          // 内容确实是 M3U8（URL 无后缀的 catchup 回放地址常见）
          WindowsLogger.log('AdFilterEngine', ' 内容判定为 M3U8（URL 无后缀）');
          if (head.complete) {
            // 嗅探时已把整个 playlist 读完了，直接用，不用再下一次。
            effectiveContent = head.text;
          } else {
            final response = await http
                .get(Uri.parse(fetchUrl), headers: requestHeaders)
                .timeout(const Duration(seconds: 15));
            if (response.statusCode != 200) {
              WindowsLogger.log(
                'AdFilterEngine',
                ' M3U8 下载失败 ${response.statusCode}',
              );
              return null;
            }
            effectiveContent = utf8.decode(
              response.bodyBytes,
              allowMalformed: true,
            );
          }
        }
      }

      if (effectiveContent.isEmpty) {
        WindowsLogger.log('AdFilterEngine', ' M3U8 内容为空');
        return null;
      }
      if (!M3u8Utils.looksLikeM3u8Content(effectiveContent)) {
        WindowsLogger.log('AdFilterEngine', ' 最终内容仍不是 M3U8，跳过代理');
        return null;
      }
      WindowsLogger.log(
        'AdFilterEngine',
        ' M3U8 内容摘要: ${_summarizeContent(effectiveContent)}',
      );

      // ⚠️ 不要在这里把播放 URL 强制替换成「最高清晰度变体」。
      //
      // 本批改动曾在此处用 M3u8Utils.pickBestVariantUri 把 effectiveUrl/effectiveContent
      // 整体换成最高码率子 playlist，再交给本地代理播放。实测后果：该路 Media playlist
      // （2814 行 / 1398 分片）经 m3u8_ad_filter 的 _removeMinorityUrl 被误判「少数派 URL」，
      // 删掉 86 个正片分片 → 时间轴断裂 → 播放器卡死无法播放。
      //
      // 1.3.5（发布版，融合代码）此处保持原始 master URL 交给播放器，由播放器 ABR 自行选流；
      // 「分辨率识别」能力由 M3u8Utils.analyzeM3u8ForSpeedTest / pickBestVariantUri 在
      // **测速与展示**路径提供，与本处播放路径解耦，因此移除强制替换不影响分辨率显示。
      //
      // 若将来确需固定清晰度，必须同时保证：被指定的子 playlist 不经过 _removeMinorityUrl，
      // 或该过滤器对同源分片名不再产生「少数派」误判。

      // 过滤的输入与代理的播放地址都保持原始 master，与 1.3.5 行为一致。
      String content = effectiveContent;
      final filterBaseUrl = effectiveUrl;
      // 仅去广告开启时过滤广告片段；透传（去广告关闭）直接转发原始内容，
      // 避免误删点播/回放流中的正常片段。
      if (enabled) {
        final filter = M3u8AdFilter();
        final filteredContent = filter.purify(
          filterBaseUrl,
          content,
          // 改前按「后端 == 已移除的 fvp」判定：只有该后端才清理孤立 discontinuity。
          // 该后端已整体移除且 `availableBackends` 恒为 [mpv]，
          // 判定恒为 false ⇒ 本工程**从不**清理，保持原行为。
          cleanDiscontinuities: false,
        );
        if (filteredContent != null && filteredContent != content) {
          content = filteredContent;
          WindowsLogger.log('AdFilterEngine', ' 已过滤 ${filter.currentAdCount} 个片段');
        } else {
          WindowsLogger.log('AdFilterEngine', ' 无需过滤或过滤失败');
        }
      }

      _proxy ??= LocalM3u8Proxy();
      // 子 M3U8 过滤状态与去广告开关保持一致；
      // Windows 非去广告场景直接播放原始 URL，不再经过本地代理。
      _proxy!.setFilterEnabled(enabled);
      // 🔴🔴 2026-11-06（方案甲）：**PTS 平移开关必须显式给值**。
      //
      //   本工程的代理 `_ptsNormalize` 默认 true，且此前从未被显式设置过
      //   ⇒ 去广告一开就做平移（整段缓冲 + 改写分片字节 + 反复扫 PES），
      //   这正是 2026-11-04「规律性卡顿」的老路（主工程已按后端门控，
      //   本工程因只有 mpv 一个后端而无门控）。
      //
      //   透传模式必须关掉：透传的前提就是「不改分片字节」。
      //   其余情况保持本工程原行为（true），不做额外变更。
      _proxy!.setPtsNormalize(!usePassthroughProxy);
      final baseUrl = await _proxy!.start();
      WindowsLogger.log('AdFilterEngine', ' 本地代理已启动: $baseUrl');
      // 按内容（而非仅 URL 后缀）判定是否为 M3U8：部分回放/catchup 地址无
      // .m3u8 后缀但返回的是 M3U8，必须重写分片走代理；真正非 M3U8 的裸流则
      // 包成单分片播放列表，经代理流式拉流绕开直连 CDN 的 TLS 握手问题。
      final contentIsM3u8 = content.trim().startsWith('#EXTM3U');
      String finalContent;
      if (contentIsM3u8) {
        // 先把相对 URL 解析为绝对 URL，避免 mpv 读到相对路径后向本地代理根目录请求。
        final resolved = LocalM3u8Proxy.resolveRelativeUrls(content, effectiveUrl);
        finalContent = LocalM3u8Proxy.rewriteToLocalProxy(resolved, baseUrl);
      } else {
        WindowsLogger.log('AdFilterEngine', ' 非 M3U8 内容，包成单分片代理播放列表');
        // 🔴 2026-12-03：改用 `/s/<base64url>.ts` 主形态 —— 扩展名必须在整条
        //   URL 最末尾（ffmpeg `av_match_ext` 取最后一个字面点，query 里的
        //   `.png` 会让它选 image2 demuxer ⇒ 总时长错成 95444s）。
        finalContent = '#EXTM3U\n#EXTINF:-1,\n'
            '$baseUrl/s/${LocalM3u8Proxy.encodeBase64Url(effectiveUrl)}.ts\n';
      }
      // 🔴 2026-10-29：mpv 后端**提前**启动「建索引头部段」预热
      //   （plist0 是 mpv 建索引的阻塞项，必须在 open 之前备好）。
      _proxy!.setPlaylist(finalContent, requestHeaders,
          primeHead: effectiveBackend == PlayerBackendType.mpv);

      final playlistUrl = '$baseUrl/playlist.m3u8';
      // 🔴 2026-11-04（1.4.2 F1）：记入短期解析缓存，供起播时复用。
      _playlistCache[cacheKey] = _CachedPlaylist(
        playlistUrl: playlistUrl,
        at: DateTime.now(),
      );
      WindowsLogger.log('AdFilterEngine', ' 代理地址: $playlistUrl');
      return playlistUrl;
    } catch (e, stack) {
      WindowsLogger.log('AdFilterEngine', ' 过滤/代理失败 $e');
      debugPrint('$stack');
      return null;
    }
  }

  /// 🔴🔴 2026-10-23：限量读取响应的前 [maxBytes] 字节，用于内容嗅探。
  ///
  /// 返回 `({String text, bool complete})`：
  ///   · `text`     —— 已读到的内容（UTF-8 解码，容错）
  ///   · `complete` —— 是否**读完了整个响应体**（true 时内容可直接使用）
  ///
  /// 失败（网络异常 / 非 200）返回 null。
  static Future<({String text, bool complete})?> _fetchHeadBytes(
    String url,
    Map<String, String> headers,
    int maxBytes,
  ) async {
    try {
      final client = http.Client();
      try {
        final request = http.Request('GET', Uri.parse(url));
        if (headers.isNotEmpty) request.headers.addAll(headers);
        final response = await client.send(request).timeout(
          const Duration(seconds: 15),
        );
        if (response.statusCode != 200) {
          return null;
        }
        final bytes = <int>[];
        await for (final chunk in response.stream) {
          bytes.addAll(chunk);
          if (bytes.length >= maxBytes) break;
        }
        return (
          text: utf8.decode(bytes, allowMalformed: true),
          complete: bytes.length < maxBytes,
        );
      } finally {
        client.close();
      }
    } catch (e) {
      WindowsLogger.log('AdFilterEngine', ' 嗅探请求失败: $e');
      return null;
    }
  }

  /// 取 M3U8 内容前若干行用于诊断，避免日志过大。
  static String _summarizeContent(String content, {int maxLines = 20}) {
    final lines = content.split('\n');
    final head = lines.take(maxLines).join('\n');
    if (lines.length <= maxLines) return head;
    return '$head\n... (${lines.length} 行)';
  }

  static Future<void> dispose() async {
    // 停止代理时不阻塞当前调用方，避免退出播放或关闭应用时因网络请求等待而卡顿。
    final proxy = _proxy;
    _proxy = null;
    if (proxy != null) {
      unawaited(proxy.stop());
    }
  }
}
