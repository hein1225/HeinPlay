import 'package:flutter/material.dart';
import 'package:hain_tv/services/update_service.dart';
import 'package:hain_tv/theme.dart';

/// 移动版「更新渠道」选择底部弹窗。
///
/// 渠道决定检查更新时去哪个仓库拉 Release：
/// - 国内仓库：国内网络可达的更新地址；
/// - GitHub 仓库：直连 GitHub Releases。
///
/// 返回用户选中的 [UpdateChannel]；取消返回 null。
Future<UpdateChannel?> showUpdateChannelSheet(BuildContext context) async {
  return showModalBottomSheet<UpdateChannel>(
    context: context,
    backgroundColor: AppColors.bgSurface,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.lg,
              AppSpacing.xs,
            ),
            child: Row(
              children: [
                const Icon(Icons.swap_horiz, color: AppColors.primary),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  '更新渠道',
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.cloud_outlined, color: AppColors.primary),
            title: const Text(
              '国内仓库',
              style: TextStyle(fontFamily: 'NotoSansSC'),
            ),
            subtitle: Text(
              '国内网络可达的更新地址',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
            onTap: () => Navigator.of(ctx).pop(UpdateChannel.domestic),
          ),
          ListTile(
            leading: const Icon(Icons.code, color: AppColors.primary),
            title: const Text(
              'GitHub 仓库',
              style: TextStyle(fontFamily: 'NotoSansSC'),
            ),
            subtitle: Text(
              '直连 GitHub Releases',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
            onTap: () => Navigator.of(ctx).pop(UpdateChannel.github),
          ),
          const SizedBox(height: AppSpacing.md),
        ],
      ),
    ),
  );
}
