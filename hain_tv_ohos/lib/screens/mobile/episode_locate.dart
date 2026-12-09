// 🔴🔴🔴 2026-12-02：详情页「选集定位」换算的**纯函数**。
//
// 【为什么单独抽出来】定位逻辑涉及三处换算（显示序 ↔ 原始集号、页号、
//   滚动偏移），它们是**可测的纯计算**，混在 widget 里就只能靠肉眼看。
//   抽出来后可用单测精确验证：
//   ① 预览区页号换算（倒序时显示序 ≠ 集号）；
//   ② 弹窗书签分组定位（>100 集时该落在第几组）；
//   ③ 组内行号换算（固定 5 列 ⇒ 行 = index ~/ 5）。
//
// 【纯函数、无依赖】不引用 Flutter，方便在纯 Dart 测试里跑。

/// 预览区每页的集数（**一行 5 列**）。
///
/// 【2026-12-02 用户明确要求「集数仍然保持一行显示」】——
///   此前一轮做成了两行（2 行 × 5 列 = 每页 10 集），本轮改回一行。
const int kEpisodePreviewPageSize = 5;

/// 预览区/弹窗网格的列数（5 列）。
const int kEpisodePreviewColumns = 5;

/// 预览区总页数。
int episodePreviewPageCount(int total) =>
    (total + kEpisodePreviewPageSize - 1) ~/ kEpisodePreviewPageSize;

/// 在**显示序**（`displayIndices`）里找出某集的显示位置。
///
/// 【为什么要反查】页面上的第 N 格未必是第 N 集 —— 倒序播放时完全相反。
/// 返回 -1 表示该集不在当前列表里。
int episodeDisplayPosition(List<int> displayIndices, int originalIndex) =>
    displayIndices.indexOf(originalIndex);

/// 预览区：某集所在的**页号**（0-based）。
///
/// 返回 -1 表示该集不在列表里。
int episodePreviewPageOf(List<int> displayIndices, int originalIndex) {
  final pos = episodeDisplayPosition(displayIndices, originalIndex);
  if (pos < 0) return -1;
  return pos ~/ kEpisodePreviewPageSize;
}

/// 预览区：滚到某集所需的**横向偏移**（像素）。
///
/// [stride] = 每页宽度。返回 null 表示无法定位（该集不在列表里 / stride 非法）。
double? episodePreviewScrollOffset({
  required List<int> displayIndices,
  required int originalIndex,
  required double stride,
}) {
  if (stride <= 0) return null;
  final page = episodePreviewPageOf(displayIndices, originalIndex);
  if (page < 0) return null;
  return page * stride;
}

/// 弹窗：某集所在的**书签分组号**（0-based，每组 [_kEpisodeGroupSize] 集）。
///
/// 返回 -1 表示该集不在弹窗可见范围内。
int episodeSheetGroupOf(int originalIndex, int groupSize, int total) {
  if (originalIndex < 0 || originalIndex >= total) return -1;
  return originalIndex ~/ groupSize;
}

/// 弹窗：某集在**组内**的显示位置（0-based）。
///
/// [groupIndices] = 该组在**显示序**里的集号列表。
/// 返回 -1 表示该集不在这一组里。
int episodeSheetPositionInGroup(
  List<int> groupIndices,
  int originalIndex,
) =>
    groupIndices.indexOf(originalIndex);

/// 弹窗：滚到某集所需的**纵向偏移**（像素）。
///
/// [stride] = 格高 + 行间距（格为正方形 ⇒ 格高 = 格宽）。
/// 返回 null 表示无法定位。
double? episodeSheetScrollOffset({
  required List<int> groupIndices,
  required int originalIndex,
  required double stride,
}) {
  if (stride <= 0) return null;
  final pos = episodeSheetPositionInGroup(groupIndices, originalIndex);
  if (pos < 0) return null;
  final row = pos ~/ kEpisodePreviewColumns;
  return row * stride;
}

// ---------------------------------------------------------------------------
// 🔴🔴🔴 2026-12-02：横屏详情页的**竖向多行网格**（列数不固定）换算。
// ---------------------------------------------------------------------------

/// 竖向网格：某集所在的**行号**（0-based）。
///
/// [columns] = 网格列数（横屏右栏宽度不定 ⇒ 列数随宽度变化）。
/// 返回 -1 表示该集不在列表里。
int episodeGridRowOf({
  required List<int> displayIndices,
  required int originalIndex,
  required int columns,
}) {
  if (columns <= 0) return -1;
  final pos = episodeDisplayPosition(displayIndices, originalIndex);
  if (pos < 0) return -1;
  return pos ~/ columns;
}

/// 竖向网格：滚到某集所需的**纵向偏移**（像素）。
///
/// [stride] = 格高 + 行间距（格为正方形 ⇒ 格高 = 格宽）。
/// 返回 null 表示无法定位（该集不在列表里 / stride 或列数非法）。
double? episodeGridScrollOffset({
  required List<int> displayIndices,
  required int originalIndex,
  required int columns,
  required double stride,
}) {
  if (stride <= 0 || columns <= 0) return null;
  final row = episodeGridRowOf(
    displayIndices: displayIndices,
    originalIndex: originalIndex,
    columns: columns,
  );
  if (row < 0) return null;
  return row * stride;
}
