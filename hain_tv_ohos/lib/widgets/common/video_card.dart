import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:hain_tv/widgets/common/focusable.dart';
import 'package:hain_tv/services/bangumi_service.dart';
import 'package:hain_tv/services/hain_tv_cache_manager.dart';
import 'package:hain_tv/theme.dart';

class TvPosterCard extends StatelessWidget {
  final String title;
  final String? posterUrl;
  final String year;
  final String? subtitle;
  final String? rating;
  final String? ratingLabel;
  final String? bangumiRating;
  final VoidCallback? onTap;
  final bool autofocus;
  final FocusNode? focusNode;
  final FocusOnKeyEventCallback? onKeyEvent;
  final ValueChanged<bool>? onFocusChange;
  final bool selected;
  final double aspectRatio;

  const TvPosterCard({
    super.key,
    required this.title,
    this.posterUrl,
    required this.year,
    this.subtitle,
    this.rating,
    this.ratingLabel,
    this.bangumiRating,
    this.onTap,
    this.autofocus = false,
    this.focusNode,
    this.onKeyEvent,
    this.onFocusChange,
    this.selected = false,
    this.aspectRatio = 2 / 3,
  });

  Widget _buildImage(BuildContext context) {
    final placeholder = Container(
      color: AppColors.bgSurface,
      child: Center(
        child: Text(
          title.isNotEmpty ? title.substring(0, 1) : '',
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 32,
            color: AppColors.textMuted,
          ),
        ),
      ),
    );

    if (posterUrl == null || posterUrl!.isEmpty) {
      return placeholder;
    }

    var url = posterUrl!;
    if (url.startsWith('//')) {
      url = 'https:$url';
    }
    url = BangumiService.proxyImageUrl(url);

    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      cacheManager: HainTvCacheManager(),
      memCacheWidth: 300,
      memCacheHeight: 450,
      httpHeaders: const {
        'Referer': 'https://m.douban.com',
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
      },
      placeholder: (context, url) => placeholder,
      errorWidget: (context, url, error) => placeholder,
    );
  }

  Widget _buildRatingBadge(
    String rate, {
    String? label,
  }) {
    // 【2026-11-30 风格统一】与影视播放页一致：评分徽章用胶囊圆角
    //   + 半透明深底 + 评分分区色（>=9.0 蓝 / >=8.0 绿 / >=6.0 黄 / <6.0 红）。
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.ratingColor(rate).withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(AppRadius.full),
      ),
      child: Text(
        label != null ? '$label $rate' : rate,
        style: TextStyle(
          fontFamily: 'NotoSansSC',
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: AppColors.ratingTextColor(rate),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget card = FocusableWidget(
      autofocus: autofocus,
      focusNode: focusNode,
      onTap: onTap,
      onKeyEvent: onKeyEvent,
      onFocusChange: onFocusChange,
      focusedScale: 1.04,
      child: AspectRatio(
        aspectRatio: aspectRatio,
        child: ClipRRect(
          // 【2026-11-30 风格统一】圆角与播放页/详情页海报一致（12）。
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _buildImage(context),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.92),
                        Colors.black.withValues(alpha: 0.55),
                        Colors.transparent,
                      ],
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        subtitle ?? (year.isNotEmpty ? year : '未知年份'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 11,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (rating != null && rating!.isNotEmpty)
                Positioned(
                  top: 6,
                  right: 6,
                  child: _buildRatingBadge(
                    rating!,
                    label: ratingLabel ?? '豆瓣',
                  ),
                ),
              if (bangumiRating != null && bangumiRating!.isNotEmpty)
                Positioned(
                  top: 6,
                  left: 6,
                  child: _buildRatingBadge(
                    bangumiRating!,
                    label: 'Bangumi',
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    if (selected) {
      card = Stack(
        children: [
          card,
          Positioned(
            top: AppSpacing.sm,
            right: AppSpacing.sm,
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: AppColors.primary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.check, color: Colors.white, size: 14),
            ),
          ),
        ],
      );
    }

    return card;
  }
}
