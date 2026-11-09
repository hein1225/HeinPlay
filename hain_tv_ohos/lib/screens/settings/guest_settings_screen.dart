import 'package:flutter/material.dart';

import 'package:hain_tv/platform/device_utils.dart';
import 'package:hain_tv/screens/settings/live_settings_page.dart';
import 'package:hain_tv/screens/settings/other_settings_page.dart';
import 'package:hain_tv/screens/settings/settings_helpers.dart';
import 'package:hain_tv/screens/settings/theme_settings_page.dart';
import 'package:hain_tv/theme.dart';

/// 🔴🔴🔴 2026-11-04（1.4.2 五轮修正）：**游客态（未连接服务器）专用的软件设置页**。
///
/// 【与服务器态 [SettingsScreen] 的差异】
///   服务器态五项：点播设置 / 直播设置 / 数据源设置 / 软件主题设置 / 其他
///   游客态**只保留三项**：直播设置 / 软件主题设置 / 其他
///
///   被删掉的两项都是**纯服务器相关**，游客态无法使用：
///   · **点播设置** —— 默认播放器、跳过片头片尾、自动切换源、HLS 预取……
///     这些设置作用于「站源点播」链路，没有服务器就没有站源可播，
///     展示出来只会让用户以为能调、实际毫无作用。
///     （注：本地视频播放不受影响 —— 本地视频固定走 avplayer 后端，
///       不依赖任何点播设置。）
///   · **数据源设置** —— 豆瓣数据源、Bangumi 反代、图片代理……
///     这些只服务于服务器的影视内容（海报、分类、剧集信息），
///     游客态下没有任何页面会去请求它们。
///
/// 【保留的三项】
///   · **直播设置** —— 直播功能在游客态**完全可用**（本地直播源不需要服务器），
///     且直播播放器选择、M3U8 代理、EPG、缓存时间等都属于本地行为。
///     （「启用服务器直播源」开关在游客态本就无效，见 [LiveService.getAllSources]，
///       不影响其它直播设置项。）
///   · **软件主题设置** —— 纯本地外观设置，与服务器无关。
///   · **其它** —— 清除缓存、日志、关于等纯本地功能。
class GuestSettingsScreen extends StatelessWidget {
  const GuestSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgApp,
      appBar: buildSettingsAppBar(
        context: context,
        title: '软件设置',
        isWindows: DeviceUtils.isComputer,
      ),
      body: buildSettingsScrollView(
        children: [
          buildActionTile(
            title: '直播设置',
            subtitle: '直播播放器、本地 M3U8 代理、EPG、缓存时间',
            icon: Icons.live_tv_outlined,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const LiveSettingsPage()),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          buildActionTile(
            title: '软件主题设置',
            subtitle: '明亮 / 黑暗主题、跟随系统',
            icon: Icons.palette_outlined,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const ThemeSettingsPage()),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          buildActionTile(
            title: '其他',
            subtitle: '日志与调试、关于',
            icon: Icons.more_horiz_outlined,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const OtherSettingsPage()),
            ),
          ),
        ],
      ),
    );
  }
}
