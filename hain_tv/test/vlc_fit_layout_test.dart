import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vlc_player/vlc_player.dart';

/// 🔴 2026-11-21：VLC 画面适配（黑边）回归测试。
///
/// 【背景】用户实测：Windows 上 VLC 两侧一直有黑边。
/// 【根因】插件旧实现用 `Center(FittedBox(fit, SizedBox(videoSize)))`，
///   而 Flutter 的 `RenderFittedBox.performLayout()` 会把 FittedBox 自身
///   **收缩到子控件的宽高比** ⇒ `cover` 与 `contain` 结果完全相同
///   ⇒ `cover` 永远不裁切 ⇒ 永远 letterbox。
/// 【修复】改为显式计算目标矩形（`computeVlcFitRect`）+ `ClipRect` 裁切。
///
/// 【真机数据】1586x866 的视频区 + 1920x1090 的画面（比例 1.761）
///   · contain ⇒ 1525x866 ⇒ 左右各 30px 黑边（与用户截图里的黑边宽度一致）
///   · cover   ⇒ 1586x901 ⇒ 上下各裁 17px，**左右无黑边**
void main() {
  const Size videoSize = Size(1920, 1090); // 真机日志：VLC 上报 1920x1090
  const Size boxSize = Size(1586, 866); // 播放器视频区

  group('computeVlcFitRect 适配数学', () {
    test('contain：完整放入区域，宽高比不变', () {
      final rect = computeVlcFitRect(videoSize, boxSize, VlcVideoFit.contain);
      expect(rect.width, lessThanOrEqualTo(boxSize.width));
      expect(rect.height, lessThanOrEqualTo(boxSize.height));
      // 宽高比必须与源一致（无拉伸变形）
      expect(rect.width / rect.height, closeTo(1920 / 1090, 0.001));
      // 真机预期：1525x866
      expect(rect.width, closeTo(1525, 1));
      expect(rect.height, closeTo(866, 1));
    });

    test('cover：盖满区域（两侧不留黑边），宽高比不变', () {
      final rect = computeVlcFitRect(videoSize, boxSize, VlcVideoFit.cover);
      expect(rect.width, greaterThanOrEqualTo(boxSize.width));
      expect(rect.height, greaterThanOrEqualTo(boxSize.height));
      expect(rect.width / rect.height, closeTo(1920 / 1090, 0.001));
      // 真机预期：1586x901（宽正好铺满，高度略溢出被裁切）
      expect(rect.width, closeTo(1586, 1));
      expect(rect.height, closeTo(901, 1));
    });

    test('cover 与 contain 结果不同（旧实现下两者相同）', () {
      final cover = computeVlcFitRect(videoSize, boxSize, VlcVideoFit.cover);
      final contain =
          computeVlcFitRect(videoSize, boxSize, VlcVideoFit.contain);
      expect(cover.width, isNot(closeTo(contain.width, 0.5)));
    });

    test('none：原始尺寸，不缩放', () {
      final rect = computeVlcFitRect(videoSize, boxSize, VlcVideoFit.none);
      expect(rect.width, 1920);
      expect(rect.height, 1090);
    });

    test('fill：铺满区域（允许变形）', () {
      final rect = computeVlcFitRect(videoSize, boxSize, VlcVideoFit.fill);
      expect(rect.width, boxSize.width);
      expect(rect.height, boxSize.height);
    });

    test('更宽的源（如 21:9）在 16:9 区域下 cover 会左右溢出', () {
      final rect =
          computeVlcFitRect(const Size(2560, 1080), boxSize, VlcVideoFit.cover);
      expect(rect.width, greaterThan(boxSize.width));
      expect(rect.height, closeTo(boxSize.height, 0.5));
    });
  });

  group('buildVlcFittedVideo 控件布局', () {
    Future<Size> textureSize(WidgetTester tester, VlcVideoFit fit) async {
      // 用真机尺寸（1586x866）渲染，而不是测试默认的 800x600。
      tester.view.physicalSize = const Size(1586, 866);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: boxSize.width,
                height: boxSize.height,
                child: buildVlcFittedVideo(
                  textureId: 1,
                  videoSize: videoSize,
                  fit: fit,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final box = tester.renderObject<RenderBox>(find.byType(Texture));
      return box.size;
    }

    testWidgets('cover：纹理铺满整个视频区（无左右黑边）', (tester) async {
      final size = await textureSize(tester, VlcVideoFit.cover);
      expect(size.width, greaterThanOrEqualTo(boxSize.width));
      expect(size.height, greaterThanOrEqualTo(boxSize.height));
    });

    testWidgets('contain：纹理完整落在视频区内（留黑边）', (tester) async {
      final size = await textureSize(tester, VlcVideoFit.contain);
      expect(size.width, lessThan(boxSize.width));
      expect(size.height, lessThanOrEqualTo(boxSize.height));
    });

    testWidgets('cover 下纹理居中且溢出部分被裁掉', (tester) async {
      tester.view.physicalSize = const Size(1586, 866);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: boxSize.width,
                height: boxSize.height,
                child: buildVlcFittedVideo(
                  textureId: 1,
                  videoSize: videoSize,
                  fit: VlcVideoFit.cover,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      // 裁切层存在 ⇒ 超出部分不会画到视频区外
      expect(find.byType(ClipRect), findsWidgets);
      final textureBox = tester.renderObject<RenderBox>(find.byType(Texture));
      // cover ⇒ 纹理宽 = 1586（铺满），高 = 901（溢出 35px 被裁切）
      expect(textureBox.size.width, closeTo(1586, 1));
      expect(textureBox.size.height, closeTo(901, 1));
    });
  });
}
