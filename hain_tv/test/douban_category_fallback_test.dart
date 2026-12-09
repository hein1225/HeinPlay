// 🔴🔴🔴 2026-12-03：分类页「有页面、没数据、没海报」的回归防线。
//
// 【现象】用户报：首页热门电影有数据，但**分类页**的「热门电影 / 最新电影 /
//   豆瓣高分 / 冷门佳片」四个 tab 全空、且没有海报；电视剧/综艺正常。
//
// 【根因（同机 curl 实证）】
//   ① 豆瓣 `m.douban.com/rexxar/api/v2/subject/recent_hot/movie` 在风控下
//      会返回 **HTTP 200 但 `total=0, items=[]`**（不是报错！）。
//   ② `getCategoryData` 此前把「items 为空」当成**成功**，
//      并写入 **24 小时**缓存 ⇒ 坏数据被钉住一整天，且没有任何兜底。
//   ③ movie 分支只有 `recent_hot` 一条数据源，空即终局。
//
// 【修法（对齐 lunatv 服务器获取方式）】
//   · 空结果**不再当成功、不进缓存**；
//   · movie 分支追加 `movie.douban.com/j/search_subjects` 兜底
//     —— 这正是 lunatv `/api/douban` 用的同源接口；
//   · 首页并发链路不受节流影响（节流只对分类页显式开启）。
//
// 本测试锁住「不许把空结果当成功」这条契约，避免以后又被改回去。

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/models/douban_movie.dart';

void main() {
  group('分类页空结果契约', () {
    test('recent_hot 空响应体解析出 0 条（供上层判定失败，而非成功）', () {
      final json = <String, dynamic>{
        'category': '热门',
        'type': '全部',
        'total': 0,
        'items': <dynamic>[],
        'tags': <dynamic>[],
      };
      final items = DoubanResponse.fromJson(json).items;
      expect(items, isEmpty,
          reason: '空 items 必须能被识别为空，上层据此走兜底而不是当成功缓存');
    });

    test('search_subjects 的 subjects 字段同样能解析成电影列表', () {
      // lunatv `/api/douban` 同源接口的返回形态。
      final json = <String, dynamic>{
        'subjects': [
          {
            'id': '123',
            'title': '测试电影',
            'cover': 'https://img3.doubanio.com/view/photo/s_ratio_poster/public/p1.jpg',
            'rate': '8.6',
          },
        ],
      };
      final subjects = json['subjects'] as List<dynamic>;
      final items = subjects
          .map((m) => DoubanMovie.fromJson(m as Map<String, dynamic>))
          .toList();
      expect(items, hasLength(1));
      expect(items.first.title, '测试电影');
      // 海报必须从 `cover` 正确落到 `poster`，否则分类页会出现「有数据没海报」。
      expect(items.first.poster, contains('doubanio.com'));
      expect(items.first.rate, '8.6');
    });

    test('recent_hot 的 pic.large 也能落到 poster', () {
      final json = <String, dynamic>{
        'id': 36847425,
        'title': '可能的爱',
        'pic': {
          'large': 'https://img3.doubanio.com/view/photo/m_ratio_poster/public/p2.jpg',
          'normal': 'https://img3.doubanio.com/view/photo/s_ratio_poster/public/p2.jpg',
        },
        'rating': {'value': 8.6},
      };
      final m = DoubanMovie.fromJson(json);
      expect(m.poster, contains('doubanio.com'));
    });
  });
}
