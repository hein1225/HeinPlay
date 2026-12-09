import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;


// 🔴 2026-11-09：代理侧的**全部回源 HTTPS** 已搬到常驻下载器 Isolate
//   （见 services/segment_fetcher.dart）。原因：dart:io 的 TLS 握手在 isolate
//   线程上同步执行，起播定位会并发拉十几段分片 ⇒ 主 isolate 被占满 ⇒ UI 冻结
//   + ANR（真机 BA001 实锤，详见 segment_fetcher.dart 顶部注释）。

import 'm3u8_ad_filter.dart';
import 'segment_fetcher.dart';
import 'aes_decrypt_worker.dart';
import 'detail_prefetcher.dart';
import 'ts_pts_normalizer.dart';
import 'hls_prefetch_window.dart';
import '../utils/windows_logger.dart';

/// 本地 M3U8/TS 代理服务。
///
/// 用于解决去广告后的 M3U8 在不同播放器后端（ExoPlayer / FVP / VLC）
/// 中播放时头部透传不一致的问题。所有资源请求统一走本地代理，由代理补全头部。
class LocalM3u8Proxy {
  /// 🔴 2026-10-29：当前活动实例（供 mpv 后端在 open/seek 前调用
  ///   [primePrefetchAt] 预热落点分片）。
  ///
  ///   鸿蒙侧同名机制（`static LocalM3u8Proxy? currentInstance`），移植过来。
  ///   全局同时只有一个代理在跑，因此单槽足够。
  static LocalM3u8Proxy? currentInstance;

  HttpServer? _server;
  String? _playlistContent;
  final Map<String, String> _baseHeaders = {};
  http.Client? _client;
  bool _closing = false;
  bool _filterEnabled = false;
  bool _discontinuityCleanup = false;
  // fvp 专属：给每个分段代理 URL 注入全局唯一序号（&hseg=N）并丢弃结构性
  // #EXT-X-DISCONTINUITY，避免 libmdk 因跨断点复用同名分片（如 plist0.ts）
  // 命中段缓存、停止续预取而卡死。仅 fvp 后端开启。
  bool _fvpRenumber = false;

  /// ★ 2026-09-25：master playlist 展开缓存。
  ///
  /// 现象（072249 日志实证）：若交给 libmdk 的 `playlist.m3u8` 是 **master**
  /// （只有 `#EXT-X-STREAM-INF` + 一行变体 URL），libmdk 需再请求「子 m3u8」取到
  /// media playlist；此时它会陷入死锁：`buffered` 恒等于 `position`（上报的缓冲
  /// 区间长度 = 0）、`buffering=true` 永不结束、永远够不到 `min` 起播阈值，于是
  /// 画面卡死、reader 反复重下同一批分片（源1 17s 内 199 次请求 / 仅 62 个唯一
  /// 分片）。而**单级** media playlist 的源（`playlist.m3u8` 本身就是 media，
  /// 如 ly166）同机同源正常播放，`buffered` 领先 `position` 达 max=20000ms。
  ///
  /// 修复：代理在 `playlist.m3u8` 出口处把 master **就地展开为 media**——直接拉取
  /// 变体 media playlist、去广告、重写分片 URL 后作为响应体返回，让 libmdk 只看到
  /// 一级结构（= 能播源的形态）。纯代理层改动，不碰 fvp/libmdk。
  ///
  /// 展开只做一次并缓存（libmdk 可能多次请求 playlist）；展开失败则**回退原 master**
  /// 保持旧行为，不使情况恶化。
  ///
  /// ⚠️ 缓存带 **3 秒 TTL**：点播（VOD）的 media playlist 不变，缓存只用于省掉重复
  /// 的 CDN 往返；但**直播**的 media playlist 会按 `#EXT-X-TARGETDURATION`（4–6s）
  /// 滚动，若永久缓存会让 libmdk 永远拿到旧播放列表而卡住。3s < 4s，直播每次
  /// reload 都会重新展开。失败时只在 TTL 窗口内退避，窗口外允许重试。
  String? _expandedPlaylist;
  DateTime? _expandedAt;
  static const Duration _kExpandedTtl = Duration(seconds: 3);

  /// 🔴🔴 2026-11-15：**点播**的展开结果缓存时长（60 秒）。
  ///
  /// 【为什么点播可以放宽到 60 秒】展开缓存 TTL 原为 3 秒，理由是
  /// 「直播 media playlist 按 TARGETDURATION 滚动，缓存久了会拿到旧列表而卡住」。
  /// 但对**点播**（media playlist 以 `#EXT-X-ENDLIST` 结尾、内容恒定），
  /// 3 秒太短：Windows 真机 2026-11-15 实测同一次起播里 VLC 请求了两次
  /// `/playlist.m3u8`（间隔 32 秒），第二次 TTL 已过期 ⇒ 又下载一遍
  /// 413226 字节的变体列表（3072ms），白白压在起播关键路径上。
  /// 故：点播 60 秒、直播保持 3 秒（由 [_expandedIsVod] 区分）。
  static const Duration _kExpandedVodTtl = Duration(seconds: 60);

  /// 展开结果是否为点播（media playlist 含 `#EXT-X-ENDLIST`）。
  bool _expandedIsVod = false;

  /// 🔴🔴🔴 2026-11-16：当前播放列表的「分片重编号」模式
  /// （mpv 模式 = true，VLC/其它 = false）。
  ///
  /// 用途：同源复用展开缓存时，校验展开产物与本次的模式是否一致
  /// （见 `setPlaylist` 里 reuseState 分支的注释）。
  bool _playlistRenumbered = false;

  /// 🔴 2026-11-14：**正在进行的 master 展开**（用于并发去重）。
  ///
  /// 播放器会反复请求 `/playlist.m3u8`（起播、seek、清晰度切换…），
  /// 若不加锁，每次都可能重新下载同一份变体列表（白下载 + 白等 2.5s）。
  /// 这里保存「当前正在跑的那次展开」的 Future，让后续请求复用同一结果。
  Future<String?>? _expanding;

  /// 播放列表代次：`setPlaylist`（换源/换集）时自增。
  ///
  /// 展开是异步的（含一次 CDN 往返），若期间发生换源，旧源的展开结果绝不能写回
  /// `_expandedPlaylist`——否则新源会拿到**上一个源的 media playlist** 而播错内容。
  int _playlistGen = 0;

  /// fvp 专属：AES-128 解密用到的 key 缓存（按 key URI 缓存，避免每段重复拉取）。
  final Map<String, Uint8List> _aesKeyCache = {};

  // ===== HLS 并发分片预取（移植自 hain_tv_ohos，借鉴 LunaTV OptimizedHlsLoader）=====
  //
  // 命门：分片必须流经本 Dart 本地代理，才能被预取（mpv/avplayer 直连 CDN 时
  // 请求在 native 层，Dart 侧不可见）。故仅在 AdFilterEngine 强制透传（预取
  // 开关开启，或 fvp 后端）时生效。
  //
  // 做法：playlist 出口处按出现顺序收集所有「媒体分片 CDN URL」到 _segmentUrls；
  // 每次 _proxySegment 命中某分片时，定位其在列表中的下标，预取其后的 N 个分片
  // 存入内存缓存；下次播放器请求这些分片时直接命中缓存并按 Range 切片返回，
  // 消除「逐段等 CDN」的串行等待（弱网/换段效果最明显）。
  //
  // ⚠️ 移植适配：鸿蒙侧用 `kPtsNormalizeObserveOnly` 常量控制是否真的施加 PTS
  //    平移（该常量默认 false 即启用）；主工程对应的是运行时开关 `_ptsNormalize`，
  //    故出口处改为判 `_ptsNormalize`（语义一致：开关开则施加平移）。
  //
  // 约束：缓存上限 50MB、连续失败 3 次熔断（与 LunaTV 一致）；预取任务串行调度
  // （单队列 + 标志位），避免并发无上限；换源/换集（setPlaylist）与 stop 时清空，
  // 复用 _playlistGen 防止旧源预取结果污染新源。
  bool _prefetchEnabled = false;
  /// 用于「_segmentUrls 为空 → 预取未启动」警告的去重，避免每分片刷屏。
  bool _prefetchEmptyWarned = false;
  static const int _kMaxPrefetchCacheBytes = 50 * 1024 * 1024; // 50MB
  static const int _kMaxPrefetchFailures = 3; // 连续失败熔断

  /// 🔴🔴 2026-10-29：预取**并发**路数（移植鸿蒙的 `_kPrefetchConcurrency`）。
  ///
  /// 【为什么必须并发 —— 真机日志实锤（小米 12S Pro 2026-10-29 21:31）】
  ///   21:31:31.156 plist0 下载完（849KB）
  ///   21:31:31.385 plist1 下载完（328KB）
  ///   21:31:32.207 plist2 下载完（654KB）
  ///   21:31:33.893 plist3 下载完（396KB）
  ///   ⇒ 4 个头部段**串行**花了 2.7s；落点段 plist315 更等到 21:31:34.054
  ///     （open 后 4.3s）才到手。
  /// 串行预取的交付速率 ≈ 1 段/1~2s，贴着消费速率跑 ⇒ 提前量恒为 0。
  /// 鸿蒙侧实测：同一 CDN **8 路并发**时 ttfb 仍是 0.76~1.32s（与串行几乎一样）
  /// ⇒ CDN 扛得住并发，4 路足以把「头部段 + 落点窗口」一次性备齐。
  static const int _kPrefetchConcurrency = 4;

  /// 🔴🔴 2026-10-30：起播关键路径（**落点段**）允许额外占用的并发路数。
  ///
  /// 【为什么需要 —— 荣耀平板 V8 Pro 真机实测（2026-10-30 08:26）】
  ///   open 08:26:30.076 → 首个 time-pos 08:26:39.081（**9s 空转**，前 6 个心跳
  ///   的 time-pos 全为空 = 连时间轴都没建立）⇒ mpv 起播 ~12s，同机 ExoPlayer
  ///   只要 2.3~5.1s。
  ///   落点段（plist366, 1.2MB）在预热队列里**排第 5 位**（前面压着建索引的
  ///   plist0..3 共 2.23MB），08:26:38 才就绪；而 mpv 必须先拿到 plist0 建索引
  ///   （08:26:36）才能发出 seek ⇒ 两段串行，白等 ~2s。
  ///   ⇒ 落点段必须**插队到队首**，并允许**多占 1 路并发**立刻开跑，
  ///      与建索引段并行，而不是排队等它们腾位置。
  static const int _kPrimePriorityBonus = 1;

  /// 🔴 2026-10-29：落点预热窗口深度（含落点自身）。
  ///   落点段是 seek 的目标，必须**连它自己**一起预取（见 primePrefetchAt）。
  static const int _kPrimeDepth = 12;

  /// 🔴 2026-11-09：普通段批量下载的批大小（同一批在 isolate 内串行下载，
  ///   复用一条连接 ⇒ 整批只握手 1 次）。落点段始终单独成批。
  static const int _kPrimeBatchSize = 4;

  /// 🔴 2026-11-09：预热队列长度上限（播放器疯狂重试时兜底）。
  static const int _kPrimeQueueMax = 32;

  /// 🔴 2026-11-09：单个预热 worker 单轮最多处理的段数（防忙循环）。
  static const int _kPrimeWorkerMaxIterations = 8;

  final Map<String, Uint8List> _prefetchCache = {};

  /// 🔴🔴 2026-11-14：**变体播放列表文本**的复用缓存（键 = CDN 变体绝对地址）。
  ///
  /// 【为什么需要】同一份变体列表此前会被下载**两次**：
  ///   ① `AdFilterEngine` 为重建 PTS 元数据，先展开 master 取变体文本；
  ///   ② 代理侧 `_doExpandMaster` → `_fetchAndRewriteM3u8` 再下一次。
  ///
  /// Windows 真机日志 2026-11-14（mpv 后端）：
  ///   11:24:41  master 已展开用于元数据重建：1565 个片段   ← 第 1 次
  ///   11:24:46  master 展开：下载 1606ms ... 125451 字节   ← 第 2 次（同一份）
  ///
  /// 125KB 白下一遍，且这次**串行压在播放器 open 之前** ⇒ 直接拖慢起播。
  /// 这里让 AdFilterEngine 把已下载的变体文本交给代理复用。
  final Map<String, String> _variantTextCache = {};

  /// 交出已下载的变体列表文本（供代理展开时复用，避免重复下载）。
  ///
  /// [cdnUrl] 必须是**原始 CDN 绝对地址**（不是本地代理形式）。
  void cacheVariantText(String cdnUrl, String text) {
    if (cdnUrl.isEmpty || text.isEmpty) return;
    _variantTextCache[cdnUrl] = text;
  }

  /// 🔴🔴 2026-11-14：清空变体文本缓存（**换源**时由上游调用）。
  ///
  /// 【为什么不能放在 setPlaylist 里清】
  ///   上游的调用顺序是：
  ///     `AdFilterEngine` 下载变体文本 → `cacheVariantText()` → `setPlaylist()`
  ///   而 `setPlaylist()` 是**换源/换集**的入口，它一进来就清缓存 ⇒
  ///   **刚交进来的那份被当场删掉** ⇒ 代理展开 master 时又下一次（白下载 125KB）。
  ///
  ///   Windows 真机日志 2026-11-14（mpv 后端）实测：
  ///     20:40:13  master 已展开用于元数据重建：1565 个片段   ← 上游已下载
  ///     20:40:22  master 展开：下载 2447ms ... 125451 字节   ← 又下了一遍
  ///
  ///   改为由上游在**每次处理新源之前**显式清（此时旧源的条目作废，
  ///   新源的条目随后写入，不受 setPlaylist 影响）。
  void clearVariantTextCache() {
    _variantTextCache.clear();
  }

  /// 取走缓存的变体列表文本。
  ///
  /// 【为什么要按「路径后缀」兜底匹配】上游与代理拿到的 URL 形态可能不同：
  ///   · 上游给的是 `resolveRelativeUrls(相对路径, masterUrl)` 的结果；
  ///   · 代理给的是从**重写后**的 master 里解包出来的原始 CDN 地址。
  /// 两者通常是同一串，但一旦 master 的相对路径写法不同（如 `./` 前缀），
  /// 精确匹配就会落空 ⇒ 白白再下一遍。故加一层后缀匹配兜底。
  String? _takeVariantText(String targetUrl) {
    final exact = _variantTextCache.remove(targetUrl);
    if (exact != null) return exact;
    if (_variantTextCache.isEmpty) return null;
    String pathOf(String u) {
      final i = u.indexOf('://');
      final rest = i >= 0 ? u.substring(i + 3) : u;
      final slash = rest.indexOf('/');
      return slash >= 0 ? rest.substring(slash) : rest;
    }
    final want = pathOf(targetUrl);
    String? hit;
    for (final k in _variantTextCache.keys) {
      if (pathOf(k) == want) {
        hit = k;
        break;
      }
    }
    if (hit == null) return null;
    return _variantTextCache.remove(hit);
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 📊 调试统计（2026-11-09）：供「播放调试信息」面板显示网络参数。
  //   只读计数，不影响播放行为。
  // ═══════════════════════════════════════════════════════════════════════

  /// 播放器向代理发起的分片请求数。
  int _statSegmentRequests = 0;

  /// 代理回源成功取到的分片数。
  int _statOriginFetched = 0;

  /// 命中预取缓存（本地字节，无需回源）的请求数。
  int _statCacheHits = 0;

  /// 累计回源下载字节数。
  int _statDownloadBytes = 0;

  /// 累计回源耗时（毫秒）。
  int _statDownloadMs = 0;

  /// 代理启动时刻。
  DateTime? _statStartedAt;

  /// 网络统计快照（供调试面板读取）。
  Map<String, String> debugStats() {
    final started = _statStartedAt;
    final elapsed = started == null
        ? 0
        : DateTime.now().difference(started).inMilliseconds;
    final secs = elapsed / 1000.0;
    final avgKbps =
        secs <= 0 ? 0 : (_statDownloadBytes * 8 / 1000) / secs;
    return {
      '分片请求': '$_statSegmentRequests 次',
      '回源成功': '$_statOriginFetched 次',
      '预取命中': '$_statCacheHits 次',
      '已下载': '${(_statDownloadBytes / 1024 / 1024).toStringAsFixed(1)} MB',
      '平均速率': '${avgKbps.toStringAsFixed(0)} kbps',
      '回源耗时': '$_statDownloadMs ms',
      '运行时长': '${(elapsed / 1000).toStringAsFixed(0)} s',
      '代理地址': baseUrl ?? '-',
    };
  }
  /// 🔴 预取缓存**只存原始 CDN 字节**，PTS 平移改在出口
  /// （`_servePrefetched` / 直连路径）施加。本表记录每个 key 对应的 delta，
  /// 避免出口处再异步调 `_deltaFor`（该函数会走网络探测，出口是同步路径）。
  final Map<String, int> _prefetchDelta = {};
  final List<String> _prefetchQueue = [];

  // ===== 🔴🔴 2026-10-29：起播预热（落点窗口 + 建索引头部段） =====
  //
  // 【真机实锤：小米 12S Pro 日志 2026-10-29 21:31】
  //   21:31:29.744 open startAt=1450000ms
  //   21:31:31.156 plist0 下载完（849KB）   ← mpv 建索引，从头拉
  //   21:31:31.385 plist1 下载完（328KB）
  //   21:31:32.207 plist2 下载完（654KB）
  //   21:31:33.893 plist3 下载完（396KB）   ← 4 个头部段串行 = 2.7s
  //   21:31:31.845 file-loaded → 立即 seek 1450s
  //   21:31:34.054 plist315（落点段）下载完  ← open 后 4.3s
  //   21:31:36.005 首个 time-pos（首帧）    ← open 后 6.3s
  //
  // ⇒ 两个可优化点：
  //   ① 建索引头部段（0..3）是**阻塞项**（索引没建成，seek 发不出去），
  //      但它们被**串行**下载 ⇒ 2.7s；
  //   ② 落点段 plist315 在 seek 之后才回源 ⇒ open 后 4.3s 才拿到。
  //
  // 【修法（移植鸿蒙 hain_tv_ohos 的 primePrefetchAt）】
  //   open(startAt) / seek **之前**把预热目标告诉代理，代理立刻：
  //     1. 用名义轴（EXTINF 累加）把播放位置换算成分片下标；
  //     2. 把「落点段自身 + 其后 N 段」与「建索引头部段」**并发**开跑；
  //     3. 预热线程**直接回源 CDN** 下载该分片的**原始字节**并缓存。
  //
  // 【为什么缓存「原始字节」而不是「出口明文」—— 关键设计】
  //   主工程 mpv 走的是代理的 **AES-128 解密分支**（rewriteToLocalProxy 在
  //   mpv 后端注入 &decrypt=aes128&key=&iv=）。旧预取虽然也回源 CDN，但
  //   ① 存的是密文，② 只在**明文直连分支**才被查询 ⇒ 对解密分支毫无意义：
  //   日志里「收集分片 621 个」之后**一条「命中并缓存」都没有**
  //   （预取整源静默失效）。
  //
  //   本实现缓存 **CDN 原始字节**（加密源即密文），并在出口处**伪造一个
  //   http.StreamedResponse** 顶替回源响应：
  //     · 解密分支：拿密文走**原样**的解密 + PTS 平移逻辑（零行为差异）；
  //     · 明文分支：拿明文走**原样**的 PTS 归一化逻辑（零行为差异）。
  //   ⇒ 预热只省掉一次 **回源 RTT**（真机实测 0.8~2s/段），
  //     而解密、PTS、Range、状态码等语义**完全不变**（最稳的改法）。
  final Map<String, Uint8List> _primeCache = {};
  int _primeBytes = 0;
  /// 🔴 2026-10-29：**在途**下载表（分片 URL → 下载 Future）。
  ///
  ///   用途：播放器请求某分片时，若预热线程**正在**下载同一分片，
  ///   就**等它下完**复用同一份字节，而不是自己再发一次请求。
  ///   ⇒ 既省一次回源往返，也避免「两份下载互相抢带宽」。
  final Map<String, Future<Uint8List?>> _primeInflight = {};
  /// 🔴 2026-10-29：是否已有后端请求过起播预热。
  ///
  ///   头部段预热只在该闸门打开后进行 —— 走 ExoPlayer 等不需要落点预热的
  ///   后端时，不做这份额外的并发下载。
  bool _primeRequested = false;
  final List<String> _primeQueue = [];

  /// 🔴 2026-10-30：预热队列里的「关键路径」分片（目前 = 落点段）。
  ///
  ///   落点段是 seek 的直接目标，一刻都不能等 ⇒ 它插队到队首，并允许
  ///   [_kPrimePriorityBonus] 路额外并发，让它与建索引段**并行**下载。
  final Set<String> _primePriority = <String>{};
  final Set<String> _primeQueued = {};
  int _primeWorkers = 0;

  int _prefetchTotalBytes = 0;
  int _prefetchFailCount = 0;
  /// 🔴🔴 2026-11-14：预取**在途**下载表（分片 URL → 下载 Future）。
  ///
  /// 【为什么需要】
  ///   播放器（VLC）请求某段时，若该段**恰好正在被预取下载**，
  ///   代理此前会**另起一次下载**（重复消耗带宽，且播放器要多等一个 RTT）。
  ///   这里登记在途 Future ⇒ 播放器**等它下完**并复用同一份字节。
  final Map<String, Future<Uint8List?>> _prefetchInflight = {};
  /// 当前 playlist 的媒体分片 CDN URL（顺序）。
  ///
  /// ⚠️ 存的是**解码后的 CDN 原始 URL**，与 `_proxySegment` 里的 `targetUrl`
  /// 同源 —— 收集侧与匹配侧必须同一形态，否则 `indexOf` 恒为 -1、预取静默失效
  /// （鸿蒙侧踩过此坑：早期收集代理 URL、匹配 CDN URL，导致整源预取失效且零日志）。
  List<String> _segmentUrls = const [];

  /// 🔴 2026-10-29：每个分片在**名义轴**（EXTINF 累加轴）上的起点（ms）。
  ///
  ///   与 [_segmentUrls] **同序等长**（同一次解析产出）⇒ 下标一一对应。
  ///   用途：把「播放位置（ms）」换算成「分片下标」，从而在 **open(startAt) /
  ///   seek 之前**把预取窗口预热到目标位置（见 [primePrefetchAt]）。
  ///
  ///   口径：mpv 的 position 走真实 PTS 轴，但本代理已做 PTS 归一化（真实轴
  ///   平移到名义轴）⇒ 两者落在同一根轴上，与鸿蒙口径一致。
  List<int> _segmentStartMs = const [];

  /// 🔴🔴🔴 2026-11-21：**本地已就绪的最大分片下标**（用于 VLC 缓存条）。
  ///
  /// 【为什么需要它】
  ///   libvlc **不提供**「缓冲右端位置」这种 API：`bufferingProgress` 只是
  ///   *当前这一次缓冲动作*的百分比（0~100），不是时间轴上的位置 ⇒ 把它
  ///   乘以 duration 当成位置是错的（那是「正在缓冲的百分比」，随时会变回 0）。
  ///   而 mpv 侧有 `demuxer-cache-end`（缓冲右端在文件里的秒数）可用，
  ///   所以 **mpv 有缓存条、VLC 没有**（用户实测反馈）。
  ///
  /// 【本字段的口径】
  ///   「本地已就绪」= 该分片的字节**已经在本机**（三种来源都算）：
  ///     ① 已下发给播放器（[_proxySegment] 命中）；
  ///     ② 已被连续预取下载并入缓存（[_prefetchCache]）；
  ///     ③ 已被起播预热下载并入缓存（[_primeCache]）。
  ///   由于播放器按播放顺序请求分片，且代理的预取窗口（12 段）跑在播放器
  ///   前面 ⇒ 「已就绪的最大下标」≈ **播放器可以无停顿播到的位置**。
  ///   换算成时间轴位置 = `_segmentStartMs[idx] + 该分片时长`，
  ///   与 mpv 的 `demuxer-cache-end` 语义一致（都是「缓冲覆盖到的时间点」）。
  ///
  ///   ⚠️ 归一化轴：`_segmentStartMs` 是**名义轴**（EXTINF 累加）；本工程
  ///   代理返回给播放器的字节已做 PTS 归一化（`_ptsNormalize`）⇒ 播放器的
  ///   position 与本字段落在同一根轴上，可直接比较。
  int _maxReadySegmentIndex = -1;

  /// 本地已就绪的数据右端（**名义轴** ms）；无数据时为 null。
  int? get deliveredEndMs => computeDeliveredEndMs(
        _segmentStartMs,
        _maxReadySegmentIndex,
      );

  /// 🔴🔴🔴 2026-11-21：把「已就绪的最大分片下标」换算成时间轴右端。
  ///
  /// 抽成静态方法便于**单测**（字段是私有的，无法从外部构造状态）。
  ///
  /// · [segmentStartMs]：每个分片在名义轴上的起点（与分片表同序等长）；
  /// · [maxReadyIndex]：本地已就绪的最大分片下标（-1 表示无）。
  ///
  /// 返回该分片**结束**的位置（= 下一分片起点；最后一段按 +2s 估）。
  /// 下标越界或无数据时返回 null。
  static int? computeDeliveredEndMs(
    List<int> segmentStartMs,
    int maxReadyIndex,
  ) {
    if (maxReadyIndex < 0 || segmentStartMs.isEmpty) return null;
    if (maxReadyIndex >= segmentStartMs.length) return null;
    final start = segmentStartMs[maxReadyIndex];
    final end = (maxReadyIndex + 1 < segmentStartMs.length)
        ? segmentStartMs[maxReadyIndex + 1]
        : start + 2000;
    return end;
  }

  /// 🔴🔴🔴 2026-11-21：分片表覆盖的**名义轴总时长**（ms）；未知时 null。
  ///
  /// 【用途：轴一致性校验】
  ///   代理的分片表是**名义轴**（EXTINF 累加）；而播放器的 position 走
  ///   **真实 PTS 轴**（本工程仅对 mpv 开启 PTS 归一化，见
  ///   AdFilterEngine 的 effectivePtsNormalize）。⇒ 两者**可能不同轴**，
  ///   直接把名义轴的「缓冲右端」当作播放器的位置轴来用会错位。
  ///
  ///   校验办法：名义轴总时长与播放器上报的 duration **接近** ⇒ 两轴一致
  ///   （差异只可能是末段估算误差）；差距大 ⇒ 不同轴，调用方不可用该值。
  int? get nominalDurationMs {
    if (_segmentStartMs.isEmpty) return null;
    final last = _segmentStartMs.last;
    // 末段时长估算 2 秒（与 computeDeliveredEndMs 同口径）。
    return last + 2000;
  }

  /// 记录「第 index 个分片的数据已在本地就绪」。
  ///
  /// 三处调用：分片下发给播放器时、预取入缓存时、起播预热入缓存时。
  /// 保证该下标单调不减。
  ///
  /// 🔴 2026-11-21：**改为主动推送**（见 [deliveredEndStream]）。
  ///   此前播放器的 value 回调每次都来问一次「缓冲右端是多少」，把这段查询
  ///   放进了**播放热路径**（原生 → Dart 的每帧/每次位置回调都会走一遍）。
  ///   现在改为代理在「右端变化」时**主动推**给播放器，播放器侧零查询开销。
  void _noteSegmentReady(int index) {
    if (index > _maxReadySegmentIndex) {
      _maxReadySegmentIndex = index;
      _pushDeliveredEnd();
    }
  }

  /// 🔴 2026-11-21：**缓冲右端变更推送**（供 VLC 后端画缓存条）。
  ///
  /// libvlc 没有「缓冲右端位置」API ⇒ 由代理统计本地已就绪的最大分片下标，
  /// 换算成时间轴位置后推给播放器（语义对齐 mpv 的 demuxer-cache-end）。
  ///
  /// 【为什么用推送而不是查询】
  ///   查询式（播放器每次回调来问）会把查询放进**播放热路径**：原生 → Dart
  ///   的位置回调（Windows 上约 200ms 一跳）每次都要读代理状态 + 做轴一致性
  ///   校验。起播阶段回调最密集，风险最高 ⇒ 改为**事件驱动**：只有右端真的
  ///   变了才推，且做节流，避免预取风暴时刷屏。
  final StreamController<int> _deliveredEndController =
      StreamController<int>.broadcast();

  /// 缓冲右端（名义轴 ms）变更流；关闭后不再推送。
  Stream<int> get deliveredEndStream => _deliveredEndController.stream;

  /// 上次推送的右端（用于去重）。
  int? _lastPushedEndMs;

  /// 上次推送时刻（用于节流）。
  DateTime _lastDeliveredEndPushAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 推送节流间隔：250ms。
  ///
  /// 预取/预热在起播瞬间可能连续就绪十几个分片 ⇒ 不节流会刷出十几条事件；
  /// 但节流间隔也不能太大，否则缓存条跟不上实际缓冲推进。
  static const Duration _kDeliveredEndPushInterval = Duration(milliseconds: 250);

  /// 推进缓冲右端（必要时推送）。
  void _pushDeliveredEnd({bool force = false}) {
    final end = deliveredEndMs;
    if (end == null) return;
    if (!force && end == _lastPushedEndMs) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastDeliveredEndPushAt) < _kDeliveredEndPushInterval) {
      // 🔴🔴🔴 2026-11-21：**节流窗口内的变化不能丢**。
      //   此前直接 return ⇒ 这一版右端永远推不出去（除非后面又有一个更大的
      //   下标就绪才顺带带出去）⇒ 缓存条停在旧位置，甚至在「播放位置超过旧
      //   右端」时看起来像没有缓存条。
      //   改法：记下待推值，用一个短定时器在窗口结束后补推。
      _pendingEndMs = end;
      _schedulePendingPush();
      return;
    }
    _lastDeliveredEndPushAt = now;
    _lastPushedEndMs = end;
    _pendingEndMs = null;
    _pendingPushTimer?.cancel();
    _pendingPushTimer = null;
    if (!_deliveredEndController.isClosed) {
      _deliveredEndController.add(end);
    }
  }

  /// 待补推的右端（节流窗口内产生、尚未推送）。
  int? _pendingEndMs;

  /// 补推定时器。
  Timer? _pendingPushTimer;

  /// 在节流窗口结束后补推被压下的右端。
  void _schedulePendingPush() {
    if (_pendingPushTimer != null) return;
    _pendingPushTimer = Timer(
      _kDeliveredEndPushInterval,
      () {
        _pendingPushTimer = null;
        final pending = _pendingEndMs;
        if (pending == null) return;
        if (pending == _lastPushedEndMs) {
          _pendingEndMs = null;
          return;
        }
        _pushDeliveredEnd(force: true);
      },
    );
  }

  /// 🔴 2026-10-29：分片表尚未就绪时挂起的预热目标（ms）。
  ///   mpv 的 `open(startAt)` 发生在 master 展开完成之前（展开要 1.1~2.8s），
  ///   此刻连分片表都还没有 ⇒ 先记下位置，待 `_collectSegmentUrls` 收集完成后
  ///   自动补做（与鸿蒙同逻辑）。
  int? _pendingPrefetchTargetMs;

  /// 🔴 2026-10-29：建索引头部段数量（插队首）。
  ///
  ///   mpv 打开 m3u8 后会**从第 0 段开始**顺序拉若干分片（建播放列表索引 /
  ///   探测起播），这是**阻塞项**：索引没建成，seek 根本发不出去。
  ///   真机日志（小米 12S Pro 2026-10-29 21:31）：plist0 → plist3 依次回源，
  ///   耗时 2.7s；落点段 plist315 更是等到 open 后 4.3s 才到手。
  ///   故头部段必须**优先于**落点窗口开跑。
  static const int _kIndexHeadSegments = 4;

  /// 🔴 2026-10-15 新增：`_segmentUrls` 是由哪份 playlist 文本解析出来的。
  ///
  ///   仅用于 `_collectSegmentUrls` 的幂等守卫：内容相同即跳过重复解析。
  ///   不作为缓存 —— 内容一变就会重新收集并覆盖。
  String? _collectedFrom;

  // ───────────────────────────────────────────────────────────────────────
  // PTS 归一化（进度偏移根治）
  // ───────────────────────────────────────────────────────────────────────
  //
  // 移植自 hain_tv_legacy（TV 工程，已真机验证 residual 恒 0）。原理见
  // `lib/services/ts_pts_normalizer.dart` 头部与工作日志
  // `plan/worklogs/2026-10-11-mpv进度漂移根治-跨平台通用总结.md`。
  //
  // 一句话：mpv 的 time-pos 走「分片真实 PTS 轴」，duration 走「去广告 EXTINF
  // 名义轴」，两轴速率不同 ⇒ 进度条越播越偏。治法是把每段的 PTS/DTS/PCR 平移
  // 一个逐段常量 delta，使两轴同源。
  //
  // ⚠️ 与 legacy 的差异：legacy 恒开（其工程只有 mpv 一种后端）；主工程有
  //    mpv / exo / vlc 三种后端共存，且历史行为是无平移，故做成**可开关**，
  //    默认关闭，由上层按后端与用户设置决定（见 setPtsNormalize）。

  /// 是否启用 PTS 归一化。默认关闭（保持主工程历史行为，避免影响 exo/vlc）。
  bool _ptsNormalize = false;

  /// 🔴🔴 2026-10-17 新增：探测模式 —— 「只测量、不改字节」。
  ///
  /// 【为什么需要它】`_ptsNormalize` 一个开关同时承担了两件不同的事：
  ///   ① 建立 PTS 基准、计算每段 delta 并**施加**字节平移；
  ///   ② **判断「源的 PTS 轴是否可信」**。
  ///
  /// 上层原本的优化是「本次没裁掉任何广告片段 ⇒ 时间轴没变 ⇒ 关掉归一化」。
  /// 前半句对（不需要平移），后半句错 —— **时间轴没变，不等于时间轴是准的**。
  /// 源自身 PTS 错乱时（如真机 XiaoPaiTech BA001 2026101711 的加密源），
  /// EXTINF 名义轴是对的、真实 PTS 轴是乱跳的，两轴不一致恰恰**最需要**纠偏；
  /// 而关掉开关后连基准探测都停了，错乱直接暴露给播放器：
  ///   time-pos: 1299 → 1327 → 1330 → 1292 → 1299 → 1140 → 1128 → 990
  ///   用户观感即「进度条固定往后偏 20 秒」。
  ///
  /// 【语义】探测模式下：
  ///   · 仍然走完整的基准建立 + delta 计算（第 269 行 `_deltaFor` 的早退条件放宽）
  ///   · 但**绝不改字节**（第 1209/1781 行的平移施加处跳过）
  ///   · 每算出一个 delta 就打一条日志，供判断「源 PTS 是否可信」
  ///   · 一旦发现偏差超过阈值（[_kPtsDriftWarnMs]），说明源轴确实错乱，
  ///     上层应把它转成真正的 `_ptsNormalize = true` 来纠偏
  bool _ptsProbeOnly = false;

  /// 探测模式下，delta 偏离 0 超过该阈值即判定「源 PTS 轴错乱」（毫秒）。
  ///
  /// 取 500ms 的理由：正常源的段首 PTS 与 EXTINF 名义轴起点偏差在 ±100ms
  /// 内（关键帧对齐误差）；超过 500ms 已无法用「段内偏移」解释，必然是
  /// 累进性轴漂移。真机实测该加密源单段即跳 28 秒，远超阈值。
  static const int _kPtsDriftWarnMs = 500;

  /// 分段 → 该段在**去广告名义轴**上的起点（ms）。由上层从 M3u8AdFilter 装入。
  ///
  /// 🔴 键必须是**绝对 URL**，与 `?url=` 参数一致。两侧规则不统一会导致
  ///    查表全 miss、平移静默失效（legacy 与鸿蒙都踩过此坑）。
  Map<String, int> _segMeta = <String, int>{};

  /// 分段 → 已算出的 delta（ms）。同一分片在 seek 后可能被重复请求。
  final Map<String, int> _segDeltaCache = <String, int>{};

  /// 分段 → 已探测到的首帧 PTS（ms），仅用于埋点与排障。
  final Map<String, int> _segFirstPtsCache = <String, int>{};

  /// 判据：连续多少个分片读不出视频 PTS 就认定「本源 PTS 不可读」。
  ///
  /// 取 2 的理由：单个分片失败可能是切片边界等偶发因素，连续 2 个足以
  /// 排除偶发；同时把止损点压到最靠前 —— 真机实测该源连续失败 531 次，
  /// 若阈值取 3 会让前两个分片白付缓冲代价，取 2 则从第 3 个分片起就走流式。
  /// 见 `_deltaFor` 的 `no-pts` 分支与 `_proxySegment` 的因果注释。
  static const int _kPtsUnreadableThreshold = 2;

  /// 「本源是否能读出视频 PTS」的三态判定：
  ///   · `null` = 尚未判定（前几个分片还在探测）；
  ///   · `true`  = 已确认可读，走原有的「缓冲 + 改写 PTS」路径；
  ///   · `false` = 已确认不可读，后续分片直接流式转发，不再缓冲。
  ///
  /// 🔴 这是**源级**标志，不是逐分片标志：分片的封装方式由源决定，
  ///    同一源要么都能读出 PES PTS，要么都读不出。逐分片判断会反复付代价。
  bool? _ptsReadable;

  /// 连续读不出视频 PTS 的分片计数（读到一次即清零）。配合
  /// [_kPtsUnreadableThreshold] 把 [_ptsReadable] 从 `null` 推向 `false`。
  int _ptsUnreadableStreak = 0;

  /// 基准段（第一个能读到 PTS 的分片）的真实 PTS 与名义轴起点。
  ///
  /// 🔴 两者**必须同时**记住：只记 `_baseFirstPts` 会隐含假设「基准段的名义
  ///    起点 = 0」，而基准段不是列表首段时该假设不成立，会把基准段的名义起点
  ///    重复计入一次 ⇒ 所有分片被统一多平移 ⇒ 用户可见的「固定往后偏移」。
  int? _baseFirstPts;
  int? _baseFiltered;

  /// 🔴🔴 2026-10-17：基准所属的「名义轴区段」，用于 seek 后自动重建基准。
  ///
  /// 【为什么必须重建】
  ///   基准是**全局单例**，只在首个能读到 PTS 的分片上建立一次。用户从
  ///   319s 起播时，基准段就是 319s 那一片，`_baseFiltered` 记成它在名义轴
  ///   上的真实起点（≈318000ms）。但如果用户**快退到 90s**，此后请求的分片
  ///   全部来自名义轴 90s 附近，而 delta 仍按「相对 319s 基准」计算：
  ///
  ///     expected = baseFirstPts + (filtered − baseFiltered)
  ///              = 341480 + (90000 − 318000) = 113480ms
  ///     delta    = 113480 − 103480 = +10000ms     ← 凭空多平移 10 秒
  ///
  ///   实测真机日志（XiaoPaiTech BA001 2026101713）正是这个形态：
  ///     n=3  filtered=318000ms delta=-18000ms
  ///     n=5  filtered=90000ms  delta=-8000ms    ← 快退后 delta 整体换了基准
  ///   用户观感即「快退到目标进度后，位置往回偏十几秒」。
  ///
  /// 【判据】相邻两次请求的 `filtered` 相差超过 [kPtsBaseReseekGapMs] 就认为
  ///   发生了 seek（正常顺序播放，相邻分片名义差 = 段长，实测 ≤ 10.4s）。
  ///   阈值取 60s：远大于任何单段时长，又远小于一次有意的快退幅度。
  int? _lastRequestedFiltered;

  /// seek 判定阈值：相邻请求的名义轴跳跃超过此值即重建基准。
  static const int kPtsBaseReseekGapMs = 60000;

  /// 埋点节流计数（逐段打印会刷屏，上千段源尤甚）。
  int _axisLoggedIndex = 0;

  bool get isRunning => _server != null;

  /// 设置是否对子 M3U8 启用广告过滤。
  void setFilterEnabled(bool enabled) {
    _filterEnabled = enabled;
  }

  /// 设置去广告后是否清理孤立的 EXT-X-DISCONTINUITY 标记（Windows/fvp 需要）。
  void setDiscontinuityCleanup(bool enabled) {
    _discontinuityCleanup = enabled;
  }

  /// 设置 fvp 专属分段重编号 + 结构性 discontinuity 丢弃开关。
  /// 仅 fvp 后端开启：让每个分段代理 URL 全局唯一，规避 libmdk 段名复用卡死。
  void setFvpRenumber(bool enabled) {
    _fvpRenumber = enabled;
  }

  /// 设置是否启用 PTS 归一化（进度偏移根治）。
  ///
  /// ⚠️ 只在**真的需要**时开启：它要求媒体分片整段缓冲（无法再纯流式转发），
  /// 且会改写分片字节。对干净源（各段 delta≈0）字节零改动，开销仅为一次
  /// 首帧 PTS 探测。
  ///
  /// 关闭时会清空平移状态，避免残留基准污染后续播放。
  void setPtsNormalize(bool enabled) {
    if (_ptsNormalize == enabled) return;
    _ptsNormalize = enabled;
    if (!enabled) resetPtsBase();
    _log('PTS 归一化开关: $enabled');
  }

  /// 🔴🔴 2026-10-17 新增：设置「探测模式」（只测量、不改字节）。
  ///
  /// 与 [setPtsNormalize] 的关系：两者**正交**，可同时为 true
  /// （此时探测日志照打，但字节仍按 `_ptsNormalize` 的实际值处理）。
  /// 典型用法见 [ad_filter_engine.dart]：
  ///   · 裁掉了广告   → setPtsNormalize(true)  + setPtsProbeOnly(false) = 真平移
  ///   · 没裁掉广告   → setPtsNormalize(false) + setPtsProbeOnly(true)  = 只探测
  void setPtsProbeOnly(bool enabled) {
    if (_ptsProbeOnly == enabled) return;
    _ptsProbeOnly = enabled;
    _log('PTS 探测模式: $enabled（只测量不改字节）');
  }

  /// 探测模式下已发现的最大绝对偏差（ms），供上层决定是否升级为真平移。
  int _ptsMaxDriftSeenMs = 0;
  int get ptsMaxDriftSeenMs => _ptsMaxDriftSeenMs;

  /// 装入分段元数据（绝对 URL → 去广告名义轴起点 ms），并重置平移基准。
  ///
  /// 🔴 每次换播放列表**必须**调用：换了列表意味着真实/名义两条轴都换了基准，
  ///    沿用旧基准会让新列表的分片被平移错的值。
  void setSegmentMeta(Map<String, int> meta) {
    _segMeta = Map<String, int>.from(meta);
    resetPtsBase();
    _log('PTS 元数据已装入：${_segMeta.length} 段');
  }

  /// 当前已装入的元数据条数（仅用于日志与排障）。
  int get segmentMetaCount => _segMeta.length;

  /// 重置平移基准与逐段缓存。换源/换集/换列表时必须调用。
  void resetPtsBase() {
    _baseFirstPts = null;
    _baseFiltered = null;
    _lastRequestedFiltered = null;
    _segDeltaCache.clear();
    _segFirstPtsCache.clear();
    _axisLoggedIndex = 0;
    // 🔴 换源必须一并复位「本源 PTS 是否可读」的判定：上一个源读不出 PTS
    //    不代表新源也读不出，否则新源会被错误地永久跳过 PTS 改写。
    _ptsReadable = null;
    _ptsUnreadableStreak = 0;
  }


  void _log(String message) {
    WindowsLogger.log('LocalM3u8Proxy', message);
  }




  /// 节流日志：同一 key 在窗口内只打一次。用于高频路径（每段都会走）避免刷屏。
  final Map<String, DateTime> _throttleStamps = {};
  void _logThrottled(String message, {Duration window = const Duration(seconds: 5)}) {
    final now = DateTime.now();
    final last = _throttleStamps[message];
    if (last != null && now.difference(last) < window) return;
    _throttleStamps[message] = now;
    _log(message);
  }

  /// 计算某分片需要平移的 delta（ms）。0 表示无需平移（透传原字节）。
  ///
  /// 【原理】去广告只删播放列表的**行**，不改分片**字节**。于是：
  ///     · 真实 PTS 轴 = 分片里编码的 PTS（**含广告**的原始时间线）
  ///     · 名义轴     = 去广告后 EXTINF 累加（mpv 的 duration 走这条）
  ///   mpv `time-pos` 走真实轴、`duration` 走名义轴 ⇒ 进度条越播越偏。
  ///
  ///   修法：把每段的 PTS 平移 delta，使 `该段首 PTS + delta == 名义轴起点`。
  ///   以**基准段**（第一个能读到 PTS 的分片）为原点：
  ///     expected(i) = baseFirstPts + (filtered(i) − baseFiltered)
  ///     delta(i)    = expected(i) − firstPts(i)
  ///
  ///   🔴 与鸿蒙的差异：鸿蒙用 `filteredMs = index × 2000`（其源恰为 2s/段），
  ///     本实现一律用 [M3u8AdFilter] 产出的**真实 EXTINF 累加**，避免源段长
  ///     非整 2 秒时引入新的系统性误差。这是 legacy 相对鸿蒙的改进，沿用。
  /// [establishBase] 是否允许本调用建立 PTS 基准。
  ///
  /// 🔴 预取线程必须传 false：基准 `_baseFirstPts` 是**全局单例**（只建立一次），
  ///    而预取与播放器直连是并发的。若预取线程先返回并建立了基准，基准就会落在
  ///    一个「靠后的随机分片」上，此后所有分片的 delta 都相对错误基准计算
  ///    ⇒ 整条时间轴错位。基准只能由**播放器真实请求路径**（直连）建立。
  Future<int> _deltaFor(String segUrl, List<int> bytes,
      {bool establishBase = true}) async {
    // 🔴 探测模式也必须走完整流程：它的全部价值就在「算出 delta 但不施加」，
    //   提前返回会让「源 PTS 是否可信」永远无法判断（这正是 2026-10-17 真机
    //   进度条乱跳的成因）。
    if (!_ptsNormalize && !_ptsProbeOnly) return 0;
    if (_segMeta.isEmpty) return 0;

    // 命中缓存（同一分片可能被 seek 后重复请求）。
    final cached = _segDeltaCache[segUrl];
    if (cached != null) return cached;

    final filtered = _segMeta[segUrl];
    if (filtered == null) {
      // 🔴 查表 miss 是**静默失效**的主要来源（鸿蒙「坑 2」）。
      //   必须打日志，否则表现为「机制装了但完全没生效」而无人察觉。
      _logThrottled('PTS skip: no-meta url=$segUrl');
      return 0;
    }

    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final first = firstPesPtsMs(data, videoOnly: true);

    if (first == null) {
      // 🔴🔴 2026-10-16 新增：连续读不出 PTS 时，判定「本源 PTS 不可读」，
      //   让 `_proxySegment` 后续分片改走流式转发，不再付整段缓冲代价。
      //
      //   为什么用「连续计数」而不是「一次判定」：单个分片读不出 PTS 可能是
      //   偶发（切片边界、首包非 PES 等），此时关闭改写会漏掉本该修的偏移。
      //   连续 `_kPtsUnreadableThreshold` 次失败才认定是源级属性。
      //
      //   背景（模拟器日志 Xiaomi 12S Pro.2026101620）：
      //     `no-pts` 349 次 + `no-meta` 1 次 = 350 次 delta 全为 0，
      //     `pts-shift` 的 `len=N->N` 350/350 字节数完全相同 —— 即每个分片
      //     都白付了「整段读进内存 + 主 isolate 往返」，却一个 PTS 都没改。
      //     该开销在主 isolate 上串行累积，是「跳过广告位置卡死、有声音没画面」
      //     的直接原因（详见 `_proxySegment` 内的完整因果注释）。
      _ptsUnreadableStreak++;
      if (_ptsUnreadableStreak >= _kPtsUnreadableThreshold &&
          _ptsReadable != false) {
        _ptsReadable = false;
        _log(
          'PTS 归一化：连续 $_ptsUnreadableStreak 个分片读不出视频 PTS，'
          '判定本源 PTS 不可读 ⇒ 后续分片改走流式转发（不再缓冲改写）',
        );
      }
      _logThrottled('PTS skip: no-pts filtered=${filtered}ms url=$segUrl');
      return 0;
    }
    // 读到 PTS 即证明本源可读，清零计数器并恢复改写路径。
    _ptsUnreadableStreak = 0;
    if (_ptsReadable == null) _ptsReadable = true;
    _segFirstPtsCache[segUrl] = first;

    // 🔴🔴 seek 检测：快退/快进后必须重建基准，否则 delta 按旧基准算会凭空多平移。
    //   详见 `_lastRequestedFiltered` 的字段注释（真机 2026-10-17 实证）。
    if (establishBase) {
      final last = _lastRequestedFiltered;
      if (last != null && (filtered - last).abs() > kPtsBaseReseekGapMs) {
        _log(
          'PTS 基准重建（检测到 seek）：名义轴 ${last}ms → ${filtered}ms '
          '（跳跃 ${(filtered - last).abs()}ms > ${kPtsBaseReseekGapMs}ms）',
        );
        _baseFirstPts = null;
        _baseFiltered = null;
        // 旧缓存是旧基准下的产物，跨基准复用必错。
        _segDeltaCache.clear();
      }
      _lastRequestedFiltered = filtered;
    }

    // 建立基准：第一个能读到 PTS 的分片即原点。
    //
    // 🔴 必须**同时**记住基准段的名义轴起点，理由见 `_baseFiltered` 的字段注释：
    //   只记真实 PTS 会让基准段的名义起点被重复计入，表现为「固定往后偏移」。
    if (_baseFirstPts == null && establishBase) {
      // 🔴🔴🔴 2026-10-18：锚点用**名义值** `filtered`，不用真实值 `first`。
      //
      //   【原写法的问题】`_baseFirstPts = first` ⇒ 基准段 delta 恒为 0，
      //   即**基准段自身从不平移**，它的真实 PTS 被当作正确锚点。
      //   于是基准段自己的轴偏差 Δ = (first − filtered) 被**继承给之后
      //   所有分片**：`expected = first_base + (filtered_n − filtered_base)`，
      //   整条轴 = 基准段真实轴，而非名义轴。
      //
      //   【真机铁证】XiaoPaiTech BA001 2026101817，每次 seek 重建基准：
      //     filtered=431120   first=439360   Δ=+8240ms
      //     filtered=537440   first=551800   Δ=+14360ms
      //     filtered=839480   first=863200   Δ=+23720ms
      //     filtered=1038520  first=1065800  Δ=+27280ms
      //   Δ 随 seek 位置**单调增大** ⇒ 用户「越往后偏移递增」。
      //   这正是历史 10-11 记载的「两条轴速率不同」在基准机制上的具体形态。
      //
      //   【改法】锚点取名义值后：
      //     expected = filtered_base + (filtered_n − filtered_base) = filtered_n
      //   即**每一段（含基准段）都独立对齐到自己的名义轴起点**，
      //   不再继承任何基准偏差。基准段 delta = filtered − first ≠ 0，
      //   也会照常平移。
      //
      //   【安全性】源本就对齐时 Δ=0，delta 仍为 0，行为不变；
      //   只有 Δ≠0 的源才改变，且方向是「更贴合名义轴」。
      _baseFirstPts = filtered;
      _baseFiltered = filtered;
      _log(
        'PTS 基准已建立：baseFiltered=${filtered}ms trueFirst=${first}ms '
        'Δ=${first - filtered}ms baseUrl=$segUrl'
        '（锚点=名义值，基准段也参与对齐）',
      );
    }

    // 🔴 预取线程在基准尚未建立时到达：此时算不出正确 delta（基准还没定），
    //   直接放弃缓存该分片的 delta（返回 0 ⇒ 出口不平移）。
    //   这比「抢建一个错误基准」安全得多 —— 错误基准会污染**所有**分片。
    if (_baseFirstPts == null) {
      _logThrottled('PTS skip: 基准未建立，预取分片不平移 url=$segUrl');
      return 0;
    }

    final expected = _baseFirstPts! + (filtered - _baseFiltered!);
    final delta = expected - first;

    // 🔴🔴 探测模式：记录这里算出的 delta（= 源 PTS 轴相对名义轴的偏差），
    //   但**不施加**。这是判断「源轴是否可信」的唯一依据。
    //
    //   偏差含义：`delta` 是「要让该段首帧 PTS 落到名义轴起点上，需要平移多少」。
    //   一个健康的源，逐段 delta 应当基本恒定（只反映首帧的对齐误差）；
    //   若 delta 逐段剧烈变化（真机实测 28s/−158s/−138s 乱跳），说明源自身的
    //   PTS 轴是断的，此时**必须**启用真平移，否则播放器时间轴跟着乱。
    if (_ptsProbeOnly) {
      final absDelta = delta.abs();
      if (absDelta > _ptsMaxDriftSeenMs) _ptsMaxDriftSeenMs = absDelta;
      _axisLoggedIndex += 1;
      // 节流同 PTS axis：首段必打，其后每 50 段一次；另外只要偏差超过阈值
      //   （说明源轴确实错乱）就立即打一条，不能被节流吞掉。
      final overThreshold = absDelta > _kPtsDriftWarnMs;
      if (_axisLoggedIndex == 1 || _axisLoggedIndex % 50 == 0 || overThreshold) {
        _log(
          'PTS probe: n=$_axisLoggedIndex filtered=${filtered}ms trueFirst=${first}ms '
          'delta=${delta}ms${overThreshold ? ' ⚠️ 超阈值($_kPtsDriftWarnMs ms)，源 PTS 轴不可信' : ''}',
        );
      }
      // 🔴🔴 为什么不在这里「自动升级为真平移」—— 这条捷径看似能立刻纠偏，
      //   实际会制造更严重的跳变，故**刻意不做**：
      //
      //   `_shiftPtsChecked(plain, delta)` 里的 `delta` 是**相对基准段**的量：
      //       expected = _baseFirstPts + (filtered - _baseFiltered)
      //       delta    = expected - first
      //   基准段自身 delta 恒为 0（不打平移）。若基准段已按原字节发出、之后
      //   的分片才加上平移，两组分片的 PTS 轴就错开了一个 delta，播放器在
      //   切换点上会看到**新的突变** —— 等于用一个跳变换掉另一个跳变。
      //
      //   正确修法只有一条：**在起播前就决定要不要平移**，让整条时间轴从
      //   第一个分片起就是同一条轴。落地方式由上层 `ad_filter_engine.dart`
      //   按「首段探测 → 判定 → 若不可信则重建代理并开真平移」的顺序完成。
      //   这里的职责严格限定为「测量并告警」，不越权改状态。
    } else {
      // 埋点：打印两条轴的对照，`residual` 是生效的唯一判据（平移后应恒为 0）。
      //
      // 节流：逐段打印会刷屏（一个点播源上千段）。策略是**首段必打**
      //   （用于确认基准建立正确），其后每 50 段打一次（用于观察漂移趋势）。
      final shifted = first + delta;
      _axisLoggedIndex += 1;
      if (_axisLoggedIndex == 1 || _axisLoggedIndex % 50 == 0) {
        _log(
          'PTS axis: n=$_axisLoggedIndex filtered=${filtered}ms trueFirst=${first}ms '
          'expected=${expected}ms delta=${delta}ms shifted=${shifted}ms '
          'residual=${shifted - expected}ms',
        );
      }
    }

    _segDeltaCache[segUrl] = delta;
    return delta;
  }

  /// 对一段**明文** TS 做 PTS 平移，带自校验；校验失败一律返回原字节。
  ///
  /// 🔴 自校验不可省：[normalizeTsPts] 只改 PTS/DTS/PCR、**不改
  ///    continuity_counter**，一旦包边界判断错位，输出长度不变、无异常、
  ///    无日志 —— 属于静默损坏，播放器只会表现为花屏/音画不同步/时长异常，
  ///    排查成本极高。故写回前用「平移前后首帧 PTS 差 == delta」自证一次。
  ///
  /// 🔴🔴 2026-10-16 记录一次**已被证伪的假设**，避免日后重走弯路：
  ///
  ///   真机日志出现 `mpv[ad] warn: Invalid audio PTS: 983.016775 -> 983.968800`
  ///   后，曾怀疑是本函数对**音频** PES（stream_id 0xC0–0xDF）施加了由视频
  ///   首帧算出的 delta、而这里的自校验写成 `videoOnly: true` 只验视频，
  ///   导致「音频被改坏却无人发觉」。据此还加过一段 `_audioShiftOk()` 追加校验。
  ///
  ///   **该假设已被反证**（荣耀平板 V8 Pro 日志 2026101516）：
  ///     16:25:50 mpv 起播 URL 127.0.0.1:40707 → 3 次 Invalid audio PTS
  ///     16:26:46 exo 起播 **同一个 URL 40707** → 此后 0 次
  ///   两者吃的是**同一份**代理字节流（本文件完全不感知后端类型），
  ///   字节流若真被改坏，exo 必炸。⇒ 字节流无罪，问题在 mpv 侧缓存模式。
  ///
  ///   `_audioShiftOk()` 已随之删除：它会在音视频 PTS 基准正常不同源时
  ///   放弃平移，反而让进度条偏移回归，属净负面改动。
  Uint8List _shiftPtsChecked(Uint8List plain, int deltaMs) {
    if (deltaMs == 0) return plain;
    final shifted = normalizeTsPts(plain, deltaMs);
    final check = verifyPtsShift(plain, shifted, deltaMs, videoOnly: true);
    if (!check.ok) {
      _log(
        'PTS 平移自校验失败，回退原始字节：delta=${deltaMs}ms '
        'before=${check.beforeMs} after=${check.afterMs} reason=${check.reason}',
      );
      return plain;
    }
    return shifted;
  }

  String? get baseUrl {
    final server = _server;
    if (server == null) return null;
    return 'http://${server.address.host}:${server.port}';
  }

  /// 启动本地代理服务器。
  /// 返回代理根地址，例如 http://127.0.0.1:12345
  Future<String> start() async {
    if (_server != null) {
      return baseUrl!;
    }
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest);
    _client ??= http.Client();
    currentInstance = this;
    _statStartedAt = DateTime.now();
    _log('LocalM3u8Proxy started at $baseUrl');
    return baseUrl!;
  }

  /// 设置当前播放列表内容与原始请求头。
  ///
  /// [prefetch] 是否开启本源的并发分片预取（由 AdFilterEngine 按开关传入）。
  /// 默认 false，保持主工程历史行为。
  ///
  /// [primeHead] 是否**立即**开始「建索引头部段」预热（mpv 后端专用）。
  ///
  /// 🔴🔴 2026-10-29 真机日志实锤（小米 12S Pro 2026-10-29 22:44）：
  ///   22:44:46.971  AdFilterEngine 拿到完整 media 列表（621 段）
  ///   22:44:49.078  MpvBackend open（**2.1s 之后**）
  ///   22:44:49.2x   mpv 请求 plist0（建索引的**阻塞项**）→ 22:44:51.384 才拿到
  ///   ⇒ 预热若等到 open 才开始，就只能跟 mpv **抢**同一条下载，
  ///     而 mpv 的 plist0 恰恰是整条起播链的阻塞项。
  ///   本次把分片表收集 + 头部段预热**提前到 setPlaylist**（= open 前约 2s），
  ///   plist0 在 mpv 开口前就已备好 ⇒ mpv 首次请求直接命中本地缓存。
  ///
  /// 🔴🔴🔴 2026-11-16：新增 [reuseState] —— **同源复用**（切播放器后端时用）。
  ///
  ///   【背景：为什么切后端必须复用状态】
  ///     Windows 上把播放器从 mpv 切到 VLC 时，上游会重新走一遍
  ///     `AdFilterEngine.filterM3u8` ⇒ 重新下载 master、重新展开变体、
  ///     重新收集 1490 段分片表、重新预热。实测（Windows 真机 2026-11-16）：
  ///       20:55:50 用户点击切换
  ///       20:56:04 新后端才 attach          ← 中间 **14 秒**（假死）
  ///       20:56:08 open
  ///       20:56:15 首个 proxySegment request ← 又 **7 秒**才开始拉流
  ///     其中被白白丢掉的东西是**大量可复用的成果**：
  ///       · 已展开的 media playlist（125KB，展开要 2.4 秒）
  ///       · 1490 段的分片表与每段的名义轴起点
  ///       · 已预热下载好的分片字节（落点窗口 13 段 + 头部段）
  ///
  ///   【reuseState=true 时的行为】
  ///     保留：`_expandedPlaylist`（展开结果）、`_expandedAt`/`_expandedIsVod`、
  ///           `_segmentUrls`/`_segmentStartMs`（分片表）、`_primeCache`
  ///           （已预热字节）、`_prefetchCache`（已预取字节）、`_variantTextCache`。
  ///     重置：换源语义上必须作废的**队列**（预热队列/预取队列）与落点挂起标记。
  ///
  ///   【安全性】
  ///     · 分片表与字节缓存的 key 都是**解码后的 CDN 原始地址**（不含
  ///       `hseg` 这类重写参数），故 mpv（重编号）与 VLC（不重编号）之间
  ///       **可以互相复用**。
  ///     · PTS 平移是在**出口处**按 `_ptsNormalize` 判定的（关闭时
  ///       `_deltaFor` 直接返回 0），缓存里存的始终是**未平移的原始字节**，
  ///       故换后端不会把「已平移的字节」喂给另一个后端。
  void setPlaylist(String content, Map<String, String> headers,
      {bool prefetch = false,
      bool primeHead = false,
      bool reuseState = false,
      bool renumberSegments = false}) {
    // 🔴🔴 2026-11-14：变体文本缓存**不在这里清**。
    //
    //   上游顺序：`AdFilterEngine` 下载变体文本 → `cacheVariantText()`
    //            → `setPlaylist()`。
    //   若在方法入口清缓存，会把**刚交进来的那份当场删掉** ⇒
    //   代理展开 master 时又下一次（白下载 125KB）。
    //   Windows 真机日志 2026-11-14（mpv 后端）：
    //     20:40:13  master 已展开用于元数据重建：1565 个片段   ← 上游已下载
    //     20:40:22  master 展开：下载 2447ms ... 125451 字节   ← 又下了一遍
    //
    //   改为由上游在**每次处理新源之前**显式调 `clearVariantTextCache()`，
    //   此时旧源条目作废、新源条目随后写入，互不干扰。
    _playlistContent = content;
    _prefetchEnabled = prefetch;
    // 🔴🔴🔴 2026-11-16：**同源复用**（切播放器后端）时保留展开结果/分片表/
    //   已预热字节，只作废「队列」类状态。
    if (!reuseState) {
      // 换源/换集必须重置展开缓存，否则会沿用上一个源展开出的 media playlist。
      _expandedPlaylist = null;
      _expandedAt = null;
      _expandedIsVod = false;
      // 🔴 换源/换集必须清空预取缓存，否则新源会命中旧源分片（内容错误）。
      //    与 _playlistGen 自增同理，这里额外清 _segmentUrls 防止旧源分片表污染。
      _clearPrefetchCache();
    } else {
      // 复用：分片表与展开结果继续有效（同一个源），但**队列**必须作废 ——
      // 旧队列里的分片下标属于上一个后端的节奏，续着跑会抢新后端的带宽。
      _log('复用既有状态（同源切换后端）：'
          '展开缓存=${_expandedPlaylist != null ? "有" : "无"}，'
          '分片表=${_segmentUrls.length} 段，'
          '已预热=${_primeCache.length} 段');
      _prefetchQueue.clear();
      _primeQueue.clear();
      _primeQueued.clear();
      _primePriority.clear();
      _prefetchAnchorIndex = -1;
      // 🔴🔴🔴 2026-11-16：**展开结果的「重编号模式」必须与本次一致**。
      //
      //   mpv 模式会丢掉 `#EXT-X-DISCONTINUITY`、剥离 AES key 标签并注入
      //   `hseg`/`decrypt` 参数；VLC 模式则原样保留。展开结果里带着
      //   **另一种模式**的产物时（例如 VLC 复用 mpv 的展开结果），
      //   播放列表形态与本次后端不匹配。
      //
      //   处理：**作废展开缓存**（强制重新展开），但**保留**分片表与
      //   字节缓存 —— 后两者的 key 都是「解码后的 CDN 原始地址」，
      //   与重编号模式无关，跨模式完全可复用。
      //   重新展开并不贵：变体文本已由上游交到代理手里（见
      //   `cacheVariantText`），展开只需「过滤 + 重写」（约 120ms），
      //   不再有 2.4 秒的下载。
      if (_expandedPlaylist != null && _playlistRenumbered != renumberSegments) {
        _log('展开缓存的重编号模式不同（$_playlistRenumbered → $renumberSegments）'
            '，作废展开缓存并重新展开（分片表与字节缓存保留）');
        _expandedPlaylist = null;
        _expandedAt = null;
        _expandedIsVod = false;
        _collectedFrom = null;
      }
    }
    _playlistRenumbered = renumberSegments;
    // 代次自增，让仍在途的旧源展开结果作废（见 _playlistGen 注释）。
    _playlistGen++;
    _baseHeaders
      ..clear()
      ..addAll(headers);
    // 🔴 2026-10-29：换源后预热目标作废（新源的分片表/下标都不同了）。
    //    同源复用时**保留**它：新后端 open 时会重新登记落点，
    //    保留旧值可让「挂起的落点」不至于丢掉。
    if (!reuseState) _pendingPrefetchTargetMs = null;
    // 🔴🔴 2026-11-14：**master 不能按 media 收集分片**。
    //
    //   master 里唯一一行"媒体行"其实是**变体子列表**（`.../4390kb/hls/index.m3u8`），
    //   而 `rewriteToLocalProxy` 会把这一行也改写成 `/segment?url=...` 形态，
    //   于是 `_collectSegmentUrls` 把它当成**第 1 个媒体分片**收进来。
    //
    //   后果（Windows 真机日志 2026-11-14 实锤）：
    //     11:24:01  Prefetch: 收集分片 1 个，首片=.../4390kb/hls/index.m3u8
    //     11:24:03  Prime: 预热就绪 125451 bytes .../4390kb/hls/index.m3u8
    //                ← 把**变体播放列表本身**当下好的分片预热了一遍
    //     11:24:20  master 展开：下载 2531ms + ... 125451 字节
    //                ← 同一份 125451 字节**又被下载了一遍**（变体列表）
    //   即：白下载一次 125KB，且预热队列里躺着一个永远不会被播放的分片。
    //
    //   真正的分片表只能在**展开之后**收集（见 `_resolvePlaylistContent`
    //   末尾的 `_collectSegmentUrls(expanded)`），那里拿到的才是 1490 个媒体分片。
    if (!_isMasterPlaylist(content)) {
      // 🔴 2026-10-29：**立刻**收集分片表（纯解析，零网络开销），
      //   这样头部段预热能比 mpv 的 open 提前约 2s 开始。
      _collectSegmentUrls(content);
    } else {
      // master ⇒ 分片表要等展开后再收集，先清空以免残留上一个源的分片表。
      // 🔴🔴 2026-11-16：同源复用时**不清**分片表 —— 它对同一个源依然有效，
      //   清掉会让新后端从零重建（1490 段重新收集 + 落点重新定位）。
      if (!reuseState) {
        _collectedFrom = null;
        _segmentUrls = const [];
        _segmentStartMs = const [];
        // 🔴 2026-11-21：换源 ⇒ 清掉「已交付分片」记录，否则缓存条右端
        //   会残留上一个源的下标（换源后播放器从 0 开始请求 ⇒ 右端反而
        //   停在旧源的高位，缓存条会画满整条）。
        _maxReadySegmentIndex = -1;
        // 推送去重状态一并重置（否则新源首个右端会被误判为「没变化」）。
        _lastPushedEndMs = null;
        _lastDeliveredEndPushAt = DateTime.fromMillisecondsSinceEpoch(0);
        _pendingEndMs = null;
        _pendingPushTimer?.cancel();
        _pendingPushTimer = null;
      }
      // 🔴 2026-11-14：**提前预热展开**。
      //   播放器（VLC/mpv）拿到代理地址后会立刻请求 `/playlist.m3u8`，
      //   而展开（下载变体列表 + 去广告过滤）要 2.5s+ —— 若等到这次请求
      //   才做，下载就**串行压在播放器的首帧之前**（起播延迟的直接来源）。
      //   这里在 setPlaylist 时就异步开始展开，让它与播放器的准备动作并行。
      unawaited(_prewarmExpandedPlaylist());
    }
    if (primeHead && !_isMasterPlaylist(content)) {
      _primeHeadSegments(force: true);
    }
  }

  /// 🔴 2026-11-14：提前预热 master 展开（与播放器的起播准备并行）。
  ///
  /// 只触发一次；真正的展开逻辑与结果缓存见 [_resolvePlaylistContent]。
  /// 失败一律吞掉（展开失败本就会回退原 master，不该影响起播）。
  Future<void> _prewarmExpandedPlaylist() async {
    try {
      await _resolvePlaylistContent();
    } catch (e) {
      _log('master 预热展开失败（忽略）: $e');
    }
  }

  Future<void> stop() async {
    _closing = true;
    // 停止时清空预取缓存并让在途队列退出（_drainPrefetchQueue 会检查 _closing）。
    _clearPrefetchCache();
    // 关闭缓冲右端推送流（订阅方需自行处理 stream 结束）。
    _pendingPushTimer?.cancel();
    _pendingPushTimer = null;
    _pendingEndMs = null;
    if (!_deliveredEndController.isClosed) {
      await _deliveredEndController.close();
    }
    await _server?.close(force: true);
    _server = null;
    _playlistContent = null;
    _expandedPlaylist = null;
    _expandedAt = null;
    _expandedIsVod = false;
    _playlistGen++;
    _baseHeaders.clear();
    // HttpClient.close() 会等待 pending 请求结束，这里不阻塞关闭流程，
    // 避免应用退出时因正在下载的 segment 而卡顿。
    final client = _client;
    _client = null;
    if (client != null) {
      try {
        client.close();
      } catch (_) {
        // 忽略关闭错误
      }
    }
    _closing = false;
    _log('LocalM3u8Proxy stopped');
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      final method = request.method.toUpperCase();
      final path = request.uri.path;

      if (method == 'OPTIONS') {
        await _serveCorsPreflight(request);
        return;
      }

      if (path == '/playlist.m3u8') {
        await _servePlaylist(request, isHead: method == 'HEAD');
      } else if (path.startsWith('/s/') ||
          path == '/segment' ||
          path == '/segment.ts') {
        // 🔴 2026-12-03：`/s/<base64url>.ts` 是**主路径**。
        //   ffmpeg 的 `av_match_ext` 用 `strrchr(url,'.')` 取扩展名
        //   ⇒ 扩展名必须在整条 URL 最末尾，且中途不能有点号 ⇒ 必须 base64url。
        //   详见 [encodeBase64Url] 的源码级分析。
        //   `/segment` 保留兼容旧缓存列表（老列表里还是旧形态）。
        _statSegmentRequests++;
        await _proxySegment(request, isHead: method == 'HEAD');
      } else {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('Not found')
          ..close();
      }
    } catch (e, stack) {
      // 🔴 2026-10-23（第八轮）：代理**停止过程中**的在途请求异常属正常收尾，
      // 不再打完整堆栈。
      //
      // 实测（Windows 真机 22:36:31 退出播放页）：`stop()` 里 `client.close()`
      // 会让在途的 segment 请求随即抛
      // `ClientException: Connection closed while receiving data`，
      // 旧实现把 **39 行堆栈**打进日志 —— 真机日志里这个噪音比真正的错误还多，
      // 反而把要紧的行淹掉。
      //
      // 判断条件用 `_client == null`（而不只是 `_closing`）：`stop()` 末尾会把
      // `_closing` 复位成 false，而在途请求的异常回调发生在那**之后**
      // （日志时序：先 "LocalM3u8Proxy stopped"，后 "handleRequest error"）。
      if (_closing || _client == null) {
        _log('LocalM3u8Proxy 请求在代理停止时中断: $e');
      } else {
        _log('LocalM3u8Proxy handleRequest error: $e');
        _log('$stack');
      }
      try {
        request.response
          ..statusCode = HttpStatus.internalServerError
          ..write('Internal server error')
          ..close();
      } catch (_) {}
    }
  }

  Future<void> _serveCorsPreflight(HttpRequest request) async {
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..headers.add('Access-Control-Allow-Origin', '*')
      ..headers.add('Access-Control-Allow-Methods', 'GET, HEAD, OPTIONS')
      ..headers.add('Access-Control-Allow-Headers', 'Range, Content-Type')
      ..headers.add('Access-Control-Max-Age', '86400');
    await response.close();
  }

  Future<void> _servePlaylist(
    HttpRequest request, {
    bool isHead = false,
  }) async {
    final content = await _resolvePlaylistContent();
    final bytes = utf8.encode(content);
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
      ..headers.add('Content-Length', bytes.length.toString())
      ..headers.add('Access-Control-Allow-Origin', '*')
      ..headers.add('Cache-Control', 'no-cache, no-store, must-revalidate');
    if (!isHead) {
      response.add(bytes);
    }
    await response.close();
  }

  /// 在**最终 media playlist**（分片行已是 `$baseUrl/segment?url=<CDN>` 代理形态）
  /// 上重建 PTS 归一化元数据表。
  ///
  /// 键的形态必须与代理查表时一致：代理是在 `_proxySegment` 里把请求的 `?url=`
  /// 解出**原始 CDN 绝对地址**后调用 `_deltaFor(targetUrl, ...)` 的，所以这里
  /// 也要解出 `?url=` 参数做键，而**不能**用整条代理 URL。
  ///
  /// 值 = 该分片在**去广告名义轴**上的起点（ms），按 `#EXTINF` 累加得到，
  /// 与 `M3u8AdFilter._rebuildSegMeta` 的语义保持一致（这样 mpv 的 duration
  /// 轴与平移目标轴才同源）。
  void _rebuildSegMetaFromProxyPlaylist(String playlist) {
    if (playlist.isEmpty) return;

    final meta = <String, int>{};
    var accMs = 0; // 去广告名义轴累计
    var pendingMs = 0; // 当前 #EXTINF 声明的段长（待消费）
    var hasPending = false;

    for (final raw in playlist.replaceAll('\r\n', '\n').split('\n')) {
      final item = raw.trim();
      if (item.isEmpty) continue;

      if (item.startsWith('#EXTINF:')) {
        final m = RegExp(r'#EXTINF:\s*([0-9.]+)').firstMatch(item);
        final sec = double.tryParse(m?.group(1) ?? '') ?? 0;
        pendingMs = (sec * 1000).round();
        hasPending = true;
        continue;
      }
      if (item.startsWith('#')) continue; // 其余标签不贡献时长

      final cdnUrl = _realUrlOfProxySegment(item);
      if (cdnUrl == null) continue;

      meta[cdnUrl] = accMs;
      accMs += hasPending ? pendingMs : 0;
      hasPending = false;
      pendingMs = 0;
    }

    if (meta.isEmpty) {
      _log('PTS 元数据重建：最终 media 列表未解析出任何分片，保持原表');
      return;
    }

    // 直接写入本对象的表（而非经 M3u8AdFilter 的静态表），因为此处已是
    // 最终形态、无需再过一次绝对化。同时重置基准，避免沿用旧轴的原点。
    _segMeta = meta;
    resetPtsBase();
    _log('PTS 元数据已重建（最终 media 列表）：${_segMeta.length} 段，'
        '名义轴总长=${accMs}ms');
  }

  /// 把 `$baseUrl/segment?url=<encoded CDN>` 还原为原始 CDN 绝对地址。
  /// 非代理形态（例如已是裸 URL）则原样返回；无法解析返回 null。
  static String? _realUrlOfProxySegment(String line) {
    // 🔴 2026-12-03：先按统一入口解析（`/s/<b64>.ts` 主形态 + 两种旧形态）。
    if (line.startsWith('http://127.0.0.1') ||
        line.startsWith('http://localhost') ||
        line.contains('/s/')) {
      final v = extractCdnUrlFromProxyUrl(line);
      if (v.isNotEmpty) return v;
    }
    final idx = line.indexOf('url=');
    if (idx < 0) {
      // 不是代理形态：仅接受绝对 http(s) 地址，其余（相对路径）放弃。
      return line.startsWith('http') ? line : null;
    }
    var v = line.substring(idx + 4);
    final amp = v.indexOf('&');
    if (amp >= 0) v = v.substring(0, amp);
    if (v.isEmpty) return null;
    try {
      return Uri.decodeComponent(v);
    } catch (_) {
      return v;
    }
  }

  /// 返回 `playlist.m3u8` 的响应体：master 就地展开为 media（见 `_expandedPlaylist` 注释）。
  Future<String> _resolvePlaylistContent() async {
    final content = _playlistContent ?? '#EXTM3U\n#EXT-X-ENDLIST\n';

    if (!_isMasterPlaylist(content)) {
      // 单级 media playlist：也要收集分片表，否则预取没有可定位的下标
      // （鸿蒙侧踩过：只在 master 分支收集 ⇒ 单级源预取整源失效）。
      // 🔴 2026-10-29：分片表收集**不再**受「连续预取」开关限制。
      //   收集是纯解析（无网络开销），而起播预热（primePrefetchAt）依赖它
      //   把播放位置换算成分片下标 ⇒ 关掉连续预取的用户同样需要它。
      _collectSegmentUrls(content);
      return content;
    }

    // TTL 窗口内直接复用（展开成功用展开结果；失败则退回原 master，不做重试风暴）。
    final at = _expandedAt;
    final ttl = _expandedIsVod ? _kExpandedVodTtl : _kExpandedTtl;
    if (at != null && DateTime.now().difference(at) < ttl) {
      return _expandedPlaylist ?? content;
    }

    // 🔴 2026-11-14：**并发去重**。
    //   播放器（尤其是 VLC）会反复请求 `/playlist.m3u8`（起播、seek、换清晰度…），
    //   若每次都在 TTL 窗口外重新展开，就会**重复下载同一份变体列表**。
    //   Windows 真机日志 2026-11-14：同一次起播里 125451 字节被下了两遍
    //   （一遍当"分片"预热、一遍当 master 展开）。
    //   这里用同一个 Future 复用「正在进行的展开」。
    final inflight = _expanding;
    if (inflight != null) {
      final result = await inflight;
      return result ?? content;
    }

    final future = _doExpandMaster(content);
    _expanding = future;
    try {
      final result = await future;
      return result ?? content;
    } finally {
      _expanding = null;
    }
  }

  /// 执行一次 master 展开（下载变体列表 → 过滤 → 重写 → 重建元数据/分片表）。
  Future<String?> _doExpandMaster(String content) async {
    final variantUrl = _extractFirstVariantUrl(content);
    if (variantUrl == null) {
      _log('master 展开：未找到变体 URL，保持原样');
      _expandedAt = DateTime.now();
      return null;
    }

    final gen = _playlistGen;
    try {
      final expanded = await _fetchAndRewriteM3u8(variantUrl);
      // 展开期间若已换源/换集，本次结果作废，否则会把上一个源的 media playlist
      // 写进缓存，导致新源播错内容。
      if (gen != _playlistGen) {
        _log('master 展开结果作废（期间已换源）: $variantUrl');
        return _playlistContent;
      }
      _expandedAt = DateTime.now();
      if (expanded == null || expanded.trim().isEmpty) {
        _log('master 展开失败（下载/重写为空），回退原 master: $variantUrl');
        return _expandedPlaylist;
      }
      _expandedPlaylist = expanded;
      _expandedIsVod = expanded.contains('#EXT-X-ENDLIST');
      _log('master 展开为 media（单级）成功: $variantUrl '
          '(vod=${_expandedIsVod}, ttl=${_expandedIsVod ? _kExpandedVodTtl.inSeconds : _kExpandedTtl.inSeconds}s)');

      // 🔴🔴 2026-10-15 点播「快进快退越往后越偏」根因修复点。
      //
      // 真机日志铁证（荣耀平板 V8 Pro，2026-10-15 11:34:32）：
      //     [AdFilterEngine] PTS 元数据已重建：1 段      ← 只有 1 条！
      //     [LocalM3u8Proxy] PTS skip: no-meta url=.../1066kb/hls/0An6C6Ko.ts
      //     （此后每一段都是 no-meta，上千次）
      // 即：PTS 归一化开关虽为 true，但 `_segMeta` 里只有 1 条键，与真实
      //     分片 URL 全部对不上 ⇒ `_deltaFor` 恒返回 0 ⇒ `_shiftPtsChecked`
      //     因 `deltaMs == 0` 原样透传 ⇒ **分片字节从未被平移过**。
      //     结果 mpv 的 time-pos 仍走「含广告的真实 PTS 轴」、duration 走
      //     「去广告 EXTINF 名义轴」，两轴速率不同 ⇒ 拖到 10:00 实际落在
      //     10:07 附近，且**偏差随位置单调增大** —— 与用户描述逐字吻合。
      //
      // 为什么上游 `AdFilterEngine` 建不出元数据：它在**绝对化之后、但仍是
      //   master 列表**的文本上调用 `rebuildSegMetaOn(resolved)`。而本站源是
      //   **多级 M3U8**（master → `1066kb/hls/index.m3u8` → `.ts`），master 里
      //   只有一行变体 URL，于是只登记出 1 条（正好就是那个子列表 URL），
      //   真正的 media playlist 是**在本函数内部**才下载展开的。
      //
      // 修法：master 展开成功后**立即**在 `expanded`（最终 media 列表）上
      //   重建元数据。这是全流程中唯一能拿到最终媒体列表的位置。
      //   注意 `_rebuildSegMeta` 依赖 `metaBaseUrl` 产出与 `?url=` 对齐的
      //   绝对键；`_fetchAndRewriteM3u8` 已把分片行改写为**代理绝对 URL**
      //   （`http://127.0.0.1:port/segment?url=...`），而代理侧查表用的是
      //   解出的**原始 CDN 绝对地址**，两者形态不同，故这里必须用
      //   `rebuildSegMetaFromProxyPlaylist` 按 `?url=` 参数解出原始地址做键。
      _rebuildSegMetaFromProxyPlaylist(expanded);
      // 🔴 预取分片表必须在**最终 media 列表**上收集。
      //    与上面 PTS 元数据同理：master 里只有一行变体 URL，在 master 上
      //    收集会得到 1 条（甚至是子列表 URL），`indexOf` 恒为 -1 ⇒ 预取
      //    静默失效。展开后的 `expanded` 才是分片行齐全的 media 列表。
      _collectSegmentUrls(expanded);
      return expanded;
    } catch (e) {
      _log('master 展开异常，回退原 master: $e');
      if (gen == _playlistGen) _expandedAt = DateTime.now();
      return _expandedPlaylist;
    }
  }

  /// 公开版 [isMasterPlaylistText]：供上游（`AdFilterEngine` 的 PTS 预探测）
  /// 判断「拿到的文本是 master 还是 media」，从而决定是否需要自行展开。
  static bool isMasterPlaylistText(String content) => _isMasterPlaylist(content);

  /// 公开版 [extractFirstVariantUrl]：取第一个变体（子 m3u8）的相对/绝对 URL。
  ///
  /// 🔴 上游拿到的是**原始 CDN 文本**（未经 `rewriteToLocalProxy`），因此返回的
  ///    是原始相对路径，调用方需配合 [resolveRelativeUrls] 或自行解析成绝对地址。
  static String? extractFirstVariantUrl(String content) =>
      _extractFirstVariantUrl(content);

  /// 下载一份播放列表文本（不做去广告、不改写、不加代理前缀）。
  ///
  /// 【为什么不复用 `_fetchAndRewriteM3u8`】那个方法有两个副作用正是探测要避免的：
  ///   ① 会把分片行改写成 `http://127.0.0.1:port/segment?url=...`，探测要的是
  ///      原始 CDN 地址，否则又得反解一遍；
  ///   ② 会跑去广告过滤，导致名义轴与真实源不一致，探测判据失真。
  ///
  /// 【失败返回 null】探测是**尽力而为**的校验，任何网络/解析异常都不能影响起播。
  ///
  /// 【为什么是 5s】探测整体预算 6s（见 `_probeSourcePtsDrift` 里的 Stopwatch），
  ///   而本方法是**串联在取样之前**的一步：`展开(≤5s) + 取样(≤6s)` 的最坏情况
  ///   是 11s，若再放宽就会把起播推过 15s 的 open 超时 —— 历史上正是这样让
  ///   某个源连画面都没出（见 `_fetchAndRewriteM3u8` 里 1401 分片展开 10s 的记录）。
  ///   真机实测本工程源展开耗时 1.1~1.3s，5s 有充足余量。
  ///   超时即放弃展开并退回 master，此时探测会明确报「样本不足」而非「可信」。
  static Future<String?> fetchPlaylistText(
    String url, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final client = http.Client();
    try {
      final reqHeaders = <String, String>{
        'User-Agent': headers['User-Agent'] ??
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36'
                ' (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
        'Accept': '*/*',
        'Range': '',
        ...headers,
      }..removeWhere((k, v) => k == 'Range' || v.isEmpty);
      // 🔴 2026-11-09：同样搬到下载器 Isolate（主 isolate 不做 TLS 握手）。
      final resp = await SegmentFetcher.instance.fetchResponse(url, reqHeaders);
      if (resp == null || resp.statusCode < 200 || resp.statusCode >= 300) {
        WindowsLogger.log('LocalM3u8Proxy',
            ' 播放列表拉取失败 status=${resp?.statusCode}: $url');
        return null;
      }
      final text = utf8.decode(resp.body, allowMalformed: true);
      return text.trim().isEmpty ? null : text;
    } catch (e) {
      WindowsLogger.log('LocalM3u8Proxy', ' 播放列表拉取异常: $e');
      return null;
    } finally {
      client.close();
    }
  }

  /// 判定是否为 master playlist。
  ///
  /// 双重条件：含 `#EXT-X-STREAM-INF` **且**不含 `#EXTINF`（master 描述各码率变体，
  /// 没有分片时长标签）。单看 `#EXT-X-STREAM-INF` 不足以判定，避免误展开。
  static bool _isMasterPlaylist(String content) {
    if (!content.contains('#EXT-X-STREAM-INF')) return false;
    for (final line in content.split('\n')) {
      if (line.trim().startsWith('#EXTINF')) return false;
    }
    return true;
  }

  /// 取第一个 `#EXT-X-STREAM-INF` 后紧跟的变体 URL 行（跳过注释与空行）。
  ///
  /// 注意：`setPlaylist` 传入的内容已由 `rewriteToLocalProxy` 重写过，故该变体 URL
  /// 通常是本地代理形式 `http://127.0.0.1:port/segment?url=<encoded cdn url>`；
  /// 也兼容仍是原始 CDN URL 的情况。
  static String? _extractFirstVariantUrl(String content) {
    final lines = content.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      if (!trimmed.startsWith('#EXT-X-STREAM-INF')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final next = lines[j].trim();
        if (next.isEmpty) continue;
        if (next.startsWith('#')) break; // 遇到下一个标签，说明本变体行缺失
        return next;
      }
      break;
    }
    return null;
  }

  /// 下载并重写一个 M3U8（去广告 → 解析相对路径 → 重写分片走本地代理）。
  ///
  /// 与 `_proxySegment` 的子 M3U8 分支保持同一套处理，确保展开出的 media playlist
  /// 与「libmdk 自己请求子 m3u8」时拿到的内容完全一致（含 `hseg` 重编号与 AES 解密参数）。
  Future<String?> _fetchAndRewriteM3u8(String rawUrl) async {
    // 变体 URL 可能是本地代理形式（/segment?url=），需解出真实 CDN 地址：
    // 一来下载要走 CDN，二来相对分片路径必须基于 CDN 地址解析。
    final targetUrl = _unwrapProxyUrl(rawUrl);
    final headers = _segmentRequestHeaders(targetUrl);
    // 播放列表必须取完整内容，不能带 Range（否则拿到 206 部分内容，时长计算错误）。
    headers.remove('Range');

    // 超时必须**远小于**播放器的 open 超时（`openTimeout`，默认 15s）：本方法是
    // libmdk 打开 playlist 时的**同步等待**调用，展开耗时会被原样加到起播耗时里。
    // 实测（2026-09-26 日志）：源1（944 分片）展开仅 1s，但源4（1401 分片）展开
    // 耗了 **10s**，叠加其后 initialize 共约 16s → 越过 15s 上限 → `播放失败`，
    // 该源连画面都没出。
    //
    // 🔴 2026-10-15：3s → 8s。
    //    真机实证（荣耀平板 17:56:07）：首次冷启动拉取变体列表超过 3s 硬超时
    //    ⇒ `master 展开异常：TimeoutException after 0:00:03.000000`
    //    ⇒ 回退原 master ⇒ exo 播放失败（4 次中 1 次，系统自动回退 mpv 后正常）。
    //    放宽到 8s 后仍有余量：8s 展开 + initialize 不至于稳超上层 15s 上限
    //    （见 mobile/player_screen.dart:1265），且超时仍回退原 master，
    //    行为不劣于引入展开之前。
    final sw = Stopwatch()..start();
    // 🔴 2026-11-09：变体下载搬到**常驻下载器 Isolate**。
    //   主 isolate 直连 HTTPS 会被 TLS 握手同步阻塞（弱机上数秒~数十秒），
    //   而 mpv 此刻正等着 playlist 响应 ⇒ 直接表现为「起播慢 30 秒」。
    // 🔴🔴 2026-11-14：**优先复用 AdFilterEngine 已下载的变体文本**。
    //   上游为了重建 PTS 元数据已经把变体列表下过一遍（1565 个片段），
    //   这里若再下一次就是纯浪费（125KB + 一个 RTT），而且串行压在
    //   播放器 open 之前 ⇒ 直接拖慢起播。
    //
    //   Windows 真机日志 2026-11-14（mpv 后端）：
    //     11:24:41  master 已展开用于元数据重建：1565 个片段   ← 第 1 次
    //     11:24:46  master 展开：下载 1606ms ... 125451 字节   ← 第 2 次（同一份）
    final cachedText = _takeVariantText(targetUrl);
    // 🔴🔴 2026-11-14：再查**详情页预载**缓存（跨会话，不被 setPlaylist 清）。
    //   详情页本来就要展开 master 拿首段 ⇒ 顺手把 125KB 变体列表文本存下来，
    //   播放时直接复用 ⇒ 代理展开 master 的下载耗时归零。
    //   Windows 真机日志 2026-11-14（VLC 后端）：
    //     20:39:22 open → 20:39:32 master 展开：下载 10343ms（干等 10 秒）
    final detailText = cachedText == null
        ? DetailPlaylistCache.instance.get(targetUrl)
        : null;
    final reusableText = cachedText ?? detailText;
    if (reusableText != null) {
      final cachedSource = cachedText != null ? '上游变体缓存' : '详情预载缓存';
      _log('master 展开：复用$cachedSource（${reusableText.length} 字节，0ms）');
      final filterSw0 = Stopwatch()..start();
      final filtered0 = _filterEnabled
          ? _filterM3u8(
              targetUrl,
              reusableText,
              cleanDiscontinuities: _discontinuityCleanup,
            )
          : reusableText;
      final filterMs0 = filterSw0.elapsedMilliseconds;
      final resolved0 = resolveRelativeUrls(filtered0, targetUrl);
      final rewritten0 = rewriteToLocalProxy(
        resolved0,
        baseUrl!,
        renumberSegments: _fvpRenumber,
      );
      _log('master 展开：复用 + 过滤 ${filterMs0}ms + 重写 '
          '${sw.elapsedMilliseconds - filterMs0}ms，${reusableText.length} 字节');
      return rewritten0;
    }
    final resp = await SegmentFetcher.instance.fetchResponse(
      targetUrl,
      headers,
    );
    final dlMs = sw.elapsedMilliseconds;
    if (resp == null || resp.statusCode < 200 || resp.statusCode >= 300) {
      _log('master 展开：拉取变体 $targetUrl 返回 ${resp?.statusCode}');
      return null;
    }

    final decoded = utf8.decode(resp.body, allowMalformed: true);
    final filterSw = Stopwatch()..start();
    final filtered = _filterEnabled
        ? _filterM3u8(
            targetUrl,
            decoded,
            cleanDiscontinuities: _discontinuityCleanup,
          )
        : decoded;
    final filterMs = filterSw.elapsedMilliseconds;
    final resolved = resolveRelativeUrls(filtered, targetUrl);
    final rewritten = rewriteToLocalProxy(
      resolved,
      baseUrl!,
      renumberSegments: _fvpRenumber,
    );
    // 分开记录「下载」「过滤」「重写」三段耗时：慢在网络还是慢在本地处理
    // （分片数越多处理越久），下次据此判断该收紧超时还是该优化重写。
    //
    // 🔴 2026-10-15：由「下载 + 处理」两段细化为三段。鸿蒙侧 hilog 实测
    //    `处理 410ms` 中 `M3u8AdFilter cost: 391ms` 占 95%，证明处理耗时的
    //    主体是**过滤**而非重写；不拆开就无法判断该优化哪一步。
    _log('master 展开：下载 ${dlMs}ms + 过滤 ${filterMs}ms + 重写 '
        '${sw.elapsedMilliseconds - dlMs - filterMs}ms，${resp.body.length} 字节');
    return rewritten;
  }

  /// 把本地代理形式的 URL 还原为真实 CDN URL。
  /// 兼容三种形态：`/s/<b64>.ts`（主）、`/s.ts?u=`、`/segment?url=`（旧）。
  String _unwrapProxyUrl(String url) {
    final base = baseUrl;
    if (base == null) return url;
    if (!url.startsWith(base)) return url;
    final inner = extractCdnUrlFromProxyUrl(url);
    return inner.isNotEmpty ? inner : url;
  }

  Future<void> _proxySegment(HttpRequest request, {bool isHead = false}) async {
    // 🔴 2026-12-03：优先从 `/s/<base64url>.ts` 路径解出 CDN 地址（主形态）；
    //   旧形态 `/segment?url=` 仍兼容。
    var urlParam = extractCdnUrlFromProxyUrl('${request.requestedUri}');
    if (urlParam.isEmpty) urlParam = request.uri.queryParameters['url'] ?? '';
    if (urlParam.isEmpty) {
      request.response
        ..statusCode = HttpStatus.badRequest
        ..write('Missing url')
        ..close();
      return;
    }

    final targetUrl = Uri.decodeComponent(urlParam);

    // 🔴🔴🔴 2026-11-21：记录「播放器已请求到第几个分片」⇒ VLC 缓存条右端。
    //   libvlc 没有「缓冲右端位置」API（bufferingProgress 只是本次缓冲动作的
    //   百分比，不是时间轴位置）⇒ 只能由代理侧按「已请求/已交付的最大分片
    //   下标」统计，见 [deliveredEndMs] 的口径说明。
    //   ⚠️ 必须放在**所有提前 return 之前**（预取缓存命中、AES 分支都会
    //      提前返回），故置于 urlParam 解码之后。
    {
      final segIdx = _segmentUrls.indexOf(targetUrl);
      if (segIdx >= 0) _noteSegmentReady(segIdx);
    }

    // 🔴 预取缓存命中：直接返回，不再回源（HEAD 请求不消费缓存，
    //    因为预取存的是 GET 整段语义，且 HEAD 常用于探测，回源更安全）。
    if (!isHead && _prefetchEnabled) {
      if (_servePrefetched(request, targetUrl)) {
        _statCacheHits++;
        return;
      }
    }

    // fvp 专属：若分片被标记为 AES-128 加密（由 rewriteToLocalProxy 注入
    // &decrypt=aes128&key=&iv=），代理侧取 key 并逐段做 AES-128-CBC 解密，
    // 把明文吐给 fvp，绕过 libmdk 对“经本地代理的 AES-128 HLS”解密卡死的缺陷。
    // 🔴 2026-12-03：解密参数改从**路径**取 `/s/<b64>/k/<keyB64>/<ivHex>.ts`
    //   （query 会毁掉 `av_match_ext` 的扩展名判据，见 `_proxyUrlWithPathParams`）。
    //   旧 query 形态保留兼容。
    String? pathKeyB64;
    String? pathIvHex;
    final kMatch =
        RegExp(r'^/s/[A-Za-z0-9_-]+(?:/h/[0-9]+)?/k/([A-Za-z0-9_-]+)/([0-9a-fA-F]+)\.ts$')
            .firstMatch(request.uri.path);
    if (kMatch != null) {
      pathKeyB64 = kMatch.group(1);
      pathIvHex = kMatch.group(2);
    }
    final decryptParam = request.uri.queryParameters['decrypt'] ??
        (pathKeyB64 != null ? 'aes128' : null);
    if (decryptParam == 'aes128') {
      final keyParam =
          request.uri.queryParameters['key'] ?? pathKeyB64;
      final ivParam = request.uri.queryParameters['iv'] ?? pathIvHex;
      if (keyParam == null || ivParam == null) {
        request.response
          ..statusCode = HttpStatus.badRequest
          ..write('Missing decrypt params')
          ..close();
        return;
      }
      await _proxyDecryptedSegment(
        request,
        isHead: isHead,
        targetUrl: targetUrl,
        // 路径里的 key 是 base64url，query 形态是 percent-encoding。
        keyUri: pathKeyB64 != null
            ? decodeBase64Url(keyParam)
            : Uri.decodeComponent(keyParam),
        iv: _hexToBytes(ivParam),
      );
      return;
    }

    // 透传调用方设置的所有请求头（含鉴权 token / Cookie / 自定义头），
    // 确保分片请求与播放列表请求使用一致的头部。否则部分 CDN 在分片阶段
    // 因缺头被拒，表现为“出一下声音后无画面、卡死”（首段常已被放行/缓存）。
    final headers = _segmentRequestHeaders(targetUrl);

        // 🔴🔴 2026-11-14：媒体分片**不再把 Range 透传给 CDN**。
        //
        //   【为什么】透传 Range 会让上游回 206（部分内容），而：
        //   ① 代理侧要做 PTS 平移必须拿到**整段**（平移依赖分片内所有 PES
        //      的连续性），部分内容无法正确平移；
        //   ② mpv 收到「206 + Content-Range」但响应体长度/范围与它预期不一致
        //      时会**丢弃并重试** ⇒ 同一分片被反复回源。
        //
        //   Windows 真机日志 2026-11-14（mpv 后端）：
        //     11:24:50 proxySegment request: .../4aW5VYp0.ts
        //     11:24:55 proxySegment request: .../4aW5VYp0.ts   ← 重试
        //     11:24:58 proxySegment request: .../4aW5VYp0.ts   ← 再重试
        //     11:24:59 proxySegment pts-shift: ... status=200    ← 才拿到
        //   同一段 620KB 被下载 3 遍，白白吃掉三倍带宽。
        //
        //   改法：代理侧一律**下整段**并缓存（见下），再按请求的 Range
        //   本地切片返回 —— 语义与 HTTP 允许的「忽略 Range 返回 200 完整」
        //   一致，播放器能正常处理，且后续同段请求直接命中缓存。
        //
        //   ⚠️ fvp 曾依赖「分片内 Range seek」，但 fvp 已于 2026-10-16
        //   从主工程彻底移除；tvLegacy 是独立工程、不受影响。

      try {
        final requestMethod = isHead ? 'HEAD' : 'GET';
        // 🔴 2026-11-09：回源改走**常驻下载器 Isolate**（主 isolate 不碰 TLS）。
        //   dart:io 的 TLS 握手在 isolate 线程上同步执行，弱机上单次 0.5~3 秒；
        //   起播定位会并发拉十几段 ⇒ 主 isolate 被占满 ⇒ UI 冻结 + ANR。
        // 🔴 2026-10-29：起播预热命中 ⇒ 用本地字节伪造响应顶替回源（省一次 RTT）。
        //   字节完全相同，下面的 PTS 归一化 / Range / 状态码逻辑一行不改。
        final primed = await _primedSegmentResponse(targetUrl);
        _log('proxySegment request: $targetUrl${primed != null ? ' (预热命中)' : ''}');

        http.StreamedResponse? streamed = primed;
        // 🔴🔴🔴 2026-12-03：伪装容器前缀剥离的**统一入口标记**。
        //
        //   【问题】本源 `play.ly166.com:65` 的分片扩展名是 `.png`、上游
        //   `content-type: image/png`，内容是「181 字节完整 PNG + 188 对齐的
        //   TS 栅格」。ffmpeg 的 hls demuxer **按内容探测**选 demuxer ⇒ 判成
        //   PNG ⇒ 用 png 解码器解 TS ⇒ `treating it as fatal error` ⇒ mpv 把
        //   position 直接写成 duration、`eof-reached` 置位。
        //   真机表现（Windows 2026-12-03）：`dur=95444038`（≈2^33/90000，
        //   MPEG-TS 33 位 PTS 回绕周期）⇒「总时长不对、无法快进」。
        //   同一源 vlc 后端正常（VLC 不做内容探测）。
        //
        //   【为什么在取回处就剥，而不是在出口】剥完的字节才是「可缓存、
        //   可平移、可校验」的纯 TS：预取缓存、PTS 归一化、Content-Length
        //   自校验全都基于它。若在出口才剥，缓存里存的仍是带 PNG 头的字节，
        //   各处判定都会偏（鸿蒙侧 2026-12-01 已踩过）。
        // 📊 调试统计：回源耗时与字节数（仅统计非预热命中的回源）。
        final _sw = Stopwatch()..start();
        var _didOriginFetch = false;
        /// 本次分片是否**真的剥掉了伪装容器前缀**（PNG/JPEG 头 + TS 负载）。
        /// 只有为 true 时才改写下游 `content-type`，见下方响应头处的说明。
        var _didStripDisguise = false;
        if (streamed == null) {
          // 🔴🔴 2026-11-14：该段**正在被预取下载** ⇒ 等它下完并复用同一份字节。
          //   否则播放器会另起一次下载：既重复消耗带宽（CDN 单连接本就只有
          //   164~240 KB/s），又多等一个 RTT —— 两者叠加就是「VLC 无缓冲」。
          final inflight = _prefetchInflight[targetUrl];
          if (inflight != null) {
            try {
              final body = await inflight.timeout(const Duration(seconds: 20));
              if (body != null) {
                _log('Prefetch: 复用预取在途下载 ${body.length} bytes $targetUrl');
                streamed = http.StreamedResponse(
                  Stream<List<int>>.value(body),
                  200,
                  headers: const {'content-type': 'video/mp2t'},
                );
              }
            } catch (e) {
              _log('Prefetch: 等待在途预取失败（改为自行回源） $targetUrl: $e');
            }
          }
        }
        if (streamed == null) {
          // 🔴 2026-11-09：**流式**回源（边下边转发）——整段缓冲会让播放器
          //   干等一整段（3 秒/段），画面出现方块感。
          // 🔴 2026-11-09：整段字节（**不跨 isolate 流式**）。
          //   跨 isolate 分块流式实测会导致分片字节被截断 ⇒ mpv 报
          //   `mpegts: Packet corrupt` ⇒ 画面方块/花屏（官方版 0 条该告警）。
          final fetched = await SegmentFetcher.instance.fetchResponseParallel(
            targetUrl,
            headers,
            method: requestMethod,
            // 🔴🔴 2026-11-14：**播放器正在等这一段** ⇒ 插队优先。
            //   下载器只有 4 条连接，预取/预热与播放器共用。若不给优先，
            //   预取压满队列后播放器每段要等十几秒 ⇒ 缓冲恒为 0（VLC 实测）。
            priority: true,
            // 🔴🔴🔴 2026-11-21：**并行分块下载**（3 块）。
            //   真机日志：mpv 快退后目标段 2.78MB 单连接回源耗时 5 秒（画面
            //   全停），而同机 4 连接并发预取聚合 750KB/s、单连接仅约
            //   190~250KB/s ⇒ 瓶颈在**单连接带宽** ⇒ 用 3 条连接并行拉
            //   同一段可把等待压到约 1/3。源站不支持 Range 时自动退回
            //   单请求（见 SegmentFetcher.fetchResponseParallel 注释）。
            parts: 3,
          );
          _didOriginFetch = fetched != null;
          // 🔴🔴🔴 2026-12-03：回源字节**就地剥掉伪装容器前缀**（PNG/JPEG 头
          //   + TS 负载）。见上方 `streamed` 声明处的完整说明。
          //   只对**媒体分片**生效：`fetched.body` 此处一定是分片字节（m3u8
          //   走的是另一条 `fetchResponse` 分支），故可无条件尝试剥离；
          //   非伪装内容 `stripDisguisedContainerPrefix` 原样返回，零副作用。
          final originBody = fetched == null
              ? null
              : stripDisguisedContainerPrefix(fetched.body);
          if (fetched != null &&
              originBody!.length != fetched.body.length) {
            _didStripDisguise = true;
            _log('Proxy: 剥掉伪装容器前缀 ${fetched.body.length} → '
                '${originBody.length} bytes（PNG/JPEG 头 + TS 负载） $targetUrl');
          }
          streamed = fetched == null
              ? null
              : http.StreamedResponse(
                  Stream<List<int>>.value(originBody!),
                  fetched.statusCode,
                  headers: fetched.headers,
                );
        }        if (streamed == null) {
          // 🔴 2026-11-10：失败时记录目标 URL 与耗时（原先只有一句
          // "Segment fetch failed"，无法判断是哪一段、卡了多久）。
          _log('proxySegment 回源失败 target=$targetUrl '
              'elapsed=${_sw.elapsedMilliseconds}ms');
          request.response
            ..statusCode = HttpStatus.badGateway
            ..write('Segment fetch failed')
            ..close();
          return;
        }
        if (_didOriginFetch) {
          _sw.stop();
          _statOriginFetched++;
          _statDownloadMs += _sw.elapsedMilliseconds;
          // 流式响应的字节数走 content-length（分片长度固定且已知）。
          final len = int.tryParse(
              streamed.headers['content-length'] ?? '') ?? 0;
          _statDownloadBytes += len;
        }

        final out = request.response;
        out.statusCode = streamed.statusCode;

        final contentType = streamed.headers['content-type'];
        if (contentType != null && contentType.isNotEmpty) {
          out.headers.contentType = _parseContentType(contentType);
        }
        final acceptRanges = streamed.headers['accept-ranges'];
        if (acceptRanges != null && acceptRanges.isNotEmpty) {
          out.headers.add('Accept-Ranges', acceptRanges);
        }
        final contentRange = streamed.headers['content-range'];
        if (contentRange != null && contentRange.isNotEmpty) {
          out.headers.add('Content-Range', contentRange);
        }
        out.headers.add('Access-Control-Allow-Origin', '*');
        out.headers.add('Cache-Control', 'no-cache, no-store, must-revalidate');

        if (isHead) {
          await out.close();
          return;
        }

        // 仅按 content-type 判定 M3U8（可靠且无需缓冲整段）：是则缓冲后重写分片地址，
        // 否则（裸流/媒体分片）流式转发，避免整段缓冲导致内存暴涨或卡死。
        final isM3u8 = _isM3u8ContentType(contentType);
        // 🔴🔴🔴 2026-12-03：伪装分片的 `content-type` 必须**改写**成 video/mp2t。
        //
        //   本源上游对 `.png` 伪装分片返回 `image/png`（实测）。虽然 ffmpeg 的
        //   hls demuxer 主要靠**内容探测**选 demuxer（这也是必须先剥字节的原因），
        //   但 `Content-Type` 在部分路径仍参与判断，且 exo / vlc 的嗅探会拿它
        //   做候选排序。剥完前缀后字节已是纯 TS，头却没改 ⇒ 头体不一致，
        //   属于自己制造的新隐患。故**仅对真正剥过的分片**改写。
        //   ⚠️ 判据必须是「本次确实剥了」，不能用「非 mp2t 就改」——
        //   后者会把 fmp4（`video/mp4`）等合法源一并误改成 mp2t。
        if (!isM3u8 && _didStripDisguise) {
          out.headers.contentType = ContentType('video', 'mp2t');
        }
        if (streamed.statusCode >= 200 &&
            streamed.statusCode < 300 &&
            isM3u8) {
          final bytes = await streamed.stream.toBytes();
          final decoded = utf8.decode(bytes, allowMalformed: true);
          _log(
            'proxySegment sub-m3u8 raw: $targetUrl\n${_summarizeContent(decoded)}',
          );
          final filtered = _filterEnabled
              ? _filterM3u8(
                  targetUrl,
                  decoded,
                  cleanDiscontinuities: _discontinuityCleanup,
                )
              : decoded;
          final resolved = resolveRelativeUrls(filtered, targetUrl);
          final rewritten = rewriteToLocalProxy(
            resolved,
            baseUrl!,
            renumberSegments: _fvpRenumber,
          );
          out.headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl');
          final encoded = utf8.encode(rewritten);
          out.headers.set('Content-Length', encoded.length.toString());
          out.add(encoded);
          _log(
            'proxySegment sub-m3u8 rewritten: $targetUrl\n${_summarizeContent(rewritten)}',
          );
        } else if (streamed.statusCode >= 200 && streamed.statusCode < 300) {
          // 非 M3U8：裸流/媒体分片。
          //
          // 🔴 两条路径，按是否开启 PTS 归一化选择：
          //   · 关闭（默认，主工程历史行为）：**流式转发**，不整段缓冲。
          //     这是刻意的——注释见下，整段缓冲对长分片/大码率源有内存风险。
          //   · 开启：必须先**整段缓冲**才能改写 PTS（PTS 平移依赖分片内所有
          //     PES 的连续性，边流边改会切断这个前提）。
          //   故把缓冲代价限制在「用户确实需要修偏移」的场景内。
          // 🔴 探测模式同样需要整段缓冲 —— 它的目的就是「拿到完整分片去解析
          //   首帧 PES PTS」，流式转发根本读不到。代价与真平移相同，但换来的是
          //   「源 PTS 是否可信」这个判断依据。上层只在「没裁掉广告」时启用，
          //   属于该场景下唯一能发现源轴错乱的手段。
          if ((_ptsNormalize || _ptsProbeOnly) && _segMeta.isNotEmpty) {
            // 🔴🔴 2026-10-16 修复「跳过广告位置卡死 / 有声音没画面」：
            //
            // 【根因】原实现无条件走「整段缓冲 → 算 delta → 改写 PTS」：
            //     final buffered = await streamed.stream.toBytes();
            //     final delta = await _deltaFor(targetUrl, buffered);
            // 但 `_deltaFor` 内部要 `firstPesPtsMs(data, videoOnly: true)`，
            // 对**读不出视频 PES 起始码**的源（某些 CDN 分片封装/加密/切片
            // 方式导致 TS 包探测失败），该函数恒返回 null ⇒ delta 恒为 0 ⇒
            // `_shiftPtsChecked(plain, 0)` 在首行 `if (deltaMs == 0) return plain;`
            // 直接返回原字节。
            //
            // 实测（**真机与模拟器完全一致**）：
            //   · 真机 BA001：`no-pts` 531 + `no-meta` 1 = 532 次 delta 全 0，
            //     `pts-shift` 的 `len=N->N` **532/532 字节数完全相同**
            //   · 模拟器：`no-pts` 349 + `no-meta` 1 = 350 次，**350/350 相同**
            //   · 两者「PTS 平移自校验失败」均为 0 次（根本没走到改写）
            // 即：**真机也在为这套改写付全额代价（整段缓冲 + 主 isolate 往返），
            // 只是它单分片快、追得上播放，才没暴露成卡死。**
            //
            // 【为何表现为卡死】该路径全程在主 isolate 上串行执行，分片
            // 150~480KB 一个接一个，中间没有让出。模拟器（x86_64 翻译层）单分片
            // 耗费 100~800ms，处理速度追不上播放 ⇒ 主 isolate 长期无空闲 ⇒
            // Flutter 无法提交渲染帧 ⇒ 画面停住；而音频走 native mpv 独立线程，
            // 不受影响 ⇒ **「有声音、没画面」**。
            // ⇒ 这是真实的性能边界，不是模拟器专属缺陷；换一台更弱的盒子
            //   （或更大码率的源）真机同样会卡。
            //
            // 【修法】源级短路：同一源的分片封装方式一致，PTS 可读与否是
            //   **源级别的属性**，不是逐分片属性。故一旦确认「本源 PTS 不可读」，
            //   后续所有分片直接走流式转发，不再逐个付缓冲代价。
            //   判定发生在 `_deltaFor` 的 `no-pts` 分支（连续失败计数）。
            if (_ptsReadable == false) {
              final len2 = streamed.contentLength;
              if (len2 != null) out.headers.set('Content-Length', len2.toString());
              _logThrottled(
                'proxySegment stream (本源 PTS 不可读，跳过缓冲改写): $targetUrl',
              );
              await out.addStream(streamed.stream);
              await out.close();
              _schedulePrefetch(targetUrl);
              return;
            }
            final buffered = await streamed.stream.toBytes();
            final delta = await _deltaFor(targetUrl, buffered);
            // 🔴 记下本分片的 delta，供 `_servePrefetched` 出口施加同样的平移。
            //    预取缓存存的是**原始字节**，若出口不补平移，命中缓存的分片
            //    会与直连分片 PTS 轴不一致 —— 表现为「预取命中后进度条跳变」。
            //    且 `_deltaFor` 会走网络探测，出口是同步路径不能再调，故必须缓存 delta。
            _prefetchDelta[targetUrl] = delta;
            // 🔴🔴 2026-11-14：把这一段**存进预取缓存**。
            //   此前只有「连续预取」那条路径会写缓存，播放器**实际请求**到的
            //   分片用完即弃 ⇒ mpv 因 206 语义不符而重试时，每次都要重新回源
            //   （Windows 真机日志：同一段 620KB 被下载 3 遍）。
            //   写进缓存后，后续同段请求（含 Range）直接命中本地字节，
            //   既省带宽也省一次 RTT。
            if (_prefetchEnabled) {
              _storePrefetched(targetUrl, Uint8List.fromList(buffered));
            }
            final shifted = _shiftPtsChecked(buffered, delta);
            // 🔴🔴 2026-11-14：**本地按请求的 Range 切片**返回。
            //   代理不再把 Range 透传给 CDN（见上方说明），此处补齐 206 语义，
            //   让播放器（mpv/exo）拿到与它请求一致的长度与 Content-Range，
            //   避免「收到 200 整段却按 206 解析」导致的重试。
            final reqRange = request.headers.value('range');
            if (reqRange != null && reqRange.isNotEmpty) {
              final parsed = _parseRange(reqRange, shifted.length);
              if (parsed != null) {
                final (rs, re) = parsed;
                out.statusCode = HttpStatus.partialContent;
                out.headers
                  ..set('Content-Length', (re - rs + 1).toString())
                  ..set('Content-Range', 'bytes $rs-$re/${shifted.length}')
                  ..set('Accept-Ranges', 'bytes');
                out.add(shifted.sublist(rs, re + 1));
                _logThrottled(
                  'proxySegment pts-shift(range): $targetUrl '
                  'bytes=$rs-$re/${shifted.length}',
                );
                _schedulePrefetch(targetUrl);
                await out.close();
                return;
              }
            }
            out.headers.set('Content-Length', shifted.length.toString());
            out.add(shifted);
            _logThrottled(
              'proxySegment pts-shift: $targetUrl status=${streamed.statusCode} '
              'len=${buffered.length}->${shifted.length}',
            );
            // 拿到当前分片后，预取其后的 N 个（串行队列，见 _schedulePrefetch）。
            _schedulePrefetch(targetUrl);
            await out.close();
            return;
          }
          // 🔴🔴 2026-11-14：流式转发分支同样**本地切片**。
          //   代理不再把 Range 透传给 CDN ⇒ 这里拿到的是整段；
          //   若播放器带了 Range（mpv/exo 会），按它请求的区间切出来，
          //   保持 206 语义一致，避免播放器因长度不符而重试。
          final reqRange2 = request.headers.value('range');
          final fullLen2 = streamed.contentLength;
          if (reqRange2 != null && reqRange2.isNotEmpty && fullLen2 != null) {
            final parsed2 = _parseRange(reqRange2, fullLen2);
            if (parsed2 != null) {
              final (rs2, re2) = parsed2;
              out.statusCode = HttpStatus.partialContent;
              out.headers
                ..set('Content-Length', (re2 - rs2 + 1).toString())
                ..set('Content-Range', 'bytes $rs2-$re2/$fullLen2')
                ..set('Accept-Ranges', 'bytes');
              // 流式无法随机访问，只能整段读入后切片（分片通常几百 KB）。
              final all = await streamed.stream.toBytes();
              out.add(all.sublist(rs2, re2 + 1));
              await out.close();
              _schedulePrefetch(targetUrl);
              return;
            }
          }
          final len = streamed.contentLength;
          if (len != null) out.headers.set('Content-Length', len.toString());
          _log('proxySegment stream: $targetUrl status=${streamed.statusCode}');
          await out.addStream(streamed.stream);
          await out.close();
          // 流式转发分支同样要触发预取：PTS 归一化默认关闭，若只在上一个
          // 分支调度，则默认配置下预取永远不会启动。
          _schedulePrefetch(targetUrl);
          return;
        } else {
          // 非 2xx：仍尽量转发错误体摘要，便于排查 404/403。
          final preview = await streamed.stream
              .transform(utf8.decoder)
              .take(200)
              .join();
          _log(
            'proxySegment error response: $targetUrl status=${streamed.statusCode} '
            'bodyPreview=$preview',
          );
          out.headers.set('Content-Length', preview.length.toString());
          out.add(utf8.encode(preview));
        }
        await out.close();
    } catch (e, stack) {
      if (!_closing) {
        _log('LocalM3u8Proxy proxySegment error: $e');
        _log('$stack');
      }
      try {
        request.response
          ..statusCode = HttpStatus.badGateway
          ..write('Proxy error')
          ..close();
      } catch (_) {}
    }
  }

  // ===== fvp 专属：代理侧 AES-128-CBC 解密 =====

  /// 构造分片请求头（与播放列表请求一致，含 Referer/Origin/User-Agent 等）。
  Map<String, String> _segmentRequestHeaders(String targetUrl) {
    final targetUri = Uri.parse(targetUrl);
    final headers = Map<String, String>.from(_baseHeaders);
    headers['User-Agent'] = _baseHeaders['User-Agent'] ??
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36'
            ' (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36';
    headers['Accept'] = '*/*';
    headers['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8';
    headers['Connection'] = 'keep-alive';
    var referer = _baseHeaders['Referer'] ?? _baseHeaders['referer'];
    var origin = _baseHeaders['Origin'] ?? _baseHeaders['origin'];
    if (referer == null || referer.isEmpty) {
      referer = '${targetUri.scheme}://${targetUri.host}/';
      origin = '${targetUri.scheme}://${targetUri.host}';
    }
    headers['Referer'] = referer;
    if (origin != null && origin.isNotEmpty) {
      headers['Origin'] = origin;
    }
    return headers;
  }

  /// 取/缓存 AES-128 key（按 key URI 缓存，避免每段重复拉取）。
  Future<Uint8List> _getAesKey(http.Client client, String keyUri) async {
    final cached = _aesKeyCache[keyUri];
    if (cached != null) return cached;
    final uri = Uri.parse(keyUri);
    final req = http.Request('GET', uri);
    req.headers.addAll(_segmentRequestHeaders(keyUri));
    final resp = await client.send(req).timeout(const Duration(seconds: 30));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('AES key HTTP ${resp.statusCode}');
    }
    final bytes = await resp.stream.toBytes();
    _aesKeyCache[keyUri] = bytes;
    return bytes;
  }

  /// fvp 专属：代理侧对单个 AES-128 加密分片做 CBC 解密后吐明文。
  ///
  /// 逻辑与 plan/aes_verify.py 离线验证逐字节对齐（地面真值 cryptography）：
  /// - 支持 fvp 的非块对齐 Range：向前取一块密文作 IV 源，解密后按请求区间切片；
  /// - 仅当 Range 覆盖段尾（最后一块）时做 PKCS7 去填充，恢复原始明文。
  Future<void> _proxyDecryptedSegment(
    HttpRequest request, {
    required bool isHead,
    required String targetUrl,
    required String keyUri,
    required Uint8List iv,
  }) async {
    final out = request.response;
    final client = _client ?? http.Client();

    late final Uint8List key;
    try {
      key = await _getAesKey(client, keyUri);
    } catch (e) {
      _log('AES key fetch failed: $keyUri -> $e');
      out
        ..statusCode = HttpStatus.badGateway
        ..write('Key fetch failed')
        ..close();
      return;
    }
    if (key.length != 16) {
      _log('AES key length invalid: ${key.length} (expect 16)');
      out
        ..statusCode = HttpStatus.badGateway
        ..write('Key length invalid')
        ..close();
      return;
    }

    // 解析 fvp 的 Range（bytes=START-END / START- / -SUFFIX）。
    final range = request.headers.value('range');
    final bool hasRange;
    int start;
    int end;
    if (range != null && range.startsWith('bytes=')) {
      hasRange = true;
      final parts = range.substring(6).split('-');
      if (parts.length == 2 && parts[1].isNotEmpty) {
        start = int.parse(parts[0]);
        end = int.parse(parts[1]);
      } else if (parts.length == 2) {
        start = int.parse(parts[0]); // bytes=START- ：末尾占位
        end = -1;
      } else {
        start = -int.parse(parts[0]); // bytes=-SUFFIX ：末尾 N 字节
        end = -1;
      }
    } else {
      hasRange = false;
      start = 0;
      end = -1;
    }

    // 🔴 2026-10-29：起播预热命中 ⇒ 直接用本地密文，省掉一次回源往返。
    //   解密 / PTS 平移 / Range 切片 / 状态码逻辑**一行不改**（字节完全相同）。
    //
    //   【为什么这一步是关键】旧预取是「回源 CDN、存密文」，而解密分支
    //   **从不查询预取缓存** ⇒ 加密源上预取整源静默失效。真机日志
    //   （小米 12S Pro 2026-10-29 21:31）「收集分片 621 个」之后
    //   一条「命中并缓存」都没有，就是这么来的。
    final primed = await _awaitPrimedSegment(targetUrl);
    late final Uint8List cipher;
    if (primed != null) {
      _log('Prime: 解密分支命中预热密文 ${primed.length} bytes $targetUrl');
      // 📊 调试统计（2026-12-04）：解密分支命中预热密文 ⇒ 计入「预取命中」。
      _statCacheHits++;
      if (isHead) {
        // HEAD 仅回头部，不解密；长度取 Content-Length。
        final headTotal = primed.length;
        out
          ..statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok
          ..headers.contentType = ContentType('video', 'mp2t')
          ..headers.add('Access-Control-Allow-Origin', '*')
          ..headers.add('Cache-Control', 'no-cache, no-store, must-revalidate');
        if (hasRange && headTotal > 0) {
          final s = start < 0 ? (headTotal + start).clamp(0, headTotal - 1) : start;
          final e = (end < 0 || end > headTotal - 1) ? headTotal - 1 : end;
          out.headers.set('Content-Range', 'bytes $s-$e/$headTotal');
          out.headers.add('Accept-Ranges', 'bytes');
          out.headers.set('Content-Length', (e - s + 1).toString());
        } else if (headTotal > 0) {
          out.headers.set('Content-Length', headTotal.toString());
        }
        await out.close();
        return;
      }
      cipher = primed;
    } else {
      // 🔴 2026-11-09：回源改走常驻下载器 Isolate（同上，主 isolate 不碰 TLS）。
      // 🔴🔴🔴 2026-11-21：**并行分块下载 + 插队优先**。
      //   ① 此前这条解密分支的回源**没有传 priority** ⇒ 落在下载器的低优先级
      //      队列 ⇒ 预取压满队列时，**播放器正在等的那一段**要排在队尾 ⇒
      //      快进/快退后画面长时间停住（真机：快退后卡 5 秒）。
      //   ② 单连接带宽约 190~250KB/s（实测 4 连接聚合约 750KB/s）⇒ 分块并行
      //      可把单段等待压到约 1/3（见 SegmentFetcher.fetchResponseParallel）。
      final _swFetch = Stopwatch()..start();
      final fetched = isHead
          ? await SegmentFetcher.instance.fetchResponse(
              targetUrl,
              _segmentRequestHeaders(targetUrl),
              method: 'HEAD',
              priority: true,
            )
          : await SegmentFetcher.instance.fetchResponseParallel(
              targetUrl,
              _segmentRequestHeaders(targetUrl),
              method: 'GET',
              priority: true,
              parts: 3,
            );
      _swFetch.stop();
      // 🔴 2026-11-21：**回源耗时打点**（快进/快退卡顿的关键数据）。
      //   用于判定「快进卡顿」到底是网络带宽、还是队列排队、还是加密处理。
      if (fetched != null) {
        _log('proxySegment 回源: ${_swFetch.elapsedMilliseconds}ms '
            'bytes=${fetched.body.length} $targetUrl');
        // 📊 调试统计（2026-12-04）：**AES 代理解密分支**的回源此前完全没计数
        //   ⇒ 加密源在浮层上只显示「分片请求」，回源/字节/速率全是 0。
        _statOriginFetched++;
        _statDownloadBytes += fetched.body.length;
        _statDownloadMs += _swFetch.elapsedMilliseconds;
      }
      final streamed = fetched == null
          ? null
          : http.StreamedResponse(
              Stream<List<int>>.value(fetched.body),
              fetched.statusCode,
              headers: fetched.headers,
            );
      if (streamed == null ||
          streamed.statusCode < 200 ||
          streamed.statusCode >= 300) {
        out
          ..statusCode = HttpStatus.badGateway
          ..write('Segment fetch failed ${streamed?.statusCode}')
          ..close();
        return;
      }

      if (isHead) {
        // HEAD 仅回头部，不解密；长度取 Content-Length（可能缺失）。
        final total = streamed.contentLength ?? 0;
        out
          ..statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok
          ..headers.contentType = ContentType('video', 'mp2t')
          ..headers.add('Access-Control-Allow-Origin', '*')
          ..headers.add('Cache-Control', 'no-cache, no-store, must-revalidate');
        if (hasRange && total > 0) {
          final s = start < 0 ? (total + start).clamp(0, total - 1) : start;
          final e = (end < 0 || end > total - 1) ? total - 1 : end;
          out.headers.set('Content-Range', 'bytes $s-$e/$total');
          out.headers.add('Accept-Ranges', 'bytes');
          out.headers.set('Content-Length', (e - s + 1).toString());
        } else if (total > 0) {
          out.headers.set('Content-Length', total.toString());
        }
        await out.close();
        return;
      }

      // GET：读完整密文（块对齐，长度即明文长度），本地切片/解密。
      cipher = await streamed.stream.toBytes();
    }
    final total = cipher.length;
    if (start < 0) start = (total + start).clamp(0, total - 1);
    if (end < 0 || end > total - 1) end = total - 1;

    const bs = 16;
    // 块对齐：fetchStart 回退一块作为 IV 源；fetchEnd 推进到块边界保证最后一块完整。
    var fetchStart = (start ~/ bs) * bs;
    if (fetchStart > 0) fetchStart -= bs;
    if (fetchStart < 0) fetchStart = 0;
    var fetchEnd = ((end ~/ bs) + 1) * bs - 1;
    if (fetchEnd > total - 1) fetchEnd = total - 1;

    final cipherBlock = cipher.sublist(fetchStart, fetchEnd + 1);
    final firstProcessedOffset = (fetchStart == 0) ? 0 : bs;
    final ivFirst = (fetchStart == 0) ? iv : cipherBlock.sublist(0, bs);

    // 🔴🔴🔴 2026-11-21：AES-CBC 解密**搬到后台 isolate**。
    //
    //   原来这段纯 Dart 的 16 字节逐块解密跑在**主 isolate** 上：
    //   1.7MB 分片要 1~2 秒 ⇒ 解密期间 UI 事件循环停摆 ⇒ 切换播放器时
    //   界面「短暂卡死」（真机日志 2026-11-21：主 isolate 心跳停了 14 秒）。
    //   现在交给 `AesDecryptWorker` 的常驻后台 isolate ⇒ 主 isolate 不再被占用。
    //   解密结果与原来**逐字节一致**（同一套 pointycastle 代码、同样的块对齐规则）。
    final plain = await AesDecryptWorker.instance.decryptCbc(
      key: key,
      iv: ivFirst,
      cipherBlock: cipherBlock,
      firstProcessedOffset: firstProcessedOffset,
    );

    // ⚠️ 2026-12-03：**AES 路径刻意不做「伪装容器前缀剥离」**，理由有二，
    //   后人勿当成遗漏去「顺手补上」：
    //     ① 剥离会让明文变短，而播放器的 Range 是按 HEAD 阶段声明的
    //        `Content-Length` 算出来的；HEAD 时尚未下载+解密，无法预知
    //        剥离后的长度 ⇒ `pStart/pEnd` 必然与播放器预期错位，
    //        表现为 `Stream ends prematurely`（鸿蒙 2026-09-26 踩过的同款坑）。
    //     ② 本轮的真实故障源 `play.ly166.com:65` **不走 AES 分支**
    //        （Windows 日志证据：只有 `proxySegment pts-shift`，零条
    //        `proxyDecryptedSegment`），它只靠 `.png` 扩展名伪装。
    //   ⇒ 剥离统一放在**分片取回处**（`proxySegment` 回源分支 / 预热 / 预取），
    //     那里拿到的是整段、无 Range 语义，是唯一安全的位置。
    final strippedPlain = plain;

    // 请求区间映射到 plain 下标。
    var pStart = start - fetchStart - firstProcessedOffset;
    var pEnd = end - fetchStart - firstProcessedOffset;
    if (pStart < 0) pStart = 0;
    if (pEnd >= strippedPlain.length) pEnd = strippedPlain.length - 1;

    // 仅当覆盖段尾（最后一块）时做 PKCS7 去填充。记下填充长度，后面要把
    // Content-Range 的总长换算成**明文**总长（见下方注释）。
    int? removedPad;
    if ((!hasRange || end >= total - 1) && strippedPlain.isNotEmpty) {
      final pad = strippedPlain[strippedPlain.length - 1];
      if (pad >= 1 && pad <= bs) {
        final unpaddedLen = strippedPlain.length - pad;
        if (pEnd >= unpaddedLen) pEnd = unpaddedLen - 1;
        removedPad = pad;
      }
    }

    // 🔴🔴 PTS 归一化必须作用在**整段明文**上，不能只改请求到的区间。
    //
    // 理由：PTS 平移依赖「分片内所有 PES 连续性」这一前提，且 delta 是按段
    //   首帧 PTS 算出来的——若只对 Range 切出的片段改字节，等于用整段的基准
    //   去改局部，且切片边界会把 PES 头截断，结果是静默损坏（长度不变、无报错）。
    // 故：先对 plain 整段平移，再按原区间切片。平移长度不变，故下面的
    //   pStart/pEnd/bodyStartAbs/bodyEndAbs 全部仍然成立，无需调整坐标。
    //
    // 🔴🔴🔴 2026-12-03：delta 与平移都基于**已剥离**的 `strippedPlain`
    //   （PNG 头会把栅格起点推后，带着头算首帧 PTS 会偏）。
    final shiftedPlain = _ptsNormalize
        ? _shiftPtsChecked(
            strippedPlain, await _deltaFor(targetUrl, strippedPlain))
        : strippedPlain;

    final body = shiftedPlain.sublist(pStart, pEnd + 1);

    // ⚠️ 这两个头必须用**同一套坐标**，否则 ffmpeg 会在读到分片末尾时报
    // `Stream ends prematurely at X, should be Y`（X=实际读到字节、Y=声明的
    // filesize）并返回 EOF；实测该源每个加密分片都触发一次（2026-09-26 日志
    // 93 次，而走普通透传的未加密源为 0 次），且 ffmpeg 可能因此反复重开同一分片。
    //
    // 此前 Content-Range 写的是 `bytes $start-$end/$total`（**密文**坐标），而
    // Content-Length 写的是 body.length（**去填充后的明文**长度）：两者相差
    // PKCS7 填充字节数（实测 8 字节，例：声明 497456 / 实收 497448），且
    // ffmpeg 会优先采用 Content-Range 的 total 作为 filesize，于是必然报错。
    //
    // AES-CBC 不改变字节位置、PKCS7 填充只在末尾，所以区间起止用绝对偏移即可；
    // 只有**总长**需要减掉填充。
    final plainTotal = removedPad != null ? total - removedPad : total;
    final bodyStartAbs = fetchStart + firstProcessedOffset + pStart;
    final bodyEndAbs = fetchStart + firstProcessedOffset + pEnd;

    out.statusCode = hasRange ? HttpStatus.partialContent : HttpStatus.ok;
    out.headers.contentType = ContentType('video', 'mp2t');
    out.headers.add('Access-Control-Allow-Origin', '*');
    out.headers.add('Cache-Control', 'no-cache, no-store, must-revalidate');
    if (hasRange) {
      out.headers.set(
          'Content-Range', 'bytes $bodyStartAbs-$bodyEndAbs/$plainTotal');
      out.headers.add('Accept-Ranges', 'bytes');
    }
    out.headers.set('Content-Length', body.length.toString());
    out.add(body);
    await out.close();
    _log('proxyDecryptedSegment: $targetUrl -> '
        'decrypted bytes=${body.length} range=$hasRange '
        'plainTotal=$plainTotal pad=${removedPad ?? 0}');
  }

  static bool _isM3u8ContentType(String? contentType) {
    if (contentType == null) return false;
    final ct = contentType.toLowerCase();
    return ct.contains('mpegurl') ||
        ct.contains('m3u8') ||
        ct.contains('application/vnd.apple.mpegurl') ||
        ct.contains('audio/x-mpegurl');
  }

  /// 判定目标地址是否为 HLS 播放列表（而非媒体分片）。
  ///

  /// 将 M3U8 内容中的相对 URL 根据 [baseUrl] 解析为绝对 URL。
  static String resolveRelativeUrls(String content, String baseUrl) {
    final baseUri = Uri.parse(baseUrl);
    final lines = content.split('\n');
    final result = <String>[];

    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final trimmed = raw.trim();

      if (trimmed.isNotEmpty &&
          !trimmed.startsWith('#') &&
          !trimmed.startsWith('data:') &&
          !trimmed.startsWith('http://') &&
          !trimmed.startsWith('https://')) {
        result.add(baseUri.resolve(trimmed).toString());
        continue;
      }

      // 处理 URI="..." 标签
      if (_hasUriAttribute(trimmed)) {
        result.add(_resolveUriLine(baseUrl, raw));
        if (trimmed.startsWith('#EXT-X-STREAM-INF') && i + 1 < lines.length) {
          final nextRaw = lines[i + 1];
          final nextTrimmed = nextRaw.trim();
          if (nextTrimmed.isNotEmpty &&
              !nextTrimmed.startsWith('#') &&
              !nextTrimmed.startsWith('data:') &&
              !nextTrimmed.startsWith('http://') &&
              !nextTrimmed.startsWith('https://')) {
            result.add(baseUri.resolve(nextTrimmed).toString());
            i++;
            continue;
          }
        }
        continue;
      }

      result.add(raw);
    }

    return result.join('\n');
  }

  static bool _hasUriAttribute(String line) {
    return line.startsWith('#EXT-X-KEY') ||
        line.startsWith('#EXT-X-MAP') ||
        line.startsWith('#EXT-X-MEDIA') ||
        line.startsWith('#EXT-X-PART') ||
        line.startsWith('#EXT-X-PRELOAD-HINT') ||
        line.startsWith('#EXT-X-SESSION-DATA') ||
        line.startsWith('#EXT-X-SESSION-KEY') ||
        line.startsWith('#EXT-X-RENDITION-REPORT') ||
        line.startsWith('#EXT-X-CONTENT-STEERING');
  }

  /// 取 M3U8/文本内容前若干行用于诊断，避免日志过大。
  static String _summarizeContent(String content, {int maxLines = 20}) {
    final lines = content.split('\n');
    final head = lines.take(maxLines).join('\n');
    if (lines.length <= maxLines) return head;
    return '$head\n... (${lines.length} 行)';
  }

  static String _resolveUriLine(String base, String line) {
    final uriPattern = RegExp(r'URI="([^"]+)"');
    return line.replaceAllMapped(uriPattern, (match) {
      final original = match.group(1)!;
      try {
        return 'URI="${Uri.parse(base).resolve(original).toString()}"';
      } catch (_) {
        return match.group(0)!;
      }
    });
  }

  /// 十六进制字符串 → 字节（自动去掉 0x 前缀）。
  static Uint8List _hexToBytes(String hex) {
    final s = hex.startsWith('0x') || hex.startsWith('0X')
        ? hex.substring(2)
        : hex;
    final n = s.length ~/ 2;
    final b = Uint8List(n);
    for (var i = 0; i < n; i++) {
      b[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return b;
  }

  /// 字节 → 十六进制字符串（小写）。
  static String _bytesToHex(Uint8List b) {
    final sb = StringBuffer();
    for (final byte in b) {
      sb.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// HLS 默认 IV（无 IV 属性时）：IV[0:8)=0，IV[8:16)=大端媒体序列号。
  /// 与 ExoPlayer / libmdk 的默认 IV 推导一致。
  static Uint8List _ivFromSeq(int seq) {
    final b = Uint8List(16);
    // 仅取低 8 字节放入序列号；超高序列号做掩码避免溢出。
    final s = seq & 0xFFFFFFFFFFFFFFFF;
    for (var i = 0; i < 8; i++) {
      b[15 - i] = (s >> (8 * i)) & 0xFF;
    }
    return b;
  }

  ContentType? _parseContentType(String value) {
    try {
      final parts = value.split(';');
      final mime = parts[0].trim();
      final mimeParts = mime.split('/');
      if (mimeParts.length == 2) {
        var charset;
        for (final part in parts.skip(1)) {
          final kv = part.trim().split('=');
          if (kv.length == 2 && kv[0].toLowerCase() == 'charset') {
            charset = kv[1].trim();
          }
        }
        return ContentType(mimeParts[0], mimeParts[1], charset: charset);
      }
    } catch (_) {}
    return null;
  }

  /// 将 M3U8 内容中的所有资源 URL 重写为本地代理地址。
  ///
  /// [renumberSegments] 为 true 时（仅 fvp 后端）额外做两件事：
  /// 1. 丢弃所有 `#EXT-X-DISCONTINUITY` 标记——结构性断点会让 libmdk 重置时间轴，
  ///    且跨断点复用同名分片正是 fvp 卡死的根因；VOD/Live 均按连续时间轴播放更稳。
  /// 2. 给每个分段代理 URL 注入全局唯一序号 `&hseg=N`，使 libmdk 不会因
  ///    「跨 discontinuity 复用 plist0.ts」而命中段缓存、停止续预取。
  static String rewriteToLocalProxy(
    String content,
    String proxyBaseUrl, {
    bool renumberSegments = false,
  }) {
    final lines = content.split('\n');
    final result = <String>[];
    var segIndex = 0;

    final bool isFvp = renumberSegments;
    // fvp 专属：AES-128 解密上下文。剥离 EXT-X-KEY 后把 key URI + IV 注入每个分片
    // 代理 URL，由 _proxySegment 取 key 逐段解密，绕开 libmdk 卡死。
    String? activeAesKeyUri;
    Uint8List? activeAesIv;
    int mediaSequence = 0;
    int segEmitIndex = 0;

    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final trimmed = raw.trim();

      // fvp 专属：丢弃结构性 #EXT-X-DISCONTINUITY（避免 libmdk 段缓存撞名卡死）。
      if (renumberSegments && trimmed == '#EXT-X-DISCONTINUITY') {
        continue;
      }

      // 解析媒体序列号（无 IV 属性时的默认 IV = 序列号低 8 字节大端）。
      if (trimmed.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        final m = RegExp(r'#EXT-X-MEDIA-SEQUENCE:(\d+)').firstMatch(trimmed);
        if (m != null) mediaSequence = int.parse(m.group(1)!);
      }

      // fvp 专属：AES-128 加密 HLS 经本地代理会被 libmdk 解密卡死。
      // 这里剥离 EXT-X-KEY 标签（fvp 不再需要拉 key），并把 key URI + IV 记录到
      // 上下文，供后续每个分片代理 URL 注入 &decrypt=aes128&key=&iv=。
      // 仅 fvp 后端（renumberSegments==true）开启；ExoPlayer 自带解密，保持原样。
      if (trimmed.startsWith('#EXT-X-KEY')) {
        final methodMatch = RegExp(r'METHOD=([A-Z0-9-]+)').firstMatch(trimmed);
        final method = methodMatch?.group(1);
        if (isFvp && method == 'AES-128') {
          activeAesKeyUri = RegExp(r'URI="([^"]+)"').firstMatch(trimmed)?.group(1);
          final ivMatch = RegExp(r'IV=0x([0-9A-Fa-f]+)').firstMatch(trimmed);
          activeAesIv = ivMatch != null ? _hexToBytes(ivMatch.group(1)!) : null;
          continue; // 剥离 EXT-X-KEY
        } else if (isFvp && method == 'NONE') {
          activeAesKeyUri = null;
          activeAesIv = null;
          continue; // 无加密，剥离
        } else {
          // 非 fvp，或 SAMPLE-AES 等不支持方法：保留标签并改写 URI（原行为）。
          result.add(_rewriteUriAttributes(proxyBaseUrl, raw));
          continue;
        }
      }

      // 媒体行
      if (trimmed.isNotEmpty &&
          !trimmed.startsWith('#') &&
          !trimmed.startsWith('data:')) {
        // 🔴🔴🔴 2026-12-03：`hseg` / AES 解密参数必须进**路径**，不能拼 query。
        //
        //   `av_match_ext` 取整条 URL 最后一个字面点：
        //     · `/s/<b64>.ts?hseg=3`      ⇒ ext = "ts?hseg=3"  ✗ 不匹配 mpegts
        //     · `/s/<b64>/h/3.ts`         ⇒ ext = "ts"        ✓
        //   ⇒ 旧实现的 `'$proxySeg&hseg=$segIndex'` 会直接毁掉扩展名判据
        //   （而且新形态本来没有 `?`，`&hseg=` 更会变成路径里的垃圾）。
        final isAesSeg = isFvp && activeAesKeyUri != null;
        final String finalSeg;
        if (!renumberSegments && !isAesSeg) {
          finalSeg = _proxyUrl(proxyBaseUrl, trimmed);
        } else {
          final ivHex = isAesSeg
              ? (activeAesIv != null
                  ? _bytesToHex(activeAesIv)
                  : _bytesToHex(_ivFromSeq(mediaSequence + segEmitIndex)))
              : null;
          finalSeg = _proxyUrlWithPathParams(
            proxyBaseUrl,
            trimmed,
            hseg: renumberSegments ? segIndex : null,
            aesKeyUri: isAesSeg ? activeAesKeyUri : null,
            aesIvHex: ivHex,
          );
          if (isAesSeg) segEmitIndex++;
        }
        result.add(finalSeg);
        segIndex++;
        continue;
      }

      // 需要处理 URI 的标签
      if (trimmed.startsWith('#EXT-X-MAP') ||
          trimmed.startsWith('#EXT-X-KEY') ||
          trimmed.startsWith('#EXT-X-MEDIA') ||
          trimmed.startsWith('#EXT-X-PART') ||
          trimmed.startsWith('#EXT-X-PRELOAD-HINT') ||
          trimmed.startsWith('#EXT-X-STREAM-INF') ||
          trimmed.startsWith('#EXT-X-SESSION-DATA') ||
          trimmed.startsWith('#EXT-X-SESSION-KEY') ||
          trimmed.startsWith('#EXT-X-RENDITION-REPORT') ||
          trimmed.startsWith('#EXT-X-CONTENT-STEERING')) {
        result.add(_rewriteUriAttributes(proxyBaseUrl, raw));
        // 若下一行是子 M3U8 URL，也重写
        if (trimmed.startsWith('#EXT-X-STREAM-INF') && i + 1 < lines.length) {
          final nextRaw = lines[i + 1];
          final nextTrimmed = nextRaw.trim();
          if (nextTrimmed.isNotEmpty && !nextTrimmed.startsWith('#')) {
            // 变体 URL 不重编号（保持相对稳定），仅走代理。
            result.add(_proxyUrl(proxyBaseUrl, nextTrimmed));
            i++;
            continue;
          }
        }
        continue;
      }

      result.add(raw);
    }

    return result.join('\n');
  }

  static String _rewriteUriAttributes(String proxyBaseUrl, String line) {
    final uriPattern = RegExp(r'URI="([^"]+)"');
    return line.replaceAllMapped(uriPattern, (match) {
      final original = match.group(1)!;
      return 'URI="${_proxyUrl(proxyBaseUrl, original)}"';
    });
  }

  /// 🔴🔴🔴 2026-12-03：base64url 编码（RFC 4648 §5，去掉 `=` padding）。
  ///
  /// 【为什么必须用它，而不是 percent-encoding —— 这是「总时长仍然不对」的真凶】
  ///   ffmpeg 选 demuxer 靠 `av_match_ext()`（libavformat/format.c）：
  ///       ext = strrchr(filename, '.');   // ★ 整条字符串的**最后一个字面点**
  ///       if (ext) return av_match_name(ext + 1, extensions);
  ///   `strrchr` **不做 URL 解析**，只在整条 URL 里找最后一个字面 `.`。
  ///   `hls.c` 的 `read_data()` 正是这么调：
  ///       url = av_strdup(pls->segments[0]->url);
  ///       ret = av_probe_input_buffer(&pls->pb.pub, &in_fmt, url, NULL, 0, 0);
  ///
  ///   ⇒ **query 参数里的点号会毁掉一切**。本源分片后缀是 `.png`，旧 URL：
  ///       http://127.0.0.1:6140/segment?url=https%3A%2F%2F…%2FindexXXX.png
  ///   的最后一个点在 query 里的 `.png` ⇒ ext = "png"
  ///   ⇒ image2 demuxer 拿到满分 ⇒ **把干净的 TS 又按 PNG 解**。
  ///
  ///   2026-12-03 实证：剥离伪装前缀后字节已精确为 188 对齐纯 TS
  ///   （日志 15 条 `Prime: 剥掉伪装容器前缀`、10 条 `Prefetch: 剥掉…`），
  ///   `lavf` 报错消失，**但 `dur` 仍一字不差 = 95444038**
  ///   ⇒ 证明 duration 不由内容决定，而由 demuxer 选择决定 ⇒ 就是这里。
  ///
  ///   ⚠️ 两个已验证无效的改法（2026-12-02 鸿蒙侧踩过）：
  ///      ① 路径 `/segment` → `/segment.ts`：点号在 query 里，位置更靠后，无效。
  ///      ② `/s.ts?u=<base64url>`：ext 变成 `"ts?u=aHR0cHM6…"`，仍不匹配。
  ///   ⇒ **扩展名必须在整条 URL 的最末尾，且中途不能有任何字面点**。
  ///
  ///   base64url 字符集是 `A-Za-z0-9-_`，**不含字面点**
  ///   ⇒ 新形态 `/s/<b64>.ts` 让 `av_match_ext` 稳定得到 "ts" ⇒ mpegts demuxer。
  static String encodeBase64Url(String plain) {
    final b64 = base64Url.encode(utf8.encode(plain));
    return b64.replaceAll('=', '');
  }

  /// base64url 解码（容忍缺失 padding；非法输入返回空串）。
  static String decodeBase64Url(String encoded) {
    if (encoded.isEmpty) return '';
    try {
      var s = encoded.replaceAll('-', '+').replaceAll('_', '/');
      while (s.length % 4 != 0) {
        s += '=';
      }
      return utf8.decode(base64.decode(s), allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  /// 从代理分片 URL 解出 CDN 原始地址（纯函数，主/兼容形态都认）。
  static String extractCdnUrlFromProxyUrl(String proxyUrl) {
    try {
      final uri = Uri.parse(proxyUrl);
      final path = uri.path;
      // 主形态：/s/<base64url>.ts
      // 带路径参数：/s/<b64>/h/<n>.ts、/s/<b64>/k/<keyB64>/<ivHex>.ts
      final m = RegExp(
              r'^/s/([A-Za-z0-9_-]+)(?:/h/[0-9]+)?(?:/k/[A-Za-z0-9_-]+/[0-9a-fA-F]+)?\.ts$')
          .firstMatch(path);
      if (m != null) {
        final d = decodeBase64Url(m.group(1)!);
        if (d.isNotEmpty) return d;
      }
      // 兼容：/s.ts?u=<base64url>
      final u = uri.queryParameters['u'];
      if (u != null && u.isNotEmpty) {
        final d = decodeBase64Url(u);
        if (d.isNotEmpty) return d;
      }
      // 兼容：/segment(.ts)?url=<percent-encoded>
      final legacy = uri.queryParameters['url'];
      if (legacy != null && legacy.isNotEmpty) return legacy;
      return '';
    } catch (_) {
      return '';
    }
  }

  static String _proxyUrl(String proxyBaseUrl, String originalUrl) {
    if (originalUrl.startsWith('http://') ||
        originalUrl.startsWith('https://')) {
      // 🔴 2026-12-03：改为主形态 `/s/<base64url>.ts`（见 [encodeBase64Url]）。
      //   `av_match_ext` 取的是整条 URL 最后一个字面点 ⇒ 扩展名必须在最末尾。
      return '$proxyBaseUrl/s/${encodeBase64Url(originalUrl)}.ts';
    }
    return originalUrl;
  }

  /// 带**路径参数**的分片 URL 构造器（2026-12-03）。
  ///
  /// 形态：`/s/<b64>/h/<hseg>/k/<keyB64>/<ivHex>.ts`
  ///   · `hseg`：fvp 分段重编号用的全局唯一序号（规避同名段缓存冲突）。
  ///   · `k`+iv：AES-128 解密上下文（fvp 才用，主工程 mpv/exo 不走）。
  ///
  /// 🔴 为什么全部塞进路径：`av_match_ext` 用 `strrchr(url,'.')` 取最后一个
  ///   字面点。任何 query（`?hseg=3`、`?decrypt=aes128…`）都会让
  ///   ext 变成 `"ts?hseg=3"` 之类 ⇒ 不匹配 mpegts ⇒ 退化成其他 demuxer。
  ///   路径段用 `/` 分隔不影响 ext 判定，且 `.ts` 稳定留在最末尾。
  static String _proxyUrlWithPathParams(
    String proxyBaseUrl,
    String originalUrl, {
    int? hseg,
    String? aesKeyUri,
    String? aesIvHex,
  }) {
    if (!originalUrl.startsWith('http://') &&
        !originalUrl.startsWith('https://')) {
      return originalUrl;
    }
    final b = StringBuffer('$proxyBaseUrl/s/${encodeBase64Url(originalUrl)}');
    if (hseg != null) b.write('/h/$hseg');
    if (aesKeyUri != null && aesIvHex != null) {
      b.write('/k/${encodeBase64Url(aesKeyUri)}/$aesIvHex');
    }
    b.write('.ts');
    return b.toString();
  }

  // ---- 测试入口（仅测试可见；生产代码走内部同名私有实现） ----

  @visibleForTesting
  static String proxyUrlForTest(String proxyBaseUrl, String originalUrl) =>
      _proxyUrl(proxyBaseUrl, originalUrl);

  @visibleForTesting
  static String proxyUrlWithPathParamsForTest(
    String proxyBaseUrl,
    String originalUrl, {
    int? hseg,
    String? aesKeyUri,
    String? aesIvHex,
  }) =>
      _proxyUrlWithPathParams(proxyBaseUrl, originalUrl,
          hseg: hseg, aesKeyUri: aesKeyUri, aesIvHex: aesIvHex);

  /// 对 M3U8 内容进行本地广告过滤。
  static String _filterM3u8(
    String baseUrl,
    String content, {
    bool cleanDiscontinuities = false,
  }) {
    try {
      final filter = M3u8AdFilter();
      final filtered = filter.purify(
        baseUrl,
        content,
        cleanDiscontinuities: cleanDiscontinuities,
      );
      if (filtered != null && filtered != content) {
        WindowsLogger.log(
          'LocalM3u8Proxy',
          '子 M3U8 过滤: ${filter.currentAdCount} 个片段',
        );
        return filtered;
      }
    } catch (e, stack) {
      WindowsLogger.log('LocalM3u8Proxy', '子 M3U8 过滤失败: $e');
      WindowsLogger.log('LocalM3u8Proxy', '$stack');
    }
    return content;
  }

  // ═══════════════════════════════════════════════════════════════════════
  // HLS 并发分片预取（移植自 hain_tv_ohos）
  // ═══════════════════════════════════════════════════════════════════════

  /// 清空并发预取缓存（换源/换集/stop 时调用），避免旧源分片污染新源。
  void _clearPrefetchCache() {
    _prefetchCache.clear();
    _prefetchDelta.clear();
    _prefetchQueue.clear();
    _prefetchTotalBytes = 0;
    // 🔴 2026-10-29：起播预热缓存同样属于「按源」状态，换源必须一并清掉，
    //   否则旧源的密文/明文会被新源的同 URL 分片命中（跨源串流）。
    _primeCache.clear();
    _primeQueued.clear();
    _primeQueue.clear();
    _primeInflight.clear();
    _primePriority.clear();
    _primeBytes = 0;
    _primeRequested = false;
    _prefetchFailCount = 0;
    _prefetchWorkers = 0;
    _prefetchAnchorIndex = -1;
    _segmentUrls = const [];
    // 🔴 2026-10-29：名义轴起点表与解密上下文表必须与分片表**同生命周期**
    //   （否则下标与分片错位 ⇒ 预热定位到错误的段）。
    _segmentStartMs = const [];
    _collectedFrom = null;
    _prefetchEmptyWarned = false;
    // 换源/换集/停止：旧的落点登记对新源无意义，必须一并清掉，
    // 否则会对新源做一次指向旧落点的预取（白抓，且误导排障）。
  }

  /// 从重写后的播放列表收集媒体分片 **CDN 原始 URL**（按出现顺序）。
  ///
  /// 统一以解码后的 CDN 原始 URL 作为预取 key：播放器每次分片请求都进入
  /// `_proxySegment` 并持有同一份 `targetUrl`（`/segment?url=<enc(CDN_url)>`
  /// 解码结果），`_schedulePrefetch`/`_storePrefetched`/`_servePrefetched`
  /// 全部基于该 key 匹配。
  ///
  /// ⚠️ 鸿蒙侧踩过的坑：早期收集的是**代理 URL**、匹配的却是 **CDN URL**，
  ///    导致 `indexOf` 恒为 -1、预取队列永远为空、预取完全不生效且零日志。
  ///    故这里必须解出 `?url=` 参数（与 `_realUrlOfProxySegment` 同源规则）。
  void _collectSegmentUrls(String rewrittenPlaylist) {
    // 🔴 2026-10-15 幂等守卫：同一份 playlist 内容不重复解析。
    //   鸿蒙侧 hilog 实测：`Prefetch: 收集分片 1302 个` 会在一次起播内重复
    //   出现 6 遍（同毫秒两次 + 后续连续多遍），成因是 TTL 缓存分支每次请求
    //   都无条件重新收集。主工程结构相同，同样存在该浪费。
    //   分片表与内容一一对应，内容不变则结果必然相同，重复执行纯属浪费。
    if (_collectedFrom == rewrittenPlaylist) return;
    _collectedFrom = rewrittenPlaylist;

    final lines = rewrittenPlaylist.split('\n');
    final urls = <String>[];
    // 🔴 2026-10-29（移植鸿蒙）：同步累计 **名义轴**（EXTINF 累加）起点，
    //   与 urls **同序等长** ⇒ 下标一一对应。
    //   用途：把播放位置换算成分片下标（seek / 起播定位预热）。
    final starts = <int>[];
    var accMs = 0;
    var pendingMs = 0;
    var hasPending = false;
    for (final raw in lines) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (t.startsWith('#EXTINF')) {
        final m = RegExp(r'#EXTINF:\s*([\d.]+)').firstMatch(t);
        pendingMs =
            m != null ? (double.parse(m.group(1)!) * 1000).round() : 0;
        hasPending = true;
        continue;
      }
      if (t.startsWith('#')) continue;
      // 仅收录本地代理形式的媒体分片；变体/sub-m3u8 行不收。
      // 🔴 2026-12-03：主形态改为 `/s/<base64url>.ts`，判据必须同时认
      //   `/s/` 与旧的 `/segment?url=`，否则重写生效后分片表会收集为空
      //   ⇒ 预取整源失效（此前踩过同类：条件写死导致静默失效）。
      final isProxySeg = (t.contains('/s/') && t.endsWith('.ts')) ||
          (t.contains('/segment?url=') && !t.contains('manifest'));
      if (isProxySeg) {
        final cdn = _realUrlOfProxySegment(t);
        if (cdn != null) {
          urls.add(cdn);
          starts.add(accMs);
          accMs += hasPending ? pendingMs : 0;
          hasPending = false;
          pendingMs = 0;
        }
      }
    }
    _segmentUrls = urls;
    _segmentStartMs = starts;
    // 🔴 预取诊断：确认收集结果。此前预取静默失效时无任何日志可查，
    //   只能在代码里推断（且推错过一次）。此处打印真实收集到的分片数，
    //   以及第一片样本，便于一眼判断「是重写没生效」还是「收集条件把它滤掉了」。
    _log('Prefetch: 收集分片 ${urls.length} 个'
        '${urls.isEmpty ? " —— 重写后无 /segment?url= 行，预取将整源失效！" : "，首片=${urls.first}"}');

    // 🔴 2026-10-29：分片表刚就绪 ⇒ 补做此前挂起的「seek/起播定位预热」。
    //   mpv 的 open(startAt) 早于 master 展开完成，此刻分片表还没有，
    //   目标位置被挂在这里，等收集完成立刻补做。
    if (_pendingPrefetchTargetMs != null && urls.isNotEmpty) {
      final pending = _pendingPrefetchTargetMs!;
      _pendingPrefetchTargetMs = null;
      primePrefetchAt(Duration(milliseconds: pending));
    } else if (urls.isNotEmpty) {
      // 🔴 2026-10-29：即使没有定位目标，也预热「建索引头部段」。
      //   mpv 打开 m3u8 后会**从第 0 段开始**顺序拉若干分片来建索引，
      //   这是**阻塞项**（索引没建成，seek 发不出去）。真机日志
      //   （小米 12S Pro 2026-10-29 21:31）plist0→plist3 串行花了 2.7s。
      //   头部段（跳过 0：第 0 段此刻正被播放器回源，抢不来也省不下）
      //   提前并发备好 ⇒ mpv 逐段取时基本命中本地缓存。
      _primeHeadSegments();
    }
  }

  // ═══════════════════════════════════════════════════════════════════════
  // 起播预热（落点窗口 + 建索引头部段）—— 移植自 hain_tv_ohos
  // ═══════════════════════════════════════════════════════════════════════

  /// 🔴 2026-10-29：把「落点分片窗口」预热到指定播放位置。
  ///
  /// 由 mpv 后端在 `open(startAt)` / `seek()` **之前**调用。
  ///
  /// 【为什么要预热 —— 真机实锤（小米 12S Pro 2026-10-29 21:31）】
  ///   21:31:29.744 open startAt=1450000ms
  ///   21:31:31.156 plist0 下载完 → 31.385 plist1 → 32.207 plist2 → 33.893 plist3
  ///        （4 个头部段**串行** = 2.7s；索引没建完，seek 发不出去）
  ///   21:31:34.054 plist315（落点段）才下载完（open 后 4.3s）
  ///   21:31:36.005 首帧（open 后 **6.3s**）
  ///   ⇒ 落点段与头部段都是**回源 RTT 串起来**的；预热可并行把它们提前备好。
  ///
  /// 【窗口口径】（与鸿蒙 `hls_prefetch_window.dart` 一致）
  ///   落点窗口 = `[落点下标, 落点下标 + _kPrimeDepth]`，**含落点自身**
  ///   （落点正是 seek 的目标段，它此刻还躺在 CDN 上）。
  void primePrefetchAt(Duration position) {
    // ⚠️ 不受「连续预取」开关（`_prefetchEnabled`）约束：
    //   连续预取是「播放过程中提前多拉几段」，可由用户关闭；
    //   而起播预热是**起播定位/seek 的前置条件**（不预热就得干等 CDN 往返），
    //   属于本次要根治的起播问题，不能被那个开关关掉。
    _primeRequested = true;
    final ms = position.inMilliseconds;
    if (_segmentUrls.isEmpty || _segmentStartMs.isEmpty) {
      // 分片表还没就绪（master 展开未完成）⇒ 挂起，等收集完成后补做。
      _pendingPrefetchTargetMs = ms;
      _log('Prime: 分片表未就绪，挂起落点 ${ms}ms');
      return;
    }
    final idx = indexForPosition(_segmentStartMs, ms);
    if (idx < 0) return;
    _log('Prime: 落点 ${ms}ms → 分片 #$idx / 共 ${_segmentUrls.length} 段');

    // 入队顺序 = 优先级：
    //   ① 落点段自身（seek 的目标，最关键）；
    //   ② 建索引头部段 1..N-1（索引建不成就发不出 seek）；
    //   ③ 落点窗口其余段（播放推进用）。
    // 🔴 2026-10-30：落点段是 seek 的直接目标，**插队到队首**并多占一路并发
    //   （荣耀平板真机实测：它排在第 5 位时 mpv 起播要 12s）。
    _enqueuePrimeIndex(idx, priority: true);
    for (var i = 1; i < _kIndexHeadSegments; i++) {
      _enqueuePrimeIndex(i);
    }
    for (var i = idx + 1; i <= idx + _kPrimeDepth; i++) {
      _enqueuePrimeIndex(i);
    }
    _pumpPrimeWorkers();
  }

  /// 🔴 2026-10-29：预热「建索引头部段」（0.._kIndexHeadSegments-1）。
  ///
  /// 【为什么包含第 0 段 —— 2026-10-29 22:44 真机日志修正了此前的判断】
  ///   此前以为「第 0 段此刻正被播放器回源，抢不来」，故跳过它。
  ///   实测日志证明**恰恰相反**：
  ///     22:44:49.078 open → 22:44:51.384 plist0 才拿到（2.28s）
  ///     plist0 是 mpv 建索引的**阻塞项**（file-loaded 直接等它），
  ///     而它与预热并发抢带宽，旧版单独下载只要 1.95s。
  ///   ⇒ 第 0 段**必须**提前备好；配合「在途去重」，
  ///     mpv 的请求会**等**预热线程的那一次下载，而不是重复下载。
  ///
  /// [force] 为 true 时忽略「是否已请求过预热」的闸门
  ///   （用于 open 之前由 AdFilterEngine 触发的提前预热）。
  void _primeHeadSegments({bool force = false}) {
    if (!force && !_primeRequested) return;
    for (var i = 0; i < _kIndexHeadSegments; i++) {
      _enqueuePrimeIndex(i);
    }
    _pumpPrimeWorkers();
  }

  /// 把指定下标的分片加入预热队列（去重）。
  void _enqueuePrimeIndex(int index, {bool priority = false}) {
    if (index < 0 || index >= _segmentUrls.length) return;
    final url = _segmentUrls[index];
    if (_primeCache.containsKey(url)) return;
    if (_primeQueued.contains(url)) {
      // 已经在队里：若它此前是普通项、现在被标记为关键路径，则把它提到队首。
      if (priority && !_primePriority.contains(url)) {
        _primePriority.add(url);
        final at = _primeQueue.indexOf(url);
        if (at > 0) {
          _primeQueue.removeAt(at);
          _primeQueue.insert(0, url);
        }
      }
      return;
    }
    _primeQueued.add(url);
    if (priority) {
      // 关键路径项插队到队首：worker 空闲时第一个拿到的就是它。
      _primePriority.add(url);
      _primeQueue.insert(0, url);
    } else {
      _primeQueue.add(url);
    }
  }

  /// 启动预热 worker（最多 [_kPrefetchConcurrency] 路并发）。
  void _pumpPrimeWorkers() {
    // 🔴 2026-11-09：改为「**定时轮询**」式预热泵，不再递归/微任务补拉。
    //
    // 【为什么要改】原实现是 `_primeWorker` 结束后在 finally 里同步
    //   `_pumpPrimeWorkers()` 再 `unawaited(_primeWorker())` ⇒ 形成
    //   「Future 完成 → 回调 → 再 pump → 再完成」的**同步递归链**。
    //   真机（创维 BA001）实测该链会无限重复：起播定位时若落点段迟迟拿不到，
    //   播放器会不停重试、代理不停补队列，prime 泵就变成永不停止的忙循环
    //   （实测 1.5 秒内跑了 151 万次），把主 isolate 的 CPU 打到 100%，
    //   连 1 秒一次的 Timer 都被饿死 ⇒ UI 冻结 + ANR + 进程被杀。
    //   ANR 栈符号化完全吻合：`_pumpPrimeWorkers → primePrefetchAt →
    //   MpvBackend.open → dart:async Future 传播链无限重复`。
    //
    // 【现在的做法】用一个 200ms 的定时器统一调度：
    //   · 不再有递归/微任务链 ⇒ 主 isolate 永远有喘息机会；
    //   · worker 结束不再自己补拉 ⇒ 不会自激；
    //   · 队列长度有上限 ⇒ 播放器疯狂重试也撑不爆内存与带宽。
    _primePumpTimer ??= Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => _primePumpTick(),
    );
    _primePumpTick();
  }

  /// 预热泵的一次调度：按当前并发上限补 worker（不做递归）。
  void _primePumpTick() {
    if (_closing) return;
    if (_primeQueue.isEmpty) return;
    if (_primeQueue.length > _kPrimeQueueMax) {
      // 队列过长（播放器在疯狂重试）⇒ 只保留关键路径与队首若干项，
      // 避免把带宽/内存全耗在无意义的重复请求上。
      final keep = _primeQueue.take(_kPrimeQueueMax).toList();
      _primeQueue
        ..clear()
        ..addAll(keep);
    }
    final limit = _kPrefetchConcurrency +
        (_primePriority.isNotEmpty ? _kPrimePriorityBonus : 0);
    // 🔴 2026-11-09：按**快照占位**的方式一次拉满并发。
    //   先把要启动的 worker 数一次性占好（_primeWorkers += n），再逐个启动；
    //   这样 while 的推进**不依赖 worker 是否已结束** ⇒ 即使回源立即失败、
    //   worker 同步结束并归还计数，也不会在本轮内被反复拉起（自激）。
    //   并发度得以保持（预热速度不被牺牲 ⇒ 播放不卡）。
    final need = limit - _primeWorkers;
    if (need <= 0) return;
    final toStart = need < _primeQueue.length ? need : _primeQueue.length;
    if (toStart <= 0) return;
    _primeWorkers += toStart;
    for (var i = 0; i < toStart; i++) {
      unawaited(_primeWorker());
    }
  }

  Timer? _primePumpTimer;

  /// 单个预热 worker：串行消费预热队列。
  Future<void> _primeWorker() async {
    var iterations = 0;
    try {
      while (_primeQueue.isNotEmpty) {
        // 🔴 2026-11-09：单 worker 迭代上限。播放器在拿不到落点段时会不停重试，
        //   代理的预取队列随之不断补充；若 worker 在队列非空时无限循环，就会
        //   把主 isolate 的 CPU 吃满（真机实测 1.5 秒 151 万次 ⇒ UI 冻结 + ANR）。
        //   到达上限就退出本轮，剩余任务交给 200ms 的定时泵继续调度。
        if (++iterations > _kPrimeWorkerMaxIterations) {
          _log('Prime: 单 worker 迭代达上限（$_kPrimeWorkerMaxIterations），'
              '交回定时泵调度');
          break;
        }
        if (_closing) {
          _primeQueue.clear();
          break;
        }
        // 🔴 2026-10-30：关键路径（落点段）已走完 ⇒ 收回多借的那一路并发，
        //   避免预热长期以 5 路跑（挤占播放器自己的取流带宽）。
        if (_primePriority.isEmpty && _primeWorkers > _kPrefetchConcurrency) {
          break;
        }
        if (_primeBytes >= _kMaxPrefetchCacheBytes) {
          _log('Prime: 缓存达上限，清空预热队列');
          _primeQueue.clear();
          break;
        }
        final url = _primeQueue.removeAt(0);
        _primePriority.remove(url);
        if (_primeCache.containsKey(url)) continue;

        // 🔴 2026-11-09：**落点段与头部段必须并行**下载。
        //   队列顺序是：落点段（插队到队首）→ 头部段 1..N → 落点窗口其余段。
        //   若把落点段单独成批，就会变成「先下完落点段，才开始下头部段」的
        //   **串行**，起播要多等一个来回（实测起播变慢），而且预热跟不上播放 ⇒
        //   画面出现方块感。这里统一按批取（批内并行），落点段仍在批内最前。
        final batch = <String>[url];
        while (batch.length < _kPrimeBatchSize && _primeQueue.isNotEmpty) {
          final next = _primeQueue.removeAt(0);
          _primePriority.remove(next);
          if (_primeCache.containsKey(next)) continue;
          batch.add(next);
        }

        // 🔴 2026-11-09：登记在途 Future（播放器若此时来要同一段，会**等它**
        //   而不是重复下载）——语义与原来逐段下载完全一致。
        final completers = <String, Completer<Uint8List?>>{};
        for (final u in batch) {
          final c = Completer<Uint8List?>();
          completers[u] = c;
          _primeInflight[u] = c.future;
        }

        // 🔴 2026-11-09：下载在**常驻下载器 Isolate** 里做（主 isolate 不碰 TLS）。
        //
        // 🔴🔴 2026-11-14：批内**真正并发**下载（此前是串行 `await`，
        //   与上方注释「批内并行」不符 ⇒ 4 段串行 = 4 个 RTT）。
        //
        //   Windows 真机日志 2026-11-14（mpv 后端）：
        //     11:24:48 proxySegment request: .../YjBimTGI.ts
        //     11:24:48 proxySegment request: .../YNPeADln.ts
        //     11:24:50 proxySegment request: .../53CA5gNw.ts   ← 隔了 2 秒
        //   串行 ⇒ 落点窗口要 4 个 RTT 才能备齐，起播被拖住。
        final bytes = <String, Uint8List>{};
        var failed = false;
        final results = await Future.wait(batch.map(_downloadSegmentBytes));
        for (var i = 0; i < batch.length; i++) {
          final body = results[i];
          if (body != null) {
            bytes[batch[i]] = body;
          } else {
            failed = true;
          }
        }
        if (failed) {
          // 本轮下载失败 ⇒ 退避一小会儿再退出（**必须让出事件循环**：
          // 否则 worker 会在同一个同步栈里跑完并归还计数，被泵的 while 反复拉起，
          // 形成自激忙循环）。
          await Future<void>.delayed(const Duration(milliseconds: 200));
          break;
        }

        for (final u in batch) {
          final body = bytes[u];
          if (body != null) {
            if (_primeBytes + body.length > _kMaxPrefetchCacheBytes) {
              _log('Prime: 缓存达 50MB 上限，放弃预热 $u');
            } else {
              _primeCache[u] = body;
              _primeBytes += body.length;
              // 🔴 2026-11-21：该分片已在本地就绪 ⇒ 计入缓存条右端。
              {
                final readyIdx = _segmentUrls.indexOf(u);
                if (readyIdx >= 0) _noteSegmentReady(readyIdx);
              }
              _log('Prime: 预热就绪 ${body.length} bytes $u');
            }
          }
          final c = completers[u];
          if (c != null && !c.isCompleted) c.complete(body);
          _primeInflight.remove(u);
        }
      }
    } finally {
      _primeWorkers--;
      // 🔴 2026-11-09：队列里可能还有新项（seek 又来了）⇒ 补拉 worker。
      //   **必须异步补拉**：同步 `unawaited(_primeWorker())` 会形成
      //   「Future 完成 → 回调 → 再 pump → 再完成」的同步递归链，
      //   真机（BA001）实测该链会无限重复，把主 isolate 的 CPU 打到 100%
      //   （ANR 栈符号化：_pumpPrimeWorkers → primePrefetchAt → MpvBackend.open
      //   → dart:async 的 Future 传播链无限重复）。
      //   改为「下一轮事件循环再补拉」：断开同步递归，同时不丢任务。
      // 补拉交给 [_primePumpTimer]（定时轮询），**不要**在这里递归/微任务补拉。
      if (_primeQueue.isNotEmpty && !_closing) {
        _primePumpTimer ??= Timer.periodic(
          const Duration(milliseconds: 200),
          (_) => _primePumpTick(),
        );
      }
    }
  }

  /// 回源下载单个分片的原始字节（失败返回 null）。
  Future<Uint8List?> _downloadSegmentBytes(String cdnUrl) async {
    try {
      final headers = _segmentRequestHeaders(cdnUrl);
      // 🔴 2026-11-09：回源改走常驻下载器 Isolate（主 isolate 不碰 TLS 握手）。
      final resp = await SegmentFetcher.instance.fetchResponse(cdnUrl, headers);
      if (resp == null || resp.statusCode < 200 || resp.statusCode >= 300) {
        _log('Prime: 预热失败 status=${resp?.statusCode} $cdnUrl');
        return null;
      }
      // 🔴 2026-12-03：与 `proxySegment` 回源分支一致，剥掉伪装容器前缀，
      //   保证预热缓存里存的也是纯 TS（否则预热命中的分片仍会让 mpv 判成 png）。
      final body = stripDisguisedContainerPrefix(resp.body);
      if (body.length != resp.body.length) {
        _log('Prime: 剥掉伪装容器前缀 ${resp.body.length} → ${body.length} bytes $cdnUrl');
      }
      return body;
    } catch (e) {
      _log('Prime: 预热异常 $cdnUrl: $e');
      debugPrint('[Prime] 回源失败 $cdnUrl: $e');
      return null;
    }
  }

  /// 🔴 2026-10-29：取该分片的「已预热字节」——已缓存则直接给；
  /// 正在下载则**等它下完**复用同一份；都没有则返回 null（调用方自己回源）。
  Future<Uint8List?> _awaitPrimedSegment(String targetUrl) async {
    // 🔴 2026-11-09：先查**详情页首段预取**缓存（独立于会话，不被
    //   setPlaylist 的换源清理连带清掉）⇒ 点播放时第一个分片直接命中。
    final detailCached = DetailSegmentCache.instance.get(targetUrl);
    if (detailCached != null) {
      _log('Prime: 命中详情页首段预热 ${detailCached.length} bytes $targetUrl');
      return detailCached;
    }
    final cached = _primeCache[targetUrl];
    if (cached != null) return cached;
    final inflight = _primeInflight[targetUrl];
    if (inflight == null) return null;
    try {
      // 12s 上限：万一预热线程卡住，播放器不能被无限期拖住。
      final body = await inflight.timeout(const Duration(seconds: 12));
      if (body != null) {
        _log('Prime: 复用预热在途下载 ${body.length} bytes $targetUrl');
        return body;
      }
    } catch (e) {
      _log('Prime: 等待在途预热失败（改为自行回源） $targetUrl: $e');
    }
    return null;
  }

  /// 🔴 2026-10-29：若该分片已被预热，伪造一个 http.StreamedResponse 顶替回源响应。
  ///
  /// 返回 null ⇒ 未预热，调用方照常回源。
  ///
  /// 【为什么可以这样顶替】下游对响应的全部用法只有四处：
  ///   `statusCode` / `headers['content-type']` / `contentLength` / `stream`。
  /// 伪造响应提供的是**同一份字节**，故解密、PTS 平移、Range 切片、
  /// 状态码语义与真回源**完全一致**，只省掉一次回源往返。
  Future<http.StreamedResponse?> _primedSegmentResponse(
      String targetUrl) async {
    final body = await _awaitPrimedSegment(targetUrl);
    if (body == null) return null;
    return http.StreamedResponse(
      Stream<List<int>>.value(body),
      200,
      contentLength: body.length,
      headers: const {'content-type': 'video/mp2t'},
    );
  }

  /// 把下载到的整段存入预取缓存（受 50MB 上限约束；超限则不入缓存，只服务本次请求）。
  void _storePrefetched(String proxyUrl, Uint8List body) {
    if (!_prefetchEnabled) return;
    if (_prefetchCache.containsKey(proxyUrl)) return;
    if (_prefetchTotalBytes + body.length > _kMaxPrefetchCacheBytes) {
      _log('Prefetch: 缓存达 50MB 上限，跳过缓存 $proxyUrl');
      return;
    }
    _prefetchCache[proxyUrl] = body;
    _prefetchTotalBytes += body.length;
  }

  /// 🔴🔴 2026-11-14：预取窗口的**锚点下标**（= 播放器最近一次请求的分片下标）。
  ///
  /// 【为什么必须用锚点而不是「刚服务完的那段」】
  ///   播放器（尤其是 VLC）起播时会先请求**列表头部**的那一段（建索引/探测用），
  ///   随后才跳到真正的播放位置。若窗口跟着「刚服务完的那段」走，
  ///   预取就会把带宽浪费在**头部 8 段**上（播放器根本不会播它们），
  ///   而真正要播的那一段无人预取 ⇒ 每段都回源 ⇒ 缓冲恒为 0。
  ///
  ///   Windows 真机日志 2026-11-14（VLC 后端，续播 750 秒处）：
  ///     20:39:32 proxySegment request: .../YjBimTGI.ts   ← 头部段（建索引）
  ///     20:39:34 proxySegment request: .../2GMrA3Vn.ts   ← 真正的落点
  ///     20:39:36 Prefetch: 命中并缓存 .../YNPeADln.ts    ← 预取全在头部！
  ///       ...（连续 8 段都是头部段，播放器一段都不会播）
  ///     20:39:53 Prefetch: 命中并缓存 .../evZ7aeUG.ts    ← 终于追到落点，但晚了 16 秒
  ///
  ///   ⇒ 窗口锚点改为「**已请求过的最大下标**」，并在锚点跳变时清掉
  ///     队列里已作废的旧段。
  int _prefetchAnchorIndex = -1;

  /// 🔴🔴 2026-11-14：预取的**并发路数**（原先是 1 路串行）。
  ///
  /// 【为什么必须并发】
  ///   该 CDN 单连接只有 164~240 KB/s，一段 1080P 分片约 400KB ⇒ **2~3 秒**。
  ///   串行预取的推进速度 = 1 段/2~3 秒，而播放器的消耗速度是 1 段/1.7 秒
  ///   ⇒ 预取**永远落后**于播放器 ⇒ 播放器每次请求都回源 ⇒ 无缓冲。
  ///
  ///   3 路并发（实测 6 路 = 754 KB/s）可让预取跑到播放器前面，
  ///   播放器的请求直接命中本地缓存（毫秒级）。
  ///   留 1 条连接给播放器（SegmentFetcher 共 4 条），避免预取把播放器饿死。
  static const int _kPrefetchLanes = 3;

  /// 🔴🔴 2026-11-14：预取窗口深度（锚点之后预取多少段）。
  ///
  /// 原为 8（配合 1 路串行 = 8×3 秒 = 24 秒的滞后量）。
  /// 改为 3 路并发后，窗口深度决定「预取跑在播放器前面多远」；
  /// 12 段 × 1.7 秒 ≈ 20 秒播放余量，足够吸收 CDN 抖动。
  static const int _kPrefetchWindowDepth = 12;

  /// 当前正在跑的预取 worker 数。
  int _prefetchWorkers = 0;

  /// 定位当前分片下标，把后续 N 个分片入队预取。
  ///
  /// 时序：`_proxySegment` 在「真实拿到当前分片」后调用本函数，
  /// 由它定位当前分片在 `_segmentUrls` 中的下标，把后续 N 个入队，
  /// 由 [_kPrefetchLanes] 个 worker **并发**消费队列
  /// （避免并发无上限拖垮带宽）。
  void _schedulePrefetch(String currentProxyUrl) {
    if (!_prefetchEnabled) return;
    if (_segmentUrls.isEmpty) {
      // 🔴 此处原为静默 return —— 正是「预取整源失效却零日志」的根源。
      //   改为限频打印一次（用 _prefetchEmptyWarned 去重，避免每分片刷屏）。
      if (!_prefetchEmptyWarned) {
        _prefetchEmptyWarned = true;
        _log('Prefetch: ⚠️ _segmentUrls 为空，预取未启动（本次播放仅提示一次）');
      }
      return;
    }
    if (_prefetchFailCount >= _kMaxPrefetchFailures) {
      _log('Prefetch: 连续失败已熔断，跳过预取');
      return;
    }
    final idx = _segmentUrls.indexOf(currentProxyUrl);
    if (idx < 0) return; // 不在列表里的（如已重写变体行）不预取

    // 🔴🔴 2026-11-14：锚点 = **已请求过的最大下标**。
    //   播放器起播时先请求头部段（建索引），若窗口跟着它走 ⇒ 预取全下在
    //   头部，播放器真正的落点无人预取（详见 _prefetchAnchorIndex 注释）。
    //
    // 🔴🔴🔴 2026-11-21 修正（**快退后卡死 29 秒的根因**）：
    //
    //   原写法 `anchor = max(idx, _prefetchAnchorIndex)` 是**单向棘轮** ——
    //   只增不减。快进时正确，但**快退时锚点卡在旧的高位不动**：
    //   预取继续往后下 #143~#154，而播放器要的是 #128~#135
    //   ⇒ 预取全部错位，播放器每段都得自己回源，单段 5 秒。
    //
    //   掌机真机日志（Bazzite 2026-11-21 22:23:07，从 512s 快退到 493s）：
    //     22:23:07  seek 请求 target=493476ms
    //     22:23:07  seek 落地耗时=3ms              ← 假信号（time-pos 立即跳）
    //     22:23:07  populate 频率 23.9 fps（累计 220 次）
    //     22:23:36  populate 频率 0.1 fps（累计 224 次）  ← 29 秒只出 4 帧
    //   且 22:23:07~22:23:36 期间 `Prefetch:` 全是**锚点之后**的段，
    //   播放器实际请求的段一个都没预取到。
    //
    //   修法：**双向跟随** —— 只要 idx 与当前锚点相距超过一个窗口，
    //   就把锚点重置到 idx（无论前后）。小幅抖动（≤窗口）仍保留
    //   「不后退」的语义，避免播放器顺序请求时反复重排窗口。
    const int kAnchorFollowGap = _kPrefetchWindowDepth;
    final int rawAnchor = _prefetchAnchorIndex;
    final bool needFollow = rawAnchor < 0 || (idx - rawAnchor).abs() > kAnchorFollowGap;
    final int anchor = needFollow ? idx : rawAnchor;
    // 队列作废判据：锚点发生**任何**方向的大幅跳变（前跳或后跳）都要丢旧队列，
    // 否则快退时旧的前向队列会继续占满下载连接。
    final bool jumped = rawAnchor >= 0 && (anchor - rawAnchor).abs() > kAnchorFollowGap;
    _prefetchAnchorIndex = anchor;

    if (jumped) {
      // 锚点大幅跳变（起播定位/快进/快退）⇒ 队列里旧的段全部作废，
      // 否则它们会占满下载连接、把带宽浪费在播放器不会播的段上。
      _prefetchQueue.clear();
      _log('Prefetch: 锚点跳变 $idx（$rawAnchor → $anchor，'
          '${anchor < rawAnchor ? "快退" : "快进"}），丢弃旧队列');
    }

    for (var i = anchor + 1;
        i <= anchor + _kPrefetchWindowDepth && i < _segmentUrls.length;
        i++) {
      final url = _segmentUrls[i];
      if (_prefetchCache.containsKey(url) || _prefetchQueue.contains(url)) continue;
      _prefetchQueue.add(url);
    }
    _runPrefetchQueue();
  }

  /// 启动预取 worker（最多 [_kPrefetchLanes] 路并发）。
  void _runPrefetchQueue() {
    while (_prefetchWorkers < _kPrefetchLanes && _prefetchQueue.isNotEmpty) {
      _prefetchWorkers++;
      unawaited(_prefetchWorker());
    }
  }

  /// 单个预取 worker：串行消费预取队列。
  Future<void> _prefetchWorker() async {
    try {
      while (_prefetchQueue.isNotEmpty) {
        if (!_prefetchEnabled || _closing) {
          _prefetchQueue.clear();
          return;
        }
        if (_prefetchFailCount >= _kMaxPrefetchFailures) {
          _log('Prefetch: 熔断，清空队列');
          _prefetchQueue.clear();
          return;
        }
        if (_prefetchTotalBytes >= _kMaxPrefetchCacheBytes) {
          _log('Prefetch: 缓存达上限，清空队列');
          _prefetchQueue.clear();
          return;
        }
        final proxyUrl = _prefetchQueue.removeAt(0);
        if (_prefetchCache.containsKey(proxyUrl)) continue;
        await _prefetchOne(proxyUrl);
      }
    } finally {
      _prefetchWorkers--;
    }
  }

  /// 预取单个分片：`cdnUrl` 为 CDN 原始 URL（`_schedulePrefetch` 入队的即为
  /// 解码后的原始 URL），整段下载后以同一 URL 为 key 存入缓存。
  Future<void> _prefetchOne(String cdnUrl) async {
    final completer = Completer<Uint8List?>();
    try {
      final headers = _segmentRequestHeaders(cdnUrl);
      // 🔴🔴 2026-11-14：预取回源也搬进**后台下载器 Isolate**。
      //   此前用主 isolate 的 `http.Client` 直连 HTTPS ⇒ TLS 握手同步阻塞
      //   主 isolate，而本地代理的 HttpServer 也在主 isolate ⇒
      //   预取进行时播放器要分片，代理响应会被拖到握手结束。
      _prefetchInflight[cdnUrl] = completer.future;
      final resp = await SegmentFetcher.instance.fetchResponse(cdnUrl, headers);
      if (resp != null &&
          resp.statusCode >= 200 &&
          resp.statusCode < 300) {
        // 🔴 2026-12-03：剥掉伪装容器前缀（PNG/JPEG 头 + TS 负载）。
        //   预取缓存存的必须是纯 TS —— 否则命中预取的分片会被 mpv 判成 png
        //   （详见 `stripDisguisedContainerPrefix` 的说明）。
        final body = stripDisguisedContainerPrefix(resp.body);
        if (body.length != resp.body.length) {
          _log('Prefetch: 剥掉伪装容器前缀 ${resp.body.length} → '
              '${body.length} bytes $cdnUrl');
        }
        // 🔴🔴 2026-10-15 修复「开启预取后进度条乱跳」：delta 必须**在这里**写入。
        //
        // 原缺陷：`_prefetchDelta` 只在直连回源分支（L828）写入，而预取是
        //   **提前**下载的 —— 分片进缓存时播放器还没请求过它，直连分支未跑，
        //   `_prefetchDelta` 里没有它的键。等播放器来取时 `_servePrefetched`
        //   读 `_prefetchDelta[url] ?? 0` 得到 0 ⇒ `if (delta != 0)` 不成立
        //   ⇒ **原样吐出未平移的原始字节**。
        //
        // 后果：命中预取缓存的分片回到「真实 PTS 轴」，与已平移的邻居段不同轴，
        //   mpv 的 time-pos 在该段处跳变 —— 表现为进度条乱跳，且**静默**
        //   （delta=0 时压根不进平移分支，连自校验失败日志都不会打）。
        //   真机实证：跳幅 -27s / +31s / +167s / +161s，且关闭预取即消失。
        //
        // 修法：预取线程自己算 delta 并写入，与直连分支取同一个函数
        //   `_deltaFor`，保证两条路径语义完全一致。
        if (_ptsNormalize) {
          try {
            // establishBase: false —— 基准只能由播放器直连路径建立，
            // 否则预取抢跑会把基准定在随机分片上（详见 _deltaFor 注释）。
            _prefetchDelta[cdnUrl] =
                await _deltaFor(cdnUrl, body, establishBase: false);
          } catch (e) {
            // 算 delta 失败不应拖垮预取：退回「不平移」的旧行为即可，
            // 该分片若被命中最多是轴不一致，不会崩溃。
            _log('Prefetch: 计算 delta 失败，该分片不平移 $cdnUrl: $e');
          }
        }
        _storePrefetched(cdnUrl, body);
        // 🔴 2026-11-21：该分片已在本地就绪 ⇒ 计入缓存条右端。
        {
          final readyIdx = _segmentUrls.indexOf(cdnUrl);
          if (readyIdx >= 0) _noteSegmentReady(readyIdx);
        }
        _prefetchFailCount = 0; // 成功即重置连续失败计数
        _log('Prefetch: 命中并缓存 $cdnUrl (${body.length} bytes)');
        if (!completer.isCompleted) completer.complete(body);
      } else {
        _prefetchFailCount++;
        _log('Prefetch: 预取失败 status=${resp?.statusCode} '
            '($_prefetchFailCount/$_kMaxPrefetchFailures) $cdnUrl');
        if (!completer.isCompleted) completer.complete(null);
      }
    } catch (e) {
      _prefetchFailCount++;
      _log('Prefetch: 预取异常 ($_prefetchFailCount/$_kMaxPrefetchFailures) $cdnUrl: $e');
    } finally {
      _prefetchInflight.remove(cdnUrl);
    }
  }

  /// 预取缓存命中时，按请求 Range 切片返回（无 Range 则整段返回）。
  /// 返回 true 表示已处理响应（调用方直接 return），false 表示未命中。
  ///
  /// 🔴 缓存内统一存**原始 CDN 字节**，故 PTS 平移必须在此出口施加
  /// （与 `_proxySegment` 直连路径一致）。若 delta 为 0 或自校验不通过则原样返回。
  /// 移植适配：鸿蒙侧判 `kPtsNormalizeObserveOnly`（常量，false=启用），
  /// 主工程对应运行时开关 `_ptsNormalize`（true=启用），语义等价。
  bool _servePrefetched(HttpRequest request, String proxyUrl) {
    if (!_prefetchEnabled) return false;
    final cached = _prefetchCache[proxyUrl];
    if (cached == null) return false;
    var body = cached;
    final delta = _prefetchDelta[proxyUrl] ?? 0;
    if (delta != 0 && _ptsNormalize) {
      final shifted = normalizeTsPts(body, delta);
      final chk = verifyPtsShift(body, shifted, delta, videoOnly: true);
      if (chk.ok) {
        body = shifted;
      } else {
        _log('Prefetch: PTS 平移自校验失败，回退原始字节 '
            '(${chk.reason} before=${chk.beforeMs} after=${chk.afterMs}) $proxyUrl');
      }
    }
    final out = request.response;
    final range = request.headers.value('range');
    final fullLen = body.length;
    if (range != null && range.isNotEmpty) {
      final parsed = _parseRange(range, fullLen);
      if (parsed != null) {
        final (start, end) = parsed;
        out.statusCode = HttpStatus.partialContent;
        out.headers
          ..set('Content-Length', (end - start + 1).toString())
          ..set('Content-Range', 'bytes $start-$end/$fullLen')
          ..set('Accept-Ranges', 'bytes');
        out.add(body.sublist(start, end + 1));
        out.close();
        _log('Prefetch: 缓存命中(Range) $proxyUrl bytes=$start-$end');
        return true;
      }
    }
    out.statusCode = HttpStatus.ok;
    out.headers
      ..set('Content-Length', fullLen.toString())
      ..set('Accept-Ranges', 'bytes');
    out.add(body);
    out.close();
    _log('Prefetch: 缓存命中(整段) $proxyUrl');
    return true;
  }

  /// 解析 Range 头，返回 [start, end]（含端点）；非法/越界返回 null。
  (int, int)? _parseRange(String range, int fullLen) {
    // 仅支持 "bytes=start-end" 单段，足够覆盖 HLS 分片内 seek/续拉。
    final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
    if (m == null) return null;
    final startStr = m.group(1)!;
    final endStr = m.group(2)!;
    int start;
    int end;
    if (startStr.isEmpty) {
      // suffix-range: bytes=-N（最后 N 字节）
      final n = int.tryParse(endStr);
      if (n == null || n <= 0) return null;
      start = (fullLen - n).clamp(0, fullLen - 1);
      end = fullLen - 1;
    } else {
      start = int.tryParse(startStr) ?? 0;
      end = endStr.isEmpty ? fullLen - 1 : int.tryParse(endStr) ?? (fullLen - 1);
    }
    if (start < 0 || end >= fullLen || start > end) return null;
    return (start, end);
  }
}
