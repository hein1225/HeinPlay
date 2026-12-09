import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'vlc_player_controller.dart';
import 'vlc_player_controller_internals.dart';
import 'vlc_player_value.dart';

const String _viewType = 'plugins.lingjhf.com/vlc_player/view';

/// How video should be fitted inside the `VlcPlayer` widget bounds.
enum VlcVideoFit {
  /// Preserve the video aspect ratio and show the full frame.
  contain,

  /// Preserve the video aspect ratio and cover the full widget bounds.
  cover,

  /// Stretch the video to fill the widget bounds.
  fill,

  /// Render the video at its natural decoded size when available.
  none,
}

/// Widget that hosts the native VLC video output.
///
/// The widget creates a platform view on Android, iOS, and macOS, and a
/// texture-backed player on Windows and Linux. The owning widget should dispose
/// the [controller] when playback is no longer needed.
class VlcPlayer extends StatefulWidget {
  /// Creates a VLC player widget controlled by [controller].
  const VlcPlayer({
    super.key,
    required this.controller,
    this.backgroundColor = Colors.black,
    this.fit = VlcVideoFit.contain,
  });

  /// Controller used to load media, control playback, and observe state.
  final VlcPlayerController controller;

  /// Background color shown behind the native video output.
  final Color backgroundColor;

  /// How video should be fitted inside this widget.
  final VlcVideoFit fit;

  @override
  State<VlcPlayer> createState() => _VlcPlayerState();
}

class _VlcPlayerState extends State<VlcPlayer> {
  Future<int>? _textureId;
  int _textureGeneration = 0;
  bool _isDisposed = false;

  @override
  void initState() {
    super.initState();
    if (_usesTexturePlayer) {
      _textureId = _attachTexturePlayer(widget.controller);
    }
  }

  @override
  void didUpdateWidget(VlcPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) {
      return;
    }

    if (_usesTexturePlayer) {
      _textureId = _attachTexturePlayer(widget.controller);
      unawaited(_detachPlayer(oldWidget.controller));
    } else {
      unawaited(_detachPlayer(oldWidget.controller));
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _textureGeneration++;
    unawaited(_detachPlayer(widget.controller));
    super.dispose();
  }

  bool get _usesTexturePlayer {
    return defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return ColoredBox(
        color: widget.backgroundColor,
        child: AndroidView(
          key: ValueKey<String>(_platformViewKey),
          viewType: _viewType,
          creationParams: <String, Object?>{
            'options': widget.controller.options,
            'fit': widget.fit.name,
          },
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _handlePlatformViewCreated,
        ),
      );
    }

    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return ColoredBox(
        color: widget.backgroundColor,
        child: UiKitView(
          key: ValueKey<String>(_platformViewKey),
          viewType: _viewType,
          creationParams: <String, Object?>{
            'options': widget.controller.options,
            'fit': widget.fit.name,
          },
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _handlePlatformViewCreated,
        ),
      );
    }

    if (_usesTexturePlayer) {
      return ColoredBox(
        color: widget.backgroundColor,
        child: FutureBuilder<int>(
          future: _textureId,
          builder: (context, snapshot) {
            final textureId = snapshot.data;
            if (textureId != null) {
              return ValueListenableBuilder<VlcPlayerValue>(
                valueListenable: widget.controller,
                builder: (context, value, child) {
                  return _fitTexture(textureId, value.videoSize);
                },
              );
            }
            if (snapshot.hasError) {
              return Center(
                child: Text(
                  snapshot.error.toString(),
                  textAlign: TextAlign.center,
                ),
              );
            }
            return const Center(child: CircularProgressIndicator());
          },
        ),
      );
    }

    if (defaultTargetPlatform != TargetPlatform.macOS) {
      return ColoredBox(
        color: widget.backgroundColor,
        child: const Center(
          child: Text(
            'vlc_player currently supports Android, iOS, macOS, Windows and Linux only.',
          ),
        ),
      );
    }

    return ColoredBox(
      color: widget.backgroundColor,
      child: AppKitView(
        key: ValueKey<String>(_platformViewKey),
        viewType: _viewType,
        creationParams: <String, Object?>{
          'options': widget.controller.options,
          'fit': widget.fit.name,
        },
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: _handlePlatformViewCreated,
      ),
    );
  }

  void _handlePlatformViewCreated(int viewId) {
    unawaited(_attachPlatformView(widget.controller, viewId));
  }

  String get _platformViewKey {
    return '${identityHashCode(widget.controller)}-${widget.fit.name}';
  }

  Future<int> _attachTexturePlayer(VlcPlayerController controller) async {
    final generation = ++_textureGeneration;
    final textureId = await _attachTextureBackedPlayer(controller);
    if (_isDisposed ||
        generation != _textureGeneration ||
        widget.controller != controller) {
      await _detachPlayer(controller);
    }
    return textureId;
  }

  Future<void> _attachPlatformView(VlcPlayerController controller, int viewId) {
    return (controller as VlcPlayerControllerInternals).attach(viewId);
  }

  Future<int> _attachTextureBackedPlayer(VlcPlayerController controller) {
    return (controller as VlcPlayerControllerInternals).attachTexturePlayer();
  }

  Future<void> _detachPlayer(VlcPlayerController controller) {
    return (controller as VlcPlayerControllerInternals).detach();
  }

  /// 按 [widget.fit] 把纹理放进可用区域。
  ///
  /// 🔴 2026-11-21 修复「VLC 两侧黑边」。
  ///
  /// 【旧实现的问题】
  /// 旧代码是 `Center(FittedBox(fit, SizedBox(videoSize)))`：
  /// Flutter 的 `RenderFittedBox.performLayout()` 会把 **FittedBox 自身收缩到
  /// 子控件的宽高比**（`constraints.constrainSizeAndAttemptToPreserveAspectRatio`），
  /// 于是 `BoxFit.cover` 与 `BoxFit.contain` 算出的框**完全一样大**
  /// （实测 1586x866 容器 + 1920x1090 画面，两者都是 800x454），
  /// `cover` 永远不会裁切 ⇒ 画面永远被 letterbox ⇒ 左右各留一条黑边。
  ///
  /// 【新实现的做法】
  /// 不再用 FittedBox 做适配，而是自己算目标矩形（见 [computeVlcFitRect]）：
  /// · contain ⇒ 目标矩形完整落在区域内（留黑边，比例正确）；
  /// · cover   ⇒ 目标矩形**盖满**区域，多出部分由 `ClipRect` 裁掉（无黑边）；
  /// · none    ⇒ 按解码原始尺寸居中；
  /// 目标矩形的宽高比始终等于源画面比例 ⇒ 无拉伸变形。
  Widget _fitTexture(int textureId, Size? videoSize) {
    return buildVlcFittedVideo(
      textureId: textureId,
      videoSize: videoSize,
      fit: widget.fit,
    );
  }
}

/// 🔴 2026-11-21：按 [fit] 计算 [source] 在 [box] 内的显示矩形。
///
/// 目标矩形的宽高比**始终等于**源画面比例（不拉伸变形）：
/// · [VlcVideoFit.contain] ⇒ 完整放入 [box]（四周留黑边）；
/// · [VlcVideoFit.cover]   ⇒ 盖满 [box]（超出部分由调用方裁切，无黑边）；
/// · [VlcVideoFit.none]    ⇒ 原始尺寸（不缩放）。
///
/// 例：1586x866 的窗口 + 1920x1090 的画面（比例 1.761）
/// · contain ⇒ 1525x866（左右各留 30px 黑边）
/// · cover   ⇒ 1586x901（上下各裁 17px，无黑边）
Rect computeVlcFitRect(Size source, Size box, VlcVideoFit fit) {
  if (source.width <= 0 || source.height <= 0) {
    return Rect.fromLTWH(0, 0, box.width, box.height);
  }
  if (fit == VlcVideoFit.none) {
    return Rect.fromLTWH(0, 0, source.width, source.height);
  }
  if (fit == VlcVideoFit.fill) {
    return Rect.fromLTWH(0, 0, box.width, box.height);
  }

  final sourceRatio = source.width / source.height;
  final boxRatio = box.width / box.height;
  if (box.width <= 0 || box.height <= 0) {
    return Rect.fromLTWH(0, 0, source.width, source.height);
  }

  double targetWidth;
  double targetHeight;
  if (fit == VlcVideoFit.cover) {
    // 盖满：按较大比例放大，超出部分裁切。
    if (sourceRatio > boxRatio) {
      targetHeight = box.height;
      targetWidth = box.height * sourceRatio;
    } else {
      targetWidth = box.width;
      targetHeight = box.width / sourceRatio;
    }
  } else {
    // contain：完整放入区域内。
    if (sourceRatio > boxRatio) {
      targetWidth = box.width;
      targetHeight = box.width / sourceRatio;
    } else {
      targetHeight = box.height;
      targetWidth = box.height * sourceRatio;
    }
  }
  return Rect.fromLTWH(0, 0, targetWidth, targetHeight);
}

/// 🔴 2026-11-21：把 VLC 纹理按 [fit] 放进可用区域的控件（供 [VlcPlayer] 使用）。
///
/// 单独抽成顶层函数是为了**可测试**（回归测试见
/// `hain_tv/test/vlc_fit_layout_test.dart`）。
Widget buildVlcFittedVideo({
  required int textureId,
  required Size? videoSize,
  required VlcVideoFit fit,
}) {
  final texture = Texture(textureId: textureId);
  final size = videoSize;
  if (fit == VlcVideoFit.fill || size == null) {
    return SizedBox.expand(child: texture);
  }

  return LayoutBuilder(
    builder: (context, constraints) {
      final double boxWidth =
          constraints.hasBoundedWidth ? constraints.maxWidth : 0;
      final double boxHeight =
          constraints.hasBoundedHeight ? constraints.maxHeight : 0;
      if (boxWidth <= 0 || boxHeight <= 0) {
        // 无界约束（例如放进滚动视图）⇒ 退回原始尺寸，不做任何缩放。
        return Center(
          child: SizedBox(width: size.width, height: size.height, child: texture),
        );
      }

      final target = computeVlcFitRect(
        size,
        Size(boxWidth, boxHeight),
        fit,
      );

      // 🔴 用 OverflowBox 而不是 SizedBox 承载目标矩形：
      //   SizedBox 的紧约束会被**父约束裁剪**（width 1057 会被压回 800），
      //   于是 cover 变成「拉伸填满」而不是「放大裁切」。
      //   OverflowBox 允许子控件超出父约束 ⇒ 目标矩形保持原始比例，
      //   超出部分由外层 ClipRect 裁掉 ⇒ 铺满且不变形。
      return ClipRect(
        child: OverflowBox(
          alignment: Alignment.center,
          minWidth: target.width,
          maxWidth: target.width,
          minHeight: target.height,
          maxHeight: target.height,
          child: SizedBox(
            width: target.width,
            height: target.height,
            child: texture,
          ),
        ),
      );
    },
  );
}
