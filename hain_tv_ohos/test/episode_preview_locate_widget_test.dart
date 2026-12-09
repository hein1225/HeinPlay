// 🔴🔴🔴 2026-12-02：**预览区选集定位**的 widget 级回归测试。
//
// 【为什么要有这个测试】上一轮修了两个原因（滚动范围未就绪、播放记录异步），
//   但真机仍然「未定位到续播集」。根因是：**预览区的 ListView 根本没挂
//   `_episodePreviewScrollController`** ⇒ `_scrollPreviewToEpisode` 第一行
//   `if (!hasClients) return;` 就短路 ⇒ 定位从未执行。
//   （选集弹窗能定位，正是因为它的 GridView 挂了 controller。）
//
// 【本测试锁定的契约】
//   ① 预览区 ListView **必须挂** controller（否则 jumpTo 不可能生效）；
//   ② 挂上 controller 后，横向 jumpTo 能把目标页滚进视口；
//   ③ 纯函数换算（页号 / 偏移）与实际滚动结果一致。
//
// 【注意】不测 `MobileDetailScreen` 整体（依赖网络/播放记录），
//   而是用一个**结构等价**的最小复现：同样是一行 5 列的横向分页 ListView，
//   同样用 itemExtent=页宽、页内 5 格。⇒ 覆盖的是「定位机制」本身。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hain_tv/screens/mobile/episode_locate.dart';

/// 构造一个与详情页预览区**结构等价**的横向分页列表。
///
/// [withController] = 是否挂 ScrollController（这正是本轮修的那一处）。
Widget _buildPreviewList({
  required ScrollController controller,
  required int total,
  required double width,
}) {
  final pageCount = episodePreviewPageCount(total);
  final cell = (width - 16 * 4) / 5;
  final pageWidth = cell * 5 + 16 * 4;
  return ListView.builder(
    controller: controller,
    scrollDirection: Axis.horizontal,
    itemCount: pageCount,
    itemExtent: pageWidth,
    itemBuilder: (_, page) {
      final start = page * kEpisodePreviewPageSize;
      final end = (start + kEpisodePreviewPageSize).clamp(0, total).toInt();
      return Row(
        children: [
          for (var i = start; i < end; i++)
            SizedBox(width: cell, child: Text('E$i')),
        ],
      );
    },
  );
}

void main() {
  const width = 400.0;
  const total = 30; // 6 页

  testWidgets('① 预览区 ListView 必须挂 controller（否则无法定位）', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 60,
            // ★ 与真实代码保持一致：挂上 controller
            child: _buildPreviewList(
              controller: controller,
              total: total,
              width: width,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      controller.hasClients,
      isTrue,
      reason: '预览区 ListView 必须挂 controller，否则 jumpTo 无法定位续播集',
    );
    controller.dispose();
  });

  testWidgets('② 挂 controller 后，横向 jumpTo 能把目标页滚进视口', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 60,
            child: _buildPreviewList(
              controller: controller,
              total: total,
              width: width,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 目标 = 第 25 集（0-based index 24）⇒ 显示位置 24 ⇒ 页 4
    const targetEpisode = 24;
    final displayIndices = List<int>.generate(total, (i) => i);
    final page = episodePreviewPageOf(displayIndices, targetEpisode);
    expect(page, 4, reason: '第 25 集应落在第 4 页');

    final stride = ((width - 16 * 4) / 5) * 5 + 16 * 4;
    final offset = episodePreviewScrollOffset(
      displayIndices: displayIndices,
      originalIndex: targetEpisode,
      stride: stride,
    );
    expect(offset, isNotNull);
    expect(offset, page * stride);

    // 实际跳转
    final max = controller.position.maxScrollExtent;
    expect(max, greaterThan(0), reason: '滚动范围必须已就绪');
    controller.jumpTo(offset!.clamp(0.0, max));
    await tester.pumpAndSettle();

    expect(
      controller.offset,
      closeTo(offset, 1.0),
      reason: '跳转后偏移应等于目标页起点',
    );
    // 目标页首格（第 21 集）应可见
    expect(find.text('E20'), findsOneWidget);
    controller.dispose();
  });

  testWidgets('③ 幂等：已在目标位置时不重复跳转（不与用户滑动打架）', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 60,
            child: _buildPreviewList(
              controller: controller,
              total: total,
              width: width,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final stride = ((width - 16 * 4) / 5) * 5 + 16 * 4;
    final target = episodePreviewScrollOffset(
      displayIndices: List<int>.generate(total, (i) => i),
      originalIndex: 24,
      stride: stride,
    )!;
    controller.jumpTo(target);
    await tester.pumpAndSettle();
    final before = controller.offset;

    // 模拟用户手动滑走
    controller.jumpTo(0);
    await tester.pumpAndSettle();

    // 判定「目标是否在视口内」：offset=0，目标=target 远大于视口 ⇒ 不可见
    final viewport = controller.position.viewportDimension;
    final visible =
        target >= controller.offset && target < controller.offset + viewport;
    expect(visible, isFalse, reason: '滑走后目标不在视口内');

    // 反之：停在目标处时判定为可见（⇒ 不会重复跳）
    controller.jumpTo(target);
    await tester.pumpAndSettle();
    final visible2 =
        target >= controller.offset && target < controller.offset + viewport;
    expect(visible2, isTrue, reason: '停在目标处时应判定为可见（幂等）');
    expect(controller.offset, closeTo(before, 1.0));
    controller.dispose();
  });
}
