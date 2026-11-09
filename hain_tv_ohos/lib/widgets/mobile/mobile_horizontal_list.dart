import 'package:flutter/material.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/mobile/mobile_poster_card.dart';
import 'package:hain_tv/widgets/common/video_grid.dart';

class MobileHorizontalList extends StatelessWidget {
  final String? title;
  final List<PosterItem> items;
  final double cardWidth;
  final double listHeight;
  final VoidCallback? onViewMore;
  /// 🔴 2026-11-07：本栏数据为空时的重试回调（首页单栏重载）。
  final VoidCallback? onRetry;

  const MobileHorizontalList({
    super.key,
    this.title,
    required this.items,
    this.cardWidth = 120,
    this.listHeight = 220,
    this.onViewMore,
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null && title!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title!,
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: onViewMore,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '查看更多',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 13,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      SizedBox(width: AppSpacing.xs),
                      Icon(
                        Icons.chevron_right,
                        color: AppColors.textSecondary,
                        size: 18,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        if (title != null && title!.isNotEmpty)
          const SizedBox(height: AppSpacing.md),
        // 🔴 2026-11-07：本栏无数据时**不再留 listHeight 高的黑洞**，
        // 改为紧凑提示条（可点击重试），避免首页出现整栏加载不出来的黑块。
        if (items.isEmpty)
          GestureDetector(
            onTap: onRetry,
            child: Container(
              height: 64,
              margin: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: AppColors.bgSurface,
                borderRadius: BorderRadius.circular(AppRadius.md),
              ),
              child: Text(
                onRetry == null ? '暂无内容' : '加载失败，点击重试',
                style: TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 14,
                  color: AppColors.textSecondary,
                ),
              ),
            ),
          )
        else
          SizedBox(
          height: listHeight,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
            itemCount: items.length,
            separatorBuilder: (_, __) => const SizedBox(width: AppSpacing.md),
            itemBuilder: (context, index) {
              final item = items[index];
              return SizedBox(
                width: cardWidth,
                child: MobilePosterCard(
                  title: item.title,
                  posterUrl: item.posterUrl,
                  year: item.year,
                  subtitle: item.subtitle,
                  rating: item.rating,
                  ratingLabel: item.ratingLabel,
                  bangumiRating: item.bangumiRating,
                  aspectRatio: cardWidth / listHeight,
                  onTap: item.onTap,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
