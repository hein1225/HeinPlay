// 🔴🔴🔴 2026-12-02：验证「详情页选集定位到续播集」的三项要求。
//
// ① 预览区能滑动查看**所有**集（不再只显示前 10 集）；
// ② 有播放记录时，预览区自动定位到续播的那一集；
// ③ 选集弹窗打开时也定位到续播的那一集（含 >100 集时的书签分组）。
//
// 换算逻辑抽在 [episode_locate.dart]（纯函数），这里精确验证它。
import 'package:flutter_test/flutter_test.dart';

import 'package:hain_tv/screens/mobile/episode_locate.dart';

void main() {
  group('① 预览区页数换算', () {
    test('少于一页 ⇒ 1 页', () {
      expect(episodePreviewPageCount(1), 1);
      expect(episodePreviewPageCount(5), 1);
    });

    test('超过 5 集 ⇒ 按 5 集/页分页（**一行 5 列**）', () {
      // 2026-12-02 用户明确要求「集数仍然保持一行显示」⇒ 每页 5 集。
      expect(episodePreviewPageCount(6), 2);
      expect(episodePreviewPageCount(10), 2);
      expect(episodePreviewPageCount(11), 3);
      expect(episodePreviewPageCount(1000), 200);
    });

    test('空列表 ⇒ 0 页（不崩）', () {
      expect(episodePreviewPageCount(0), 0);
    });
  });

  group('② 预览区定位到续播集', () {
    test('正序：第 1 集在第 0 页', () {
      final display = List<int>.generate(100, (i) => i);
      expect(episodePreviewPageOf(display, 0), 0);
      expect(episodePreviewPageOf(display, 4), 0);
      expect(episodePreviewPageOf(display, 5), 1);
      expect(episodePreviewPageOf(display, 99), 19);
    });

    test('倒序：第 1 集在最后一页（显示序 ≠ 集号）', () {
      final display = List<int>.generate(100, (i) => i).reversed.toList();
      // display[0] = 99（集号最大），display[99] = 0（集号最小）
      expect(episodePreviewPageOf(display, 99), 0);
      expect(episodePreviewPageOf(display, 0), 19);
      expect(episodePreviewPageOf(display, 50), 9);
    });

    test('偏移 = 页号 × 页宽', () {
      final display = List<int>.generate(100, (i) => i);
      expect(
        episodePreviewScrollOffset(
          displayIndices: display,
          originalIndex: 35,
          stride: 320,
        ),
        7 * 320.0,
      );
    });

    test('不在列表里的集 ⇒ null（不崩、不误跳）', () {
      final display = List<int>.generate(10, (i) => i);
      expect(
        episodePreviewScrollOffset(
          displayIndices: display,
          originalIndex: 99,
          stride: 320,
        ),
        isNull,
      );
    });

    test('stride 非法 ⇒ null', () {
      final display = List<int>.generate(10, (i) => i);
      expect(
        episodePreviewScrollOffset(
          displayIndices: display,
          originalIndex: 3,
          stride: 0,
        ),
        isNull,
      );
    });
  });

  group('③ 弹窗定位到续播集', () {
    test('≤100 集 ⇒ 落在第 0 组', () {
      expect(episodeSheetGroupOf(0, 100, 100), 0);
      expect(episodeSheetGroupOf(99, 100, 100), 0);
    });

    test('>100 集 ⇒ 落在续播集所在的书签组', () {
      expect(episodeSheetGroupOf(100, 100, 300), 1);
      expect(episodeSheetGroupOf(250, 100, 300), 2);
      expect(episodeSheetGroupOf(299, 100, 300), 2);
    });

    test('越界的集 ⇒ -1（不定位）', () {
      expect(episodeSheetGroupOf(-1, 100, 300), -1);
      expect(episodeSheetGroupOf(300, 100, 300), -1);
    });

    test('组内位置与纵向偏移（固定 5 列 ⇒ 行 = index ~/ 5）', () {
      final group = List<int>.generate(100, (i) => i);
      expect(episodeSheetPositionInGroup(group, 42), 42);
      // 第 42 个 ⇒ 第 8 行（42 ~/ 5）⇒ 偏移 = 8 × stride
      expect(
        episodeSheetScrollOffset(
          groupIndices: group,
          originalIndex: 42,
          stride: 60,
        ),
        8 * 60.0,
      );
    });

    test('该集不在本组 ⇒ null（切组时不误跳）', () {
      final group = List<int>.generate(50, (i) => i + 100);
      expect(
        episodeSheetScrollOffset(
          groupIndices: group,
          originalIndex: 5,
          stride: 60,
        ),
        isNull,
      );
    });
  });
}
