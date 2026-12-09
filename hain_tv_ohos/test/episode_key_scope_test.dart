// 🔴🔴🔴 2026-12-02：详情页选集「查看更多」弹窗导致页面集数区刷新（Duplicate GlobalKey）。
//
// 【原缺陷】detail_screen.dart 的 `_buildEpisodeCell` 用
//   `_episodeKeys.putIfAbsent(originalIndex, () => GlobalKey())`
// 作为 key，而 `_episodeKeys` 的键**只有 originalIndex** ⇒
//   页面预览区（`_kEpisodePreviewMax = 10` 个）与
//   弹窗区（最多 100 个）拿到**同一批 GlobalKey**
// ⇒ 同一帧内出现两个相同 GlobalKey 的 widget
// ⇒ Flutter 抛 "Duplicate GlobalKey detected"
// ⇒ 整棵子树重建 ⇒ **打开弹窗时页面原本显示的集数会重新刷新一遍**
//   （用户 2026-12-02 实测反馈）。
//
// 【修法】key 加**作用域前缀**：预览区 `preview-<idx>`、弹窗区 `sheet-<idx>`，
//   两个区域各自独立 ⇒ 同帧并存也不会撞 key。
//
// 【本测试】复刻该 widget 结构，断言：
//   ① 修复后的形态（带作用域）**不抛** 框架错误；
//   ② 修复前的形态（共享同一 GlobalKey）**确实会抛** —— 证明根因判断正确。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 复刻详情页「预览区 + 弹窗区」的结构。
///
/// [useSharedGlobalKey] = true  → 修复前：两个区域共用同一批 GlobalKey；
/// [useSharedGlobalKey] = false → 修复后：每个区域用自己的 key 作用域。
class _EpisodePage extends StatefulWidget {
  const _EpisodePage({
    required this.indices,
    required this.useSharedGlobalKey,
    super.key,
  });

  final List<int> indices;
  final bool useSharedGlobalKey;

  @override
  State<_EpisodePage> createState() => _EpisodePageState();
}

class _EpisodePageState extends State<_EpisodePage> {
  /// 修复前：两个区域共享的同一批 GlobalKey（对应 `_episodeKeys`）。
  final Map<int, GlobalKey> _shared = <int, GlobalKey>{};

  /// 一行集数格子（对应 `_buildEpisodeCell`）。
  Widget _cell(int i, String scope) {
    return SizedBox(
      key: widget.useSharedGlobalKey
          ? _shared.putIfAbsent(i, () => GlobalKey())
          : ValueKey('$scope-$i'),
      width: 40,
      height: 40,
      child: Text('$i'),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // 页面预览区（非弹窗）
        Wrap(children: [for (final i in widget.indices) _cell(i, 'preview')]),
        const SizedBox(height: 8),
        // 弹窗区（「查看更多」打开后挂载）
        Wrap(children: [for (final i in widget.indices) _cell(i, 'sheet')]),
      ],
    );
  }
}

void main() {
  group('B. 选集弹窗 GlobalKey 作用域隔离', () {
    testWidgets('修复后：预览区与弹窗区同帧并存不抛框架错误', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: _EpisodePage(
              indices: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9],
              useSharedGlobalKey: false,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('0'), findsNWidgets(2),
          reason: '预览区与弹窗区各有一个「0」');
    });

    testWidgets('修复前：共享 GlobalKey 确实抛 DuplicateGlobalKeyError（根因坐实）',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: _EpisodePage(
              indices: [0, 1, 2, 3],
              useSharedGlobalKey: true,
            ),
          ),
        ),
      );
      await tester.pump();

      // ★ 复现成功 ⇒ 说明「共用 GlobalKey」就是「打开弹窗时页面集数刷新」的根因。
      final err = tester.takeException();
      expect(err, isNotNull);
      expect('$err', contains('Duplicate GlobalKey'));
    });
  });
}
