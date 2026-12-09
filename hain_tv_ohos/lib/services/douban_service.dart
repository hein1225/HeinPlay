import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:http/http.dart' as http;
import '../models/api_response.dart';
import '../models/douban_movie.dart';
import '../models/douban_recommends_params.dart';
import 'cache_service.dart';
import 'lunatv_service.dart';
import 'user_data_service.dart';
import '../utils/windows_logger.dart';

const Map<String, String> doubanHeaders = {
  'User-Agent':
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
  'Referer': 'https://movie.douban.com/',
  'Accept': 'application/json, text/plain, */*',
};

/// 豆瓣 UA 轮换池 —— **对齐 lunatv 服务端的获取方式**。
///
/// 【为什么必须轮换（用户 2026-12-03 要求「应该与 lunatv 服务器获取方式对应」）】
///   lunatv 的 `src/lib/douban.ts` 每次请求都用 `getRandomUserAgent()` 从
///   9 条真实浏览器 UA 里随机取一条，并配合 `MIN_REQUEST_INTERVAL = 500ms`
///   的最小请求间隔 + 按域名区分的 `smartRandomDelay`：
///     · `m.douban.com`      → 100~400ms
///     · `movie.douban.com`  → 300~800ms
///   本工程此前是**单一固定 UA、零节流**，同一出口连打开多个分类页时
///   会被豆瓣识别为脚本流量，接口仍回 200 但 `total=0 / items=[]`
///   ⇒ 症状正是「分类页没有海报、也没有数据」，而首页（走缓存/另一条链路）看着正常。
const List<String> _doubanUserAgents = [
  // Chrome 147
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/147.0.7727.139 Safari/537.36',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/147.0.7727.139 Safari/537.36',
  'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/148.0.7778.96 Safari/537.36',
  // Firefox 150
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:150.0) Gecko/20100101 Firefox/150.0',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:150.0) Gecko/20100101 Firefox/150.0',
  // Safari 26
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15',
  // Edge 148
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/148.0.3967.54 Safari/537.36 Edg/148.0.3967.54',
];

/// 最近一次豆瓣请求的时间戳（毫秒），用于节流 —— 对齐 lunatv 的
/// `lastRequestTime` / `MIN_REQUEST_INTERVAL = 500`。
int _doubanLastRequestMs = 0;

/// lunatv 的最小请求间隔。
const int _doubanMinIntervalMs = 500;

/// 节流**只在分类页链路显式开启**（调用方传 `enabled: true`）。
/// 首页首屏一次并发 4 个豆瓣请求（`home_screen.dart` 的 `Future.wait`），
/// 全局串行节流会让它们排成 4×500ms 以上 ⇒ 首屏明显变慢。

/// 按域名取随机延时区间 —— 逐字对齐 lunatv `getSmartDelay`。
({int min, int max}) _doubanSmartDelay(String url) {
  if (url.contains('m.douban.com')) return (min: 100, max: 400);
  if (url.contains('movie.douban.com')) return (min: 300, max: 800);
  return (min: 200, max: 500);
}

/// 豆瓣请求前的节流 + 随机延时 —— 对齐 lunatv `fetchDoubanData` 的前两步。
Future<void> _doubanThrottle(String url, {bool enabled = false}) async {
  if (!enabled) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  final elapsed = now - _doubanLastRequestMs;
  if (elapsed < _doubanMinIntervalMs) {
    await Future.delayed(Duration(milliseconds: _doubanMinIntervalMs - elapsed));
  }
  _doubanLastRequestMs = DateTime.now().millisecondsSinceEpoch;

  final d = _doubanSmartDelay(url);
  final delay = d.min + Random().nextInt(d.max - d.min + 1);
  await Future.delayed(Duration(milliseconds: delay));
}

/// 取随机 UA（每次请求换一条）—— 对齐 lunatv `getRandomUserAgent()`。
String _randomDoubanUserAgent() =>
    _doubanUserAgents[Random().nextInt(_doubanUserAgents.length)];

/// 🔴🔴🔴 2026-12-02：两个豆瓣热门来源**并行竞速**，取先成功者。
///
/// 【语义】
///   · 直连 `search_subjects` 成功且数据非空 ⇒ 返回它（**优先**，语义更准）。
///   · 直连失败 ⇒ 返回兜底 `recent_hot` 的结果（若其成功）。
///   · 两方都失败 ⇒ 返回 `null`，交由上层走 lunatv `/api/douban` 兜底。
///
/// 【为什么不是 `Future.any`】
///   `recent_hot` 兜底虽然覆盖面更广，但它走 `m.douban.com` 的 `rexxar` 接口，
///   数据语义与 `search_subjects` 的「热门/推荐」**不完全等价**
///   ⇒ 直连成功时应**优先用直连**。
///   但两者**同时发起** ⇒ 兜底不再被直连的失败「挡住」。
///
/// 【为什么这样能缩短首屏等待】
///   真机 hilog 2026-12-02 15:06:58.475→15:07:04.165：直连 `movie.douban.com`
///   整体失败后，`m.douban.com` 才开始连接 ⇒ 串行等「直连超时 + 兜底耗时」两段。
///   并行后只需等「最快的一个成功」⇒ 省掉整段失败直连的耗时。
///
/// 【公开原因】需要被单元测试直接覆盖（见 `test/douban_hot_race_test.dart`）。
Future<ApiResponse<List<DoubanMovie>>?> raceDoubanHotSources(
  Future<ApiResponse<List<DoubanMovie>>> direct,
  Future<ApiResponse<List<DoubanMovie>>> fallback, {
  Duration directGrace = const Duration(milliseconds: 1500),
}) async {
  // 两个来源**同时发起**（调用方已并行启动两个 Future），
  // 这里用「完成标记 + Future.any」把它们变成可竞速的「谁先完成谁先报」。
  final directC = Completer<ApiResponse<List<DoubanMovie>>>();
  final fallbackC = Completer<ApiResponse<List<DoubanMovie>>>();
  var directDone = false;

  direct.then(
    (r) {
      directDone = true;
      if (!directC.isCompleted) directC.complete(r);
    },
    onError: (Object e) {
      directDone = true;
      if (!directC.isCompleted) {
        directC.complete(
          ApiResponse<List<DoubanMovie>>.error('豆瓣热门直连异常: $e'),
        );
      }
    },
  );
  fallback.then(
    (r) {
      if (!fallbackC.isCompleted) fallbackC.complete(r);
    },
    onError: (Object e) {
      if (!fallbackC.isCompleted) {
        fallbackC.complete(
          ApiResponse<List<DoubanMovie>>.error('豆瓣 recent_hot 兜底异常: $e'),
        );
      }
    },
  );

  // 阶段 ①：直连先完成 ⇒ 若成功直接用；若失败，等兜底。
  // 阶段 ②：兜底先完成 ⇒ 给直连 [directGrace] 优先窗口；
  //           窗口内直连成功 ⇒ 用直连；否则采用兜底。
  final first = await Future.any<Object>([directC.future, fallbackC.future]);
  final directWon = identical(first, directC.future);

  if (directWon) {
    final directResult = await directC.future;
    if (directResult.success && (directResult.data ?? []).isNotEmpty) {
      return directResult;
    }
    // 直连失败 ⇒ 等兜底（它可能还在路上）。
    final fb = await fallbackC.future;
    if (fb.success && (fb.data ?? []).isNotEmpty) {
      return fb;
    }
    return null;
  }

  // 兜底先完成
  final fallbackResult = await fallbackC.future;
  if (!(fallbackResult.success && (fallbackResult.data ?? []).isNotEmpty)) {
    // 兜底也失败 ⇒ 仍等直连（万一它成功）。
    if (!directDone) {
      final directResult = await directC.future;
      if (directResult.success && (directResult.data ?? []).isNotEmpty) {
        return directResult;
      }
    }
    return null;
  }

  // 兜底成功 ⇒ 给直连一个优先窗口。
  if (!directDone) {
    try {
      final directResult = await directC.future.timeout(directGrace);
      if (directResult.success && (directResult.data ?? []).isNotEmpty) {
        return directResult;
      }
    } on TimeoutException {
      // 直连在这个窗口内没给出结果 ⇒ 采用兜底（它已经是可用的豆瓣数据）。
    }
  } else {
    final directResult = await directC.future;
    if (directResult.success && (directResult.data ?? []).isNotEmpty) {
      return directResult;
    }
  }
  return fallbackResult;
}

/// 判断一份豆瓣列表是否**全部没有年份**。
///
/// 🔴 2026-12-09：用于识别「search_subjects 直连结果」——
///   该接口不返回 year/pubdate/card_subtitle ⇒ 解析出的 year 全为空。
bool _allMissingYear(List<DoubanMovie> items) {
  if (items.isEmpty) return false;
  return items.every((e) => e.year.isEmpty);
}

class DoubanService {
  static final CacheService _cacheService = CacheService();
  static bool _cacheInitialized = false;
  static String? _uniqueOrigin;

  static String _getUniqueOrigin() {
    _uniqueOrigin ??= () {
      final random = Random();
      final domains = ['movie.douban.com', 'm.douban.com', 'www.douban.com'];
      final subdomains = ['app', 'mobile', 'client', 'api', 'web'];
      final baseDomain = domains[random.nextInt(domains.length)];
      final subdomain = subdomains[random.nextInt(subdomains.length)];
      final randomId = random.nextInt(9999).toString().padLeft(4, '0');
      return 'https://$subdomain$randomId.$baseDomain';
    }();
    return _uniqueOrigin!;
  }

  static Future<void> _initCache() async {
    if (!_cacheInitialized) {
      await _cacheService.init();
      _cacheInitialized = true;
    }
  }

  static Future<String> _baseUrl() async {
    final source = await UserDataService.getDoubanDataSource();
    switch (source) {
      case DoubanDataSource.cdnTencent:
        return 'https://m.douban.cmliussss.net';
      case DoubanDataSource.cdnAliyun:
        return 'https://m.douban.cmliussss.com';
      case DoubanDataSource.direct:
      case DoubanDataSource.corsProxy:
        return 'https://m.douban.com';
    }
  }

  static Future<String> _resolveUrl(String target) async {
    final source = await UserDataService.getDoubanDataSource();
    if (source == DoubanDataSource.corsProxy) {
      return 'https://ciao-cors.is-an.org/${Uri.encodeComponent(target)}';
    }
    return target;
  }

  static Future<Map<String, String>> _headers() async {
    final source = await UserDataService.getDoubanDataSource();
    final headers = Map<String, String>.from(doubanHeaders);
    // 🔴 2026-12-03：每次请求换一条真实浏览器 UA（对齐 lunatv `getRandomUserAgent()`）。
    headers['User-Agent'] = _randomDoubanUserAgent();
    if (source == DoubanDataSource.corsProxy) {
      headers['Origin'] = _getUniqueOrigin();
    }
    return headers;
  }

  static Future<ApiResponse<List<DoubanMovie>>> getCategoryData({
    required String kind,
    required String category,
    required String type,
    int pageLimit = 25,
    int page = 0,
  }) async {
    await _initCache();
    final cacheKey = _cacheService.generateDoubanCategoryCacheKey(
      kind: kind,
      category: category,
      type: type,
      pageLimit: pageLimit,
      page: page,
    );

    final cached = await _cacheService.get<List<DoubanMovie>>(
      cacheKey,
      (raw) => (raw as List<dynamic>)
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList(),
    );
    // 🔴 2026-12-03：**空缓存也要忽略**。
    //   修复前「空 items」被当成功写进了 24 小时缓存；用户升级后这些
    //   坏数据仍在磁盘上，若不跳过，分类页会继续空白一整天。
    // 🔴 2026-12-09：**全缺年份的缓存同样视为未命中**。
    if (cached != null &&
        cached.isNotEmpty &&
        !_allMissingYear(cached)) {
      return ApiResponse.success(cached);
    }

    final base = await _baseUrl();
    final queryParams = <String, String>{
      'start': '${page * pageLimit}',
      'limit': '$pageLimit',
    };

    // 豆瓣 recent_hot 始终使用独立的 category/type 查询参数
    if (category.isNotEmpty && category != '全部') {
      queryParams['category'] = category;
    }
    if (type.isNotEmpty && type != '全部') {
      queryParams['type'] = type;
    }

    var apiUrl = Uri.parse(
      '$base/rexxar/api/v2/subject/recent_hot/$kind',
    ).replace(queryParameters: queryParams).toString();
    apiUrl = await _resolveUrl(apiUrl);

    final items = await _fetchRecentHot(apiUrl, cacheKey);
    if (items != null && items.isNotEmpty) {
      return ApiResponse.success(items, statusCode: 200);
    }

    // 🔴 2026-12-03：movie 分支补 **search_subjects 兜底**（对齐 lunatv `/api/douban`）。
    //
    // 【为什么需要】`recent_hot` 对 movie 会因豆瓣风控返回 `200 + total=0`，
    //   而此前该空结果被当成 success 缓存 24 小时 ⇒ 分类页四个电影 tab
    //   「有页面、没数据、没海报」，且要等一天才可能恢复。
    //   lunatv 的 `/api/douban` 用的是 `movie.douban.com/j/search_subjects`，
    //   该接口在 `recent_hot` 空的时候仍然有数据。
    if (kind == 'movie') {
      final fallback = await _getMovieListFromSearchSubjects(
        tag: category,
        pageLimit: pageLimit,
        pageStart: page * pageLimit,
      );
      if (fallback != null && fallback.isNotEmpty) {
        // 🔴 2026-12-09：缺年份的兜底结果不写缓存（避免污染所有读方）。
        if (!_allMissingYear(fallback)) {
          await _cacheService.set(
            cacheKey,
            fallback.map((e) => e.toJson()).toList(),
            const Duration(hours: 24),
          );
        }
        return ApiResponse.success(fallback, statusCode: 200);
      }
    }

    // 空结果**绝不缓存**（否则坏数据会钉住 24 小时），并明确回报失败。
    return ApiResponse.error(
      '豆瓣分类数据为空: kind=$kind category=$category type=$type',
    );
  }

  /// 请求 `recent_hot` 并写缓存；返回 `null` 表示请求失败（与「空列表」区分）。
  static Future<List<DoubanMovie>?> _fetchRecentHot(
    String apiUrl,
    String cacheKey,
  ) async {
    try {
      // 分类页链路固定开启节流（首页不走这里）。
      await _doubanThrottle(apiUrl, enabled: true);
      final sw = Stopwatch()..start();
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 30));
      final elapsed = sw.elapsedMilliseconds;

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final total = data['total'];
        final items = DoubanResponse.fromJson(data).items;
        // 🔴 成功路径此前**完全无日志** ⇒ 无法判定「接口空了」还是「解析挂了」。
        WindowsLogger.log('DoubanService',
            ' recent_hot total=$total n=${items.length} 耗时 ${elapsed}ms URL=$apiUrl');
        if (items.isNotEmpty) {
          await _cacheService.set(
            cacheKey,
            items.map((e) => e.toJson()).toList(),
            const Duration(hours: 24),
          );
        }
        return items;
      }
      WindowsLogger.log('DoubanService',
          ' recent_hot HTTP ${response.statusCode} 耗时 ${elapsed}ms URL=$apiUrl');
      return null;
    } catch (e) {
      WindowsLogger.log('DoubanService', ' recent_hot 异常: $e URL=$apiUrl');
      return null;
    }
  }

  /// 电影列表兜底：`movie.douban.com/j/search_subjects`（**lunatv `/api/douban` 同源接口**）。
  ///
  /// 分类页四个电影 tab 的中文词（热门/最新/豆瓣高分/冷门佳片）在该接口里
  /// 正好是合法的 `tag`，因此可以直接透传；`sort` 固定 `recommend` 与 lunatv 一致。
  static Future<List<DoubanMovie>?> _getMovieListFromSearchSubjects({
    required String tag,
    required int pageLimit,
    required int pageStart,
  }) async {
    try {
      var apiUrl = Uri.parse(
        'https://movie.douban.com/j/search_subjects',
      ).replace(
        queryParameters: {
          'type': 'movie',
          'tag': tag.isEmpty ? '热门' : tag,
          'sort': 'recommend',
          'page_limit': '$pageLimit',
          'page_start': '$pageStart',
        },
      ).toString();
      apiUrl = await _resolveUrl(apiUrl);

      await _doubanThrottle(apiUrl, enabled: true);
      final sw = Stopwatch()..start();
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 15));
      final elapsed = sw.elapsedMilliseconds;

      if (response.statusCode != 200) {
        WindowsLogger.log('DoubanService',
            ' search_subjects HTTP ${response.statusCode} 耗时 ${elapsed}ms URL=$apiUrl');
        return null;
      }
      final data = json.decode(response.body) as Map<String, dynamic>;
      final subjects = data['subjects'] as List<dynamic>? ?? [];
      final items = subjects
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList();
      WindowsLogger.log('DoubanService',
          ' search_subjects n=${items.length} 耗时 ${elapsed}ms URL=$apiUrl');
      return items;
    } catch (e) {
      WindowsLogger.log('DoubanService', ' search_subjects 异常: $e');
      return null;
    }
  }

  /// 🔴🔴🔴 2026-12-02：两个豆瓣热门来源**并行竞速**，取先成功者。
  /// 实现见顶层函数 [raceDoubanHotSources]。
  static Future<ApiResponse<List<DoubanMovie>>?> _raceDoubanHot(
    Future<ApiResponse<List<DoubanMovie>>> direct,
    Future<ApiResponse<List<DoubanMovie>>> fallback,
  ) async {
    return raceDoubanHotSources(direct, fallback);
  }

  /// 通过 LunaTV 后端的 /api/douban 代理获取豆瓣“热门”数据。
  /// 后端实际调用的是 `https://movie.douban.com/j/search_subjects?sort=recommend`，
  /// 该接口返回的内容与豆瓣“热门”标签页一致，比 recent_hot 更准确。
  /// 当未配置服务器或代理失败时，自动回退到 [getCategoryData]（recent_hot）。
  static Future<ApiResponse<List<DoubanMovie>>> getHotDataFromServer({
    required String type,
    required String tag,
    int pageSize = 18,
    int pageStart = 0,
  }) async {
    await _initCache();
    final cacheKey = _cacheService.generateDoubanHotCacheKey(
      type: type,
      tag: tag,
      pageSize: pageSize,
      pageStart: pageStart,
    );

    final cached = await _cacheService.get<List<DoubanMovie>>(
      cacheKey,
      (raw) => (raw as List<dynamic>)
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList(),
    );
    // 🔴 2026-12-09：**全缺年份的缓存视为未命中**
    //   （旧版把 search_subjects 无年份结果写进缓存 ⇒ 首页全是「未知年份」）。
    if (cached != null && cached.isNotEmpty && !_allMissingYear(cached)) {
      return ApiResponse.success(cached);
    }

    // 🔴🔴🔴 2026-12-02：**豆瓣热门改为「本地直连豆瓣」，不再经过 lunatv**。
    //
    // 【用户要求（2026-12-02）】
    //   「豆瓣数据应该改为本地直连或本地使用代理，**不要经过 lunatv**。」
    //
    // 【为什么要改 —— 真机实锤：hilog 2026-12-02 08:16:42~08:17:01】
    //   08:16:42.854 [LunaTVService] 复用共享 HTTP 客户端   ← 4 栏热门在此开始
    //   08:17:01.026 [LunaTVService.search] 响应 200, bodyLength=1859596
    //   ⇒ 4 栏豆瓣热门经 lunatv 走了 **18.2 秒**才拿到（首屏主体内容）。
    //   而同一时刻服务器还在处理 `/api/detail`、`/api/search`（1.86MB），
    //   热门与详情**抢同一台源站** ⇒ 互相拖累。
    //
    // 【为什么本地直连更快 —— 同机 curl 实测（2026-12-02 08:5x）】
    //   movie.douban.com/j/search_subjects?type=movie&tag=热门&sort=recommend
    //     → code=200 total=0.37s size=5094       ← ★ 0.37 秒
    //   m.douban.com/rexxar/api/v2/subject/recent_hot/movie
    //     → code=200 total=0.26s size=14123      ← 0.26 秒
    //   m.douban.cmliussss.net/rexxar/...（腾讯 CDN 镜像）
    //     → code=200 total=5.45s                 ← 这个源很慢
    //   m.douban.cmliussss.com/...（阿里 CDN 镜像）
    //     → code=000（连不上）
    //   ⇒ 豆瓣**自己的域名**（movie.douban.com / m.douban.com）0.3 秒级，
    //     第三方 CDN 镜像反而更慢/不可用。
    //
    // 【新链路】
    //   ① **本地直连豆瓣** `movie.douban.com/j/search_subjects`
    //      （与 lunatv 后端同款接口，但**不经 lunatv**）
    //   ② 失败 → 本地 `recent_hot`（`_fallbackToRecentHot`，也是本地直连）
    //   ③ 仍失败 → 才走 lunatv `/api/douban`（**兜底**，保留以防豆瓣全挂）
    //
    // 【代理支持】沿用用户在设置里选的豆瓣数据源：
    //   · `corsProxy` ⇒ 走 `ciao-cors.is-an.org` CORS 代理（本地代理）
    //   · 其余 ⇒ 直连豆瓣（系统代理由 HttpClient 自动继承）
    //
    // 🔴🔴🔴 2026-12-02：**直连与 recent_hot 兜底改为「并行竞速」**。
    //
    // 【为什么】真机 hilog 2026-12-02 15:06:58~15:07:04 实锤：
    //   4 栏热门在 15:06:58.475 同时发出 → **15:07:04.165** 才出现
    //   `m.douban.com` 的连接 ⇒ 中间 **5.68 秒空档**。
    //   空档成因：直连 `movie.douban.com` 整体失败/超时，
    //   而 `recent_hot` 兜底是**串行**在直连之后才发起的
    //   ⇒ 首屏要等「直连超时 + 兜底耗时」**两段之和**。
    //
    // 【新语义】两个来源**同时**发起，谁先成功用谁；
    //   两个都失败才走 lunatv `/api/douban` 兜底。
    //   ⚠️ 用户要求「首页还是要等豆瓣数据」⇒ **不返回空、不提前渲染**，
    //      只是把「串行等两个」变成「并行等最快的一个」。
    //   ⇒ 首屏仍以豆瓣数据为准，但**少等一段失败请求的耗时**。
    final directFuture = _getHotDirectFromDouban(
      type: type,
      tag: tag,
      pageSize: pageSize,
      pageStart: pageStart,
    );
    final recentHotFuture = _fallbackToRecentHot(
      type: type,
      tag: tag,
      pageSize: pageSize,
      pageStart: pageStart,
    );
    final raced = await _raceDoubanHot(directFuture, recentHotFuture);
    if (raced != null) {
      final racedItems = raced.data ?? [];
      // 🔴🔴🔴 2026-12-09：**首页海报年代全部「未知」**（用户实测，全平台复现）。
      //
      // 【根因】豆瓣热门直连走 `movie.douban.com/j/search_subjects`，
      //   该接口**不返回 year / pubdate / card_subtitle** ⇒ 年份解析为空；
      //   而 `recent_hot` 的 `card_subtitle` 形如「2026 / 美国 / …」有年份
      //   ⇒ 分类页正常、首页异常。
      //
      // 【修法】结果整体缺年份时改用 recent_hot 那份；它也失败才保留原结果。
      if (racedItems.isNotEmpty && _allMissingYear(racedItems)) {
        final fb = await recentHotFuture;
        final fbItems = fb.data ?? [];
        if (fb.success && fbItems.isNotEmpty && !_allMissingYear(fbItems)) {
          WindowsLogger.log('DoubanService',
              ' 豆瓣热门直连结果无年份，改用 recent_hot（${fbItems.length} 条，含年份）');
          return fb;
        }
      }
      return raced;
    }

    final serverUrl = await UserDataService.getServerUrl() ??
        await UserDataService.getBackupServerUrl();
    if (serverUrl.trim().isEmpty) {
      return ApiResponse.error('豆瓣热门：直连与 recent_hot 兜底均失败');
    }

    final base = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final apiUrl = Uri.parse('$base/api/douban')
        .replace(
          queryParameters: {
            'type': type,
            'tag': tag,
            'pageSize': pageSize.toString(),
            'pageStart': pageStart.toString(),
          },
        )
        .toString();

    try {
      // 🔴 2026-11-07：首页偶发「整栏加载不出来（黑块）」。
      // 【根因】/api/douban 偶发超时或返回非 200，而这里**只请求一次**；
      //   失败即直接走 fallback，fallback 再失败就返回空列表 ⇒ 该栏整栏空白。
      // 【修法】原请求最多尝试 2 次（间隔 500ms），仍失败再走 fallback。
      http.Response? lastResponse;
      Object? lastError;
      // 🔴🔴🔴 2026-12-02：**改用 LunaTVService 的共享 HTTP 客户端**。
      //
      // 【真机实锤：hilog 2026-12-02 08:16:42~08:17:01】
      //   08:16:42.854 [LunaTVService] 复用共享 HTTP 客户端   ← 4 个热门请求在此开始
      //   08:17:01.026 [LunaTVService.search] 响应 200, bodyLength=1859596
      //   ⇒ 4 栏豆瓣热门走了 **18.2 秒**才拿到数据（首屏主体内容）。
      //
      // 【根因】原代码用顶层 `http.get(...)` —— Dart 的顶层函数**每次调用都新建
      //   一个 HttpClient**，用完即弃 ⇒
      //     ① 每次都要重新 DNS 解析（真机实测 1.42 秒/次）；
      //     ② 每次都要重新 TCP + TLS 握手；
      //     ③ 完全没有连接池 ⇒ 4 栏 = 4 次完整握手。
      //   而 App 明明已经有一个配置好 DNS 偏好、带长连接的共享客户端。
      //
      // 【修法】复用 `LunaTVService.createApiClient()`（共享 + 连接池 + DNS 缓存）。
      //   · 共享客户端已配置好 IPv4/IPv6 偏好、证书绕过、代理设置；
      //   · 连接池复用 ⇒ 4 栏只握手 1 次；
      //   · DNS 结果命中缓存（5 分钟）⇒ 只解析 1 次。
      final apiClient = await LunaTVService.createApiClient();
      for (int attempt = 0; attempt < 2; attempt++) {
        if (attempt > 0) {
          await Future.delayed(const Duration(milliseconds: 500));
        }
        try {
          final resp = await apiClient
              .get(Uri.parse(apiUrl), headers: await _headers())
              .timeout(const Duration(seconds: 15));
          lastResponse = resp;
          if (resp.statusCode == 200) break;
        } catch (e) {
          lastError = e;
          lastResponse = null;
        }
      }
      if (lastError != null) {
        print('豆瓣热门请求失败（已重试 2 次）: $lastError');
      }
      final response = lastResponse;

      if (response != null && response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final listData = data['list'] as List<dynamic>? ?? [];
        final items = listData
            .map((item) => DoubanMovie.fromJson(item as Map<String, dynamic>))
            .toList();
        await _cacheService.set(
          cacheKey,
          items.map((e) => e.toJson()).toList(),
          const Duration(hours: 24),
        );
        return ApiResponse.success(items, statusCode: response.statusCode);
      }
      return await _fallbackToRecentHot(
        type: type,
        tag: tag,
        pageSize: pageSize,
        pageStart: pageStart,
      );
    } catch (e) {
      return await _fallbackToRecentHot(
        type: type,
        tag: tag,
        pageSize: pageSize,
        pageStart: pageStart,
      );
    }
  }

  /// 🔴🔴🔴 2026-12-02：**本地直连豆瓣**获取「热门」数据（不经 lunatv）。
  ///
  /// 【接口】`https://movie.douban.com/j/search_subjects`
  ///   `?type={movie|tv}&tag={热门|综艺|日本动画}&sort=recommend
  ///     &page_limit={n}&page_start={n}`
  ///   —— 与 lunatv 后端 `/api/douban` **同款接口**，只是**不经过 lunatv**。
  ///
  /// 【为什么用 `movie.douban.com` 而不是 `m.douban.com`】
  ///   · `m.douban.com/j/search_subjects` 实测 **404**（该路径只在 web 域名下有）；
  ///   · `m.douban.com/rexxar/api/v2/...`（recent_hot）可用，但那是**另一套榜单**
  ///     （按类型聚合的「最近热门」），与「热门/综艺/日本动画」标签不完全等价；
  ///   · 实测 `movie.douban.com/j/search_subjects` 直连 **0.37 秒**。
  ///
  /// 【代理】沿用设置里的豆瓣数据源：`corsProxy` 走本地 CORS 代理，
  ///   其余直连（系统代理由 HttpClient 自动继承）。
  ///
  /// 【失败语义】返回 `ApiResponse.error`（不抛异常）⇒ 上层自动走下一级兜底。
  static Future<ApiResponse<List<DoubanMovie>>> _getHotDirectFromDouban({
    required String type,
    required String tag,
    required int pageSize,
    required int pageStart,
  }) async {
    try {
      var apiUrl = Uri.parse(
        'https://movie.douban.com/j/search_subjects',
      ).replace(
        queryParameters: {
          'type': type,
          'tag': tag,
          'sort': 'recommend',
          'page_limit': pageSize.toString(),
          'page_start': pageStart.toString(),
        },
      ).toString();
      apiUrl = await _resolveUrl(apiUrl);

      // 🔴🔴🔴 2026-12-02：豆瓣数据**本地直连**，走共享客户端
      //   （连接池 + DNS 缓存；顶层 http.get 每次都新建 HttpClient ⇒ 每次重新握手）。
      //
      // 【可观测性】🔴 2026-12-02：此前**成功路径完全无日志** ⇒ 从 hilog 无法
      //   判定「直连到底成功没有」，只能靠「有没有出现 m.douban.com」反推失败。
      //   现补一条统一日志：**URL + 状态码 + 条数 + 耗时**（成功与失败都打）。
      final sw = Stopwatch()..start();
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 8));
      final elapsedMs = sw.elapsedMilliseconds;
      if (response.statusCode != 200) {
        WindowsLogger.log('DoubanService',
            ' 豆瓣热门直连 HTTP ${response.statusCode}，耗时 ${elapsedMs}ms，URL=$apiUrl');
        return ApiResponse.error(
          '豆瓣热门直连失败: ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }
      final data = json.decode(response.body) as Map<String, dynamic>;
      final subjects = data['subjects'] as List<dynamic>? ?? [];
      final items = subjects
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList();
      if (items.isEmpty) {
        WindowsLogger.log('DoubanService',
            ' 豆瓣热门直连返回空，耗时 ${elapsedMs}ms，URL=$apiUrl');
        return ApiResponse.error('豆瓣热门直连返回空');
      }
      WindowsLogger.log('DoubanService',
          ' 豆瓣热门直连成功 ${items.length} 条，耗时 ${elapsedMs}ms，URL=$apiUrl');
      return ApiResponse.success(items, statusCode: response.statusCode);
    } catch (e) {
      WindowsLogger.log('DoubanService', ' 豆瓣热门直连异常: $e');
      return ApiResponse.error('豆瓣热门直连异常: $e');
    }
  }

  static Future<ApiResponse<List<DoubanMovie>>> _fallbackToRecentHot({
    required String type,
    required String tag,
    required int pageSize,
    required int pageStart,
  }) async {
    final mapping = _hotTagToRecentHot(type: type, tag: tag);
    return getCategoryData(
      kind: mapping.kind,
      category: mapping.category,
      type: mapping.type,
      pageLimit: pageSize,
      page: pageStart ~/ pageSize,
    );
  }

  static ({String kind, String category, String type}) _hotTagToRecentHot({
    required String type,
    required String tag,
  }) {
    if (type == 'movie') {
      return (kind: 'movie', category: '热门', type: '全部');
    }
    if (tag == '综艺') {
      return (kind: 'tv', category: 'show', type: 'show');
    }
    if (tag == '日本动画' || tag == '动画') {
      return (kind: 'tv', category: '热门', type: 'tv_animation');
    }
    // 电视剧默认
    return (kind: 'tv', category: '最近热门', type: 'tv');
  }

  static Future<ApiResponse<List<DoubanMovie>>> getHotMovies({
    int pageLimit = 18,
    int page = 0,
  }) async {
    return getHotDataFromServer(
      type: 'movie',
      tag: '热门',
      pageSize: pageLimit,
      pageStart: page * pageLimit,
    );
  }

  static Future<ApiResponse<List<DoubanMovie>>> getHotTvShows({
    int pageLimit = 18,
    int page = 0,
  }) async {
    return getHotDataFromServer(
      type: 'tv',
      tag: '热门',
      pageSize: pageLimit,
      pageStart: page * pageLimit,
    );
  }

  static Future<ApiResponse<List<DoubanMovie>>> getHotShows({
    int pageLimit = 18,
    int page = 0,
  }) async {
    return getHotDataFromServer(
      type: 'tv',
      tag: '综艺',
      pageSize: pageLimit,
      pageStart: page * pageLimit,
    );
  }

  static Future<ApiResponse<List<DoubanMovie>>> getHotAnimes({
    int pageLimit = 18,
    int page = 0,
  }) async {
    return getHotDataFromServer(
      type: 'tv',
      tag: '日本动画',
      pageSize: pageLimit,
      pageStart: page * pageLimit,
    );
  }

  static Future<ApiResponse<List<DoubanMovie>>> fetchRecommends({
    required DoubanRecommendsParams params,
  }) async {
    await _initCache();
    final cacheKey = _cacheService.generateDoubanRecommendsCacheKey(
      kind: params.kind,
      category: params.category,
      format: params.format,
      region: params.region,
      year: params.year,
      platform: params.platform,
      sort: params.sort,
      label: params.label,
      pageLimit: params.pageLimit,
      page: params.page,
    );

    final cached = await _cacheService.get<List<DoubanMovie>>(
      cacheKey,
      (raw) => (raw as List<dynamic>)
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList(),
    );
    if (cached != null) return ApiResponse.success(cached);

    String category = params.category == 'all' ? '' : params.category;
    String format = params.format == 'all' ? '' : params.format;
    String region = params.region == 'all' ? '' : params.region;
    String year = params.year == 'all' ? '' : params.year;
    String platform = params.platform == 'all' ? '' : params.platform;
    String label = params.label == 'all' ? '' : params.label;
    // 排序参数：T=综合排序，U=近期热度，R=首映/首播时间，S=高分优先
    String sort = params.sort == 'all' ? '' : params.sort;

    // 动漫分类特殊处理：当分类是地区名称时，将其作为地区筛选
    final regions = [
      '中国大陆',
      '美国',
      '日本',
      '韩国',
      '中国香港',
      '中国台湾',
      '英国',
      '法国',
      '德国',
    ];
    if (format == '动画' && regions.contains(category)) {
      // 动漫分类下，把地区名称从category移到region
      region = category;
      category = '';
    }

    final selectedCategories = <String, dynamic>{};
    if (category.isNotEmpty) selectedCategories['类型'] = category;
    if (format.isNotEmpty) selectedCategories['形式'] = format;
    if (region.isNotEmpty) selectedCategories['地区'] = region;

    final tags = <String>[];
    if (category.isNotEmpty) tags.add(category);
    if (format.isNotEmpty) tags.add(format);
    if (label.isNotEmpty) tags.add(label);
    if (region.isNotEmpty) tags.add(region);
    if (year.isNotEmpty) tags.add(year);
    if (platform.isNotEmpty) tags.add(platform);

    final base = await _baseUrl();
    final queryParams = <String, String>{
      'refresh': '0',
      'start': (params.page * params.pageLimit).toString(),
      'count': params.pageLimit.toString(),
      'selected_categories': json.encode(selectedCategories),
      'uncollect': 'false',
      'score_range': '0,10',
      'tags': tags.join(','),
    };
    if (sort.isNotEmpty) queryParams['sort'] = sort;

    var apiUrl = Uri.parse(
      '$base/rexxar/api/v2/${params.kind}/recommend',
    ).replace(queryParameters: queryParams).toString();
    apiUrl = await _resolveUrl(apiUrl);

    try {
      // 🔴🔴🔴 2026-12-02：豆瓣数据**本地直连**，走共享客户端
      //   （连接池 + DNS 缓存；顶层 http.get 每次都新建 HttpClient ⇒ 每次重新握手）。
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final itemsData = data['items'] as List<dynamic>? ?? [];
        final items = itemsData
            .where((item) => item['type'] == 'movie' || item['type'] == 'tv')
            .map((item) => DoubanMovie.fromJson(item as Map<String, dynamic>))
            .toList();
        await _cacheService.set(
          cacheKey,
          items.map((e) => e.toJson()).toList(),
          const Duration(hours: 24),
        );
        return ApiResponse.success(items, statusCode: response.statusCode);
      }
      return ApiResponse.error(
        '获取豆瓣推荐失败: ${response.statusCode}',
        statusCode: response.statusCode,
      );
    } catch (e) {
      return ApiResponse.error('豆瓣推荐请求异常: $e');
    }
  }

  static Future<ApiResponse<DoubanMovieDetails>> getDetails({
    required String doubanId,
  }) async {
    await _initCache();
    final cacheKey = _cacheService.generateDoubanDetailsCacheKey(
      doubanId: doubanId,
    );

    final cached = await _cacheService.get<DoubanMovieDetails>(
      cacheKey,
      (raw) => DoubanMovieDetails.fromJson(raw as Map<String, dynamic>),
    );
    if (cached != null && cached.title.trim().isNotEmpty) {
      return ApiResponse.success(cached);
    }
    if (cached != null) await _cacheService.delete(cacheKey);

    final base = await _baseUrl();
    var apiUrl = '$base/rexxar/api/v2/subject/$doubanId';
    apiUrl = await _resolveUrl(apiUrl);

    try {
      // 🔴🔴🔴 2026-12-02：豆瓣数据**本地直连**，走共享客户端
      //   （连接池 + DNS 缓存；顶层 http.get 每次都新建 HttpClient ⇒ 每次重新握手）。
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data is! Map<String, dynamic>) {
          return ApiResponse.error('豆瓣详情数据格式错误');
        }
        final details = DoubanMovieDetails.fromJson(data);
        if (details.title.trim().isEmpty) {
          return ApiResponse.error('豆瓣详情数据解析为空');
        }
        await _cacheService.set(
          cacheKey,
          details.toJson(),
          const Duration(days: 3),
        );
        return ApiResponse.success(details, statusCode: response.statusCode);
      }
      return ApiResponse.error(
        '获取豆瓣详情失败: ${response.statusCode}',
        statusCode: response.statusCode,
      );
    } catch (e) {
      return ApiResponse.error('豆瓣详情请求异常: $e');
    }
  }

  static Future<ApiResponse<List<DoubanMovie>>> search({
    required String keyword,
    int limit = 10,
  }) async {
    await _initCache();
    final cacheKey = _cacheService.generateDoubanSearchCacheKey(
      keyword: keyword,
      limit: limit,
    );

    final cached = await _cacheService.get<List<DoubanMovie>>(
      cacheKey,
      (raw) => (raw as List<dynamic>)
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList(),
    );
    if (cached != null) return ApiResponse.success(cached);

    final base = await _baseUrl();
    var apiUrl =
        '$base/rexxar/api/v2/search?q=${Uri.encodeComponent(keyword)}&count=$limit';
    apiUrl = await _resolveUrl(apiUrl);

    try {
      // 🔴🔴🔴 2026-12-02：豆瓣数据**本地直连**，走共享客户端
      //   （连接池 + DNS 缓存；顶层 http.get 每次都新建 HttpClient ⇒ 每次重新握手）。
      final response = await (await LunaTVService.createApiClient())
          .get(Uri.parse(apiUrl), headers: await _headers())
          .timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final data = json.decode(response.body) as Map<String, dynamic>;
        final itemsData = data['items'] as List<dynamic>? ?? [];
        final items = itemsData
            .where((item) => item['type'] == 'movie' || item['type'] == 'tv')
            .map((item) => DoubanMovie.fromJson(item as Map<String, dynamic>))
            .toList();
        await _cacheService.set(
          cacheKey,
          items.map((e) => e.toJson()).toList(),
          const Duration(minutes: 30),
        );
        return ApiResponse.success(items, statusCode: response.statusCode);
      }
      return ApiResponse.error(
        '豆瓣搜索失败: ${response.statusCode}',
        statusCode: response.statusCode,
      );
    } catch (e) {
      return ApiResponse.error('豆瓣搜索异常: $e');
    }
  }
}
