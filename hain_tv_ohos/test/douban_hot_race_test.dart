// 🔴🔴🔴 2026-12-02：豆瓣热门「直连 vs recent_hot 兜底」并行竞速。
//
// 【背景】真机 hilog 2026-12-02 15:06:58.475→15:07:04.165：
//   4 栏热门同时发出 → 5.68 秒后 `m.douban.com` 才开始连接
//   ⇒ 直连失败与兜底是**串行**的 ⇒ 首屏要等两段耗时之和。
//
// 【修法】两者**同时发起**，直连优先，失败才用兜底。
//   ⚠️ 用户要求「首页还是要等豆瓣数据」⇒ 不返回空、不提前渲染。

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/models/api_response.dart';
import 'package:hain_tv/models/douban_movie.dart';
import 'package:hain_tv/services/douban_service.dart';

ApiResponse<List<DoubanMovie>> _ok(String tag) => ApiResponse.success([
      DoubanMovie(
        id: '1',
        title: tag,
        poster: '',
        rate: '8.0',
        year: '2026',
      ),
    ]);

ApiResponse<List<DoubanMovie>> _err(String msg) =>
    ApiResponse<List<DoubanMovie>>.error(msg);

void main() {
  group('C. 豆瓣热门并行竞速', () {
    test('直连成功 ⇒ 用直连结果（即使兜底更快到达也不换）', () async {
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 100),
        () => _ok('direct'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 10),
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r?.success, isTrue);
      expect(r?.data?.first.title, 'direct');
    });

    test('直连失败 ⇒ 用兜底结果', () async {
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 10),
        () => _err('直连挂了'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 100),
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r?.success, isTrue);
      expect(r?.data?.first.title, 'fallback');
    });

    test('直连抛异常 ⇒ 不炸，用兜底结果', () async {
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 10),
        () => throw Exception('连接超时'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 50),
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r?.success, isTrue);
      expect(r?.data?.first.title, 'fallback');
    });

    test('兜底也抛异常 ⇒ 返回 null（交由上层走 lunatv 兜底）', () async {
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 10),
        () => _err('直连挂了'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 20),
        () => throw Exception('兜底也挂了'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r, isNull);
    });

    test('直连返回空列表 ⇒ 视为失败，转兜底', () async {
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 10),
        () => ApiResponse<List<DoubanMovie>>.success(const []),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 30),
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r?.success, isTrue);
      expect(r?.data?.first.title, 'fallback');
    });

    test('★ 真机场景：直连慢且失败（5.68s 级）⇒ 不必等它到底', () async {
      // 真机场景：直连 movie.douban.com 5.68 秒后失败，兜底 m.douban.com 0.3 秒成功。
      //   串行 ⇒ 5.98 秒；并行 + 1.5s 优先窗口 ⇒ 约 1.8 秒。
      const directDelay = Duration(milliseconds: 3000);
      const fallbackDelay = Duration(milliseconds: 50);
      final sw = Stopwatch()..start();
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        directDelay,
        () => _err('直连超时'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        fallbackDelay,
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      sw.stop();
      expect(r?.success, isTrue);
      expect(r?.data?.first.title, 'fallback');
      // 串行会是 3050ms；并行（兜底 + 1.5s 优先窗口）应 ≈ 1550ms。
      expect(sw.elapsedMilliseconds, lessThan(2200),
          reason: '并行后不应等直连的 3000ms 失败');
      // 且仍必须晚于「兜底 + 优先窗口」——证明直连确实被给予了优先机会。
      expect(sw.elapsedMilliseconds, greaterThan(1400));
    });

    test('★ 直连慢但最终成功 ⇒ 优先窗口内拿到直连结果', () async {
      // 直连 800ms 后成功（比优先窗口短）⇒ 必须用直连，不能用兜底。
      final direct = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 800),
        () => _ok('direct'),
      );
      final fallback = Future<ApiResponse<List<DoubanMovie>>>.delayed(
        const Duration(milliseconds: 50),
        () => _ok('fallback'),
      );
      final r = await raceDoubanHotSources(direct, fallback);
      expect(r?.data?.first.title, 'direct');
    });
  });
}
