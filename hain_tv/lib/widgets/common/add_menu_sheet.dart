import 'package:flutter/material.dart';
import 'package:hain_tv/models/live_source_config.dart';
import 'package:hain_tv/services/live_source_refresh_notifier.dart';
import 'package:hain_tv/services/live_source_storage.dart';
import 'package:hain_tv/theme.dart';

import 'add_server_dialog.dart';
import 'live_source_dialog.dart';

/// 应用内「添加」菜单（底部弹窗）。
///
/// 选项：
/// - 添加服务器地址：打开 [showAddServerDialog]；
/// - 添加直播源：本地直播源（名称 + M3U/M3U8/JSON 地址），无需服务器。
///
/// 🔴 2026-12-09：**「添加本地视频」是鸿蒙版特有功能**（原生 `hain_tv/local_media`
///   通道只在鸿蒙 ArkTS 侧实现；安卓/桌面没有该原生实现，点了会静默失败），
///   故本工程的菜单中不再提供该选项。鸿蒙版菜单见 hain_tv_ohos 工程。
Future<void> showAddMenuSheet(BuildContext context) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.bgSurface,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.dns_outlined, color: AppColors.primary),
            title: const Text(
              '添加服务器地址',
              style: TextStyle(fontFamily: 'NotoSansSC'),
            ),
            subtitle: Text(
              '连接服务器后可加载影视内容',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
            onTap: () {
              Navigator.of(ctx).pop();
              showAddServerDialog(context);
            },
          ),
          ListTile(
            leading: const Icon(Icons.live_tv_outlined, color: AppColors.primary),
            title: const Text(
              '添加直播源',
              style: TextStyle(fontFamily: 'NotoSansSC'),
            ),
            subtitle: Text(
              '支持 M3U / M3U8 / JSON 地址，无需服务器',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
            onTap: () async {
              Navigator.of(ctx).pop();
              final result = await showLiveSourceDialog(context, title: '添加直播源');
              if (result == null) return;
              final config = LiveSourceConfig(
                id: LiveSourceConfig.generateId(),
                name: result.name,
                url: result.url,
                isLocal: true,
                createTime: DateTime.now(),
              );
              await LiveSourceStorage.saveConfig(config);
              LiveSourceRefreshNotifier.instance.notify();
            },
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
      ),
    ),
  );
}
