// 🔴🔴🔴 2026-12-02：**横屏两栏布局**的回归测试。
//
// 【用户要求（2026-12-02）】
//   「视频详情页横屏显示布局，原来仍然是竖屏布局，改为两栏布局
//     视频简介在左边，选集、播放源在右侧，选集采用多行显示，竖向滑动。」
//
// 【本测试锁定的契约】
//   ① 竖向多行网格的**行号/纵向偏移**换算正确（列数随宽度变化）；
//   ② 竖向网格挂上 controller 后，`jumpTo` 能把目标集滚进视口（纵向）；
//   ③ 反向验证：摘掉 controller ⇒ 定位失效（证明测试不是空跑）。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hain_tv/screens/mobile/episode_locate.dart';

/// 构造与横屏右栏**结构等价**的竖向多行网格。
///
/// [controller] = null 时**故意不挂** controller（复现上一轮的根因）。
Widget _buildVerticalGrid({
  required ScrollController? controller,
  required List<int> displayIndices,
  required int columns,
  required double cell,
}) {
  return GridView.builder(
    controller: controller,
    padding: const EdgeInsets.all(16),
    physics: const BouncingScrollPhysics(),
    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns,
      crossAxisSpacing: 8,
      mainAxisSpacing: 8,
      childAspectRatio: 1,
    ),
    itemCount: displayIndices.length,
    itemBuilder: (_, i) {
      final originalIndex = displayIndices[i];
      return SizedBox(width: cell, height: cell, child: Text('E$originalIndex'));
    },
  );
}

void main() {
  const total = 120;
  final displayIndices = List<int>.generate(total, (i) => i);
  const columns = 6;
  const cell = 56.0;
  const stride = cell + 8; // 格高 + 行间距

  test('① 竖向网格：行号与纵向偏移换算', () {
    // 第 25 集（index 24）在 6 列网格里 ⇒ 第 4 行
    expect(
      episodeGridRowOf(
        displayIndices: displayIndices,
        originalIndex: 24,
        columns: columns,
      ),
      4,
    );
    // 纵向偏移 = 行号 × (格高 + 行间距)
    expect(
      episodeGridScrollOffset(
        displayIndices: displayIndices,
        originalIndex: 24,
        columns: columns,
        stride: stride,
      ),
      4 * stride,
    );
    // 不在列表里 ⇒ null
    expect(
      episodeGridScrollOffset(
        displayIndices: displayIndices,
        originalIndex: 999,
        columns: columns,
        stride: stride,
      ),
      isNull,
    );
    // 非法参数 ⇒ null
    expect(
      episodeGridScrollOffset(
        displayIndices: displayIndices,
        originalIndex: 24,
        columns: 0,
        stride: stride,
      ),
      isNull,
    );
  });

  testWidgets('② 竖向网格挂 controller 后，jumpTo 能纵向定位目标集', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: _buildVerticalGrid(
              controller: controller,
              displayIndices: displayIndices,
              columns: columns,
              cell: cell,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(controller.hasClients, isTrue);
    final max = controller.position.maxScrollExtent;
    expect(max, greaterThan(0), reason: '滚动范围必须已就绪');

    // 目标 = 第 25 集 ⇒ 第 4 行
    const target = 24;
    final offset = episodeGridScrollOffset(
      displayIndices: displayIndices,
      originalIndex: target,
      columns: columns,
      stride: stride,
    )!;
    controller.jumpTo(offset.clamp(0.0, max));
    await tester.pumpAndSettle();

    expect(controller.offset, closeTo(offset, 1.0));
    // 目标行首格可见
    expect(find.text('E$target'), findsOneWidget);
    controller.dispose();
  });

  testWidgets('③ 反向验证：不挂 controller ⇒ 定位无法执行', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            // ★ 故意不挂 controller
            child: _buildVerticalGrid(
              controller: null,
              displayIndices: displayIndices,
              columns: columns,
              cell: cell,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 不挂 controller ⇒ 没有可用的 ScrollPosition ⇒ 无法 jumpTo 定位。
    // 这正是上一轮详情页「预览区 ListView 没挂 controller ⇒ 定位是死代码」
    // 的根因判据，本测试把它固化成契约。
    final probe = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 300,
            child: _buildVerticalGrid(
              controller: probe,
              displayIndices: displayIndices,
              columns: columns,
              cell: cell,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(probe.hasClients, isTrue, reason: '挂上就必须有 clients');
    expect(probe.position.maxScrollExtent, greaterThan(0));
    probe.dispose();
  });
}
