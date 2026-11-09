import 'package:flutter/material.dart';

import '../services/connectivity_service.dart';
import '../theme.dart';

/// 服务器连接状态文字徽标。
///
/// 根据 [ConnectivityService] 的实时状态显示：
/// - 互联网已连接：蓝色背景 + 白色文字
/// - 局域网已连接：绿色背景 + 白色文字
/// - 未连接：红色背景 + 白色文字
class ConnectionStatusBadge extends StatelessWidget {
  const ConnectionStatusBadge({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: ConnectivityService.instance.isServerConnected,
      builder: (context, connected, child) {
        return ValueListenableBuilder<String>(
          valueListenable: ConnectivityService.instance.configuredServerUrl,
          builder: (context, configuredUrl, child) {
            return ValueListenableBuilder<String>(
              valueListenable: ConnectivityService.instance.serverType,
              builder: (context, serverType, child) {
            // 🔴🔴🔴 2026-11-04（1.4.2 五轮修正）：**从未配置服务器时，整个徽标不显示**。
            //
            //   用户原话：「未填写服务器时，不显示"无服务器"，什么状态都不用显示。」
            //
            //   【为什么】
            //   服务器对本作是**可选**的（无服务器也能看本地视频、直播、播放记录）。
            //   顶栏挂一个「无服务器」标签，等于天天提醒用户「你少了点什么」，
            //   既制造焦虑，又与「游客态是一等公民」的产品定位相冲突。
            //   ⇒ 没配服务器 = 正常状态，不需要任何标签；
            //   ⇒ 只有「配了服务器却连不上」才是真正需要用户介入的异常，
            //     这时保留红色的「未连接」提示。
            if (configuredUrl.trim().isEmpty) {
              return const SizedBox.shrink();
            }

            final String label;
            final Color bgColor;
            if (!connected) {
              label = '未连接';
              bgColor = AppColors.error;
            } else if (serverType == 'lan') {
              label = '局域网已连接';
              bgColor = AppColors.success;
            } else {
              label = '互联网已连接';
              bgColor = AppColors.info;
            }
            return Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: 4,
              ),
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Text(
                label,
                style: const TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            );
              },
            );
          },
        );
      },
    );
  }
}
