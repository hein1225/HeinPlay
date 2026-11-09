import 'package:flutter/material.dart';

import '../../theme.dart';

/// 🔴 2026-11-04（1.4.2 · F3）「从手机顶部传输过去」过场特效。
///
/// 播放页点击「分享到 TV」并发送成功后播放本动画（约 1.2s），
/// 随后手机端自动退回视频详情页。
///
/// 【实现】自绘一条从屏幕底部向顶部推进的「上传光带」，
///   顶部是电视图标，底部是手机图标，光带扫过即完成"传输"。
class CastTransferOverlay extends StatefulWidget {
  final String title;

  const CastTransferOverlay({super.key, this.title = ''});

  @override
  State<CastTransferOverlay> createState() => _CastTransferOverlayState();
}

class _CastTransferOverlayState extends State<CastTransferOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  @override
  void initState() {
    super.initState();
    _controller.forward().whenComplete(() {
      // 动画播完自动关闭（由调用方在 await 之后做「退回详情页」）。
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Material(
        color: Colors.black.withValues(alpha: 0.72),
        child: Stack(
          children: [
            Center(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, _) {
                  final t = _controller.value;
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.tv,
                        size: 44,
                        color: AppColors.primary,
                      ),
                      const SizedBox(height: AppSpacing.md),
                      SizedBox(
                        width: 160,
                        height: 6,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: t,
                            backgroundColor: Colors.white24,
                            valueColor: const AlwaysStoppedAnimation(
                              AppColors.primary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      Text(
                        '正在传输到电视…',
                        style: const TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 14,
                          color: Colors.white,
                        ),
                      ),
                      if (widget.title.isNotEmpty) ...[
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: 'NotoSansSC',
                            fontSize: 12,
                            color: Colors.white70,
                          ),
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
            // 上传光带：从底部手机图标向顶部电视图标推进。
            Positioned.fill(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, _) {
                  final t = _controller.value;
                  return Align(
                    alignment: Alignment(0, -1 + 1.72 * t),
                    child: Container(
                      width: 120,
                      height: 3,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            AppColors.primary.withValues(alpha: 0),
                            AppColors.primary,
                          ],
                        ),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
