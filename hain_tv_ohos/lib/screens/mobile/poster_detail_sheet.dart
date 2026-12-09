import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:hain_tv/models/douban_movie.dart';
import 'package:hain_tv/services/bangumi_service.dart';
import 'package:hain_tv/services/hain_tv_cache_manager.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/common/tech_loading_indicator.dart';

/// 完整海报详情浮层。
///
/// 【用途】在视频详情页点击「沉浸式背景海报」后打开：
///   - 完整（不裁切）的大海报；
///   - 豆瓣简介、导演、演员、类型等完整信息；
///   - 「选集」功能键，点击后**向下展开**选集面板，再次点击**向下收起隐藏**。
///
/// 【动画】面板使用单 AnimationController 驱动高度 + 透明度，
///   展开时从顶部向下生长，收起时向下滑出（不是简单 crossFade）。
class PosterDetailSheet extends StatefulWidget {
  const PosterDetailSheet({
    super.key,
    required this.title,
    required this.posterUrl,
    required this.details,
    required this.episodeTitles,
    required this.selectedEpisodeIndex,
    required this.onPlayEpisode,
    this.onClose,
  });

  final String title;
  final String posterUrl;
  final DoubanMovieDetails? details;

  /// 选集标题列表（顺序与实际剧集一致）。
  final List<String> episodeTitles;

  /// 当前选中的集索引。
  final int selectedEpisodeIndex;

  /// 点击某一集时回调（由详情页负责起播）。
  final ValueChanged<int> onPlayEpisode;

  final VoidCallback? onClose;

  @override
  State<PosterDetailSheet> createState() => _PosterDetailSheetState();
}

class _PosterDetailSheetState extends State<PosterDetailSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _panelController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
  );

  late final Animation<double> _panelAnimation = CurvedAnimation(
    parent: _panelController,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  bool _panelOpen = false;

  @override
  void dispose() {
    _panelController.dispose();
    super.dispose();
  }

  void _togglePanel() {
    setState(() {
      _panelOpen = !_panelOpen;
      if (_panelOpen) {
        _panelController.forward();
      } else {
        _panelController.reverse();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xE60A0A0F),
        body: Stack(
          children: [
            // 背景：海报放大 + 模糊 + 暗色渐变，保证沉浸感
            Positioned.fill(child: _buildBackdrop()),
            SafeArea(
              child: Column(
                children: [
                  Expanded(
                    child: CustomScrollView(
                      slivers: [
                        SliverToBoxAdapter(child: _buildPosterBlock()),
                        SliverToBoxAdapter(child: _buildInfoBlock()),
                        SliverToBoxAdapter(child: _buildActionRow()),
                        // 选集面板（向下展开/收起）
                        SliverToBoxAdapter(child: _buildEpisodePanel()),
                        const SliverToBoxAdapter(child: SizedBox(height: 24)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            // 顶部返回 / 关闭
            Positioned(
              left: 14,
              top: MediaQuery.paddingOf(context).top + 10,
              child: _buildCircleButton(
                icon: Icons.arrow_back_ios_new,
                onTap: () {
                  if (widget.onClose != null) {
                    widget.onClose!();
                  } else {
                    Navigator.of(context).maybePop();
                  }
                },
              ),
            ),
            // 底部悬浮功能键条（选集 / 立即播放）
            Positioned(
              left: 12,
              right: 12,
              bottom: MediaQuery.paddingOf(context).bottom + 12,
              child: _buildGlassActionBar(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBackdrop() {
    final url = _normalizedPosterUrl();
    return Stack(
      fit: StackFit.expand,
      children: [
        if (url.isNotEmpty)
          Image.network(
            url,
            fit: BoxFit.cover,
            headers: const {
              'Referer': 'https://m.douban.com',
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
            },
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
        // 模糊 + 压暗，保证文字可读
        Positioned.fill(
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    const Color(0x99000000),
                    const Color(0xCC0A0A0F),
                    const Color(0xF20A0A0F),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 完整海报：contain 显示整张图，不裁切。
  Widget _buildPosterBlock() {
    final url = _normalizedPosterUrl();
    final height = MediaQuery.of(context).size.height * 0.52;

    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, AppSpacing.xl, AppSpacing.lg, 0),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: url.isEmpty
              ? Container(
                  color: AppColors.bgSurface,
                  child: Center(
                    child: Text(
                      widget.title.isNotEmpty
                          ? widget.title.substring(0, 1)
                          : '',
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 48,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                )
              : CachedNetworkImage(
                  imageUrl: url,
                  fit: BoxFit.contain,
                  cacheManager: HainTvCacheManager(),
                  memCacheWidth: 1200,
                  memCacheHeight: 1800,
                  placeholder: (_, __) => Container(
                    color: AppColors.bgSurface,
                    child: const Center(
                      child: TechLoadingIndicator(strokeWidth: 2),
                    ),
                  ),
                  errorWidget: (_, __, ___) => Container(
                    color: AppColors.bgSurface,
                    child: Center(
                      child: Text(
                        widget.title.isNotEmpty
                            ? widget.title.substring(0, 1)
                            : '',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 48,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _buildInfoBlock() {
    final details = widget.details;
    final rating = details?.rate ?? '';
    final summary = details?.summary ?? '';

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.lg,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.title,
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 24,
              fontWeight: FontWeight.w800,
              color: AppColors.textPrimary,
              height: 1.2,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          // 评分 / 年代 / 类型
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              if (rating.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.ratingColor(rating),
                    borderRadius: BorderRadius.circular(AppRadius.full),
                  ),
                  child: Text(
                    '豆瓣 $rating',
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: AppColors.ratingTextColor(rating),
                    ),
                  ),
                ),
              if ((details?.year ?? '').isNotEmpty)
                _buildMetaChip(details!.year),
              for (final g in (details?.genres ?? const <String>[]).take(4))
                _buildMetaChip(g),
            ],
          ),
          if (summary.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.md),
            Text(
              '剧情简介',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              summary,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 13.5,
                height: 1.6,
                color: AppColors.textSecondary,
              ),
            ),
          ],
          if (_hasCrew) ...[
            const SizedBox(height: AppSpacing.md),
            _buildCrewBlock(),
          ],
        ],
      ),
    );
  }

  bool get _hasCrew {
    final d = widget.details;
    if (d == null) return false;
    return d.directors.isNotEmpty ||
        d.actors.isNotEmpty ||
        d.countries.isNotEmpty ||
        d.languages.isNotEmpty ||
        (d.duration ?? '').isNotEmpty;
  }

  Widget _buildCrewBlock() {
    final d = widget.details!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '演职人员',
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (d.directors.isNotEmpty)
          _buildCrewRow('导演', d.directors.take(4).join(' / ')),
        if (d.actors.isNotEmpty)
          _buildCrewRow('主演', d.actors.take(6).join(' / ')),
        if (d.countries.isNotEmpty)
          _buildCrewRow('制片国家/地区', d.countries.join(' / ')),
        if (d.languages.isNotEmpty)
          _buildCrewRow('语言', d.languages.join(' / ')),
        if ((d.duration ?? '').isNotEmpty)
          _buildCrewRow('片长', d.duration!),
        if ((d.releaseDate ?? '').isNotEmpty)
          _buildCrewRow('上映日期', d.releaseDate!),
      ],
    );
  }

  Widget _buildCrewRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: RichText(
        text: TextSpan(
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 13,
            height: 1.5,
            color: AppColors.textSecondary,
          ),
          children: [
            TextSpan(
              text: '$label：',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
            TextSpan(text: value),
          ],
        ),
      ),
    );
  }

  Widget _buildMetaChip(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: 3,
      ),
      decoration: BoxDecoration(
        color: AppColors.bgElevated.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(AppRadius.full),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'NotoSansSC',
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: AppColors.textSecondary,
        ),
      ),
    );
  }

  /// 正文里的「选集」入口（与底部功能键共用同一个开合状态）。
  Widget _buildActionRow() {
    if (widget.episodeTitles.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.lg,
        0,
      ),
      child: GestureDetector(
        onTap: _togglePanel,
        child: Row(
          children: [
            Icon(
              Icons.view_list_rounded,
              size: 18,
              color: AppColors.primary,
            ),
            const SizedBox(width: AppSpacing.xs),
            Text(
              '选集',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Text(
              '共 ${widget.episodeTitles.length} 集',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 12,
                color: AppColors.textMuted,
              ),
            ),
            const Spacer(),
            AnimatedRotation(
              turns: _panelOpen ? 0.5 : 0,
              duration: const Duration(milliseconds: 240),
              child: Icon(
                Icons.expand_more,
                size: 20,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 选集面板：向下展开 / 向下收起隐藏。
  Widget _buildEpisodePanel() {
    if (widget.episodeTitles.isEmpty) return const SizedBox.shrink();

    const maxPanelHeight = 260.0;

    return AnimatedBuilder(
      animation: _panelAnimation,
      builder: (context, child) {
        final t = _panelAnimation.value;
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: maxPanelHeight * t,
              child: Opacity(opacity: t.clamp(0.0, 1.0), child: child),
            ),
          ),
        );
      },
      child: Container(
        margin: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.sm,
          AppSpacing.lg,
          0,
        ),
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: BoxDecoration(
          color: AppColors.bgSurface.withValues(alpha: 0.86),
          borderRadius: BorderRadius.circular(AppRadius.lg),
          border: Border.all(color: AppColors.border),
        ),
        child: GridView.builder(
          padding: EdgeInsets.zero,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: widget.episodeTitles.length,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 4,
            mainAxisSpacing: AppSpacing.sm,
            crossAxisSpacing: AppSpacing.sm,
            childAspectRatio: 1.6,
          ),
          itemBuilder: (context, index) {
            final selected = index == widget.selectedEpisodeIndex;
            return GestureDetector(
              onTap: () => widget.onPlayEpisode(index),
              child: Container(
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected
                      ? AppColors.primaryTint
                      : AppColors.bgElevated,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: selected ? AppColors.primary : AppColors.border,
                  ),
                ),
                child: Text(
                  widget.episodeTitles[index],
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? AppColors.primary
                        : AppColors.textSecondary,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// 底部悬浮玻璃功能键条。
  Widget _buildGlassActionBar() {
    final hasEpisodes = widget.episodeTitles.isNotEmpty;

    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                const Color(0x66000000).withValues(alpha: 0.42),
                const Color(0x33000000).withValues(alpha: 0.28),
              ],
            ),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: const Color(0x1FFFFFFF), width: 0.8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              children: [
                // 选集功能键
                if (hasEpisodes)
                  Expanded(
                    child: GestureDetector(
                      onTap: _togglePanel,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedRotation(
                            turns: _panelOpen ? 0.5 : 0,
                            duration: const Duration(milliseconds: 240),
                            child: Icon(
                              Icons.expand_more,
                              size: 20,
                              color: AppColors.primary,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _panelOpen ? '收起选集' : '选集',
                            style: TextStyle(
                              fontFamily: 'NotoSansSC',
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (hasEpisodes)
                  Container(
                    width: 1,
                    height: 20,
                    color: const Color(0x26FFFFFF),
                    margin: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                    ),
                  ),
                // 立即播放
                Expanded(
                  child: GestureDetector(
                    onTap: () =>
                        widget.onPlayEpisode(widget.selectedEpisodeIndex),
                    child: Container(
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            AppColors.primary,
                            AppColors.primary.withValues(alpha: 0.78),
                          ],
                        ),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Text(
                        '立即播放',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCircleButton({
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0x66000000),
          border: Border.all(color: const Color(0x26FFFFFF), width: 0.8),
        ),
        child: Icon(icon, size: 16, color: Colors.white),
      ),
    );
  }

  String _normalizedPosterUrl() {
    var url = widget.posterUrl.trim();
    if (url.isEmpty) return '';
    if (url.startsWith('//')) url = 'https:$url';
    return BangumiService.proxyImageUrl(url);
  }
}
