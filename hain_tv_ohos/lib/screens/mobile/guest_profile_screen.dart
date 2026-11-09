import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:hain_tv/models/play_record.dart' as models;
import 'package:hain_tv/screens/mobile/detail_screen.dart';
import 'package:hain_tv/screens/mobile/local_video_player_screen.dart';
import 'package:hain_tv/screens/settings/guest_settings_screen.dart';
import 'package:hain_tv/services/glass_style_service.dart';
import 'package:hain_tv/services/play_record_refresh_notifier.dart';
import 'package:hain_tv/services/play_record_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/mobile/record_manage_view.dart';
import 'package:hain_tv/widgets/common/video_grid.dart';

/// 🔴🔴🔴 2026-11-04（1.4.2 五轮修正）：**游客态（未连接服务器）专用的「我的」页**。
///
/// 【为什么单独建一页，而不是在服务器态的「我的」页里做条件隐藏】
///   服务器态的「我的」页里，「播放记录」「收藏夹」「账号管理」「服务器管理」
///   「软件设置」「隐私政策」六个入口中：
///     · 收藏夹    —— 内容全在服务器，游客态永远是空；
///     · 账号管理  —— 服务器账号，游客态没意义；
///     · 服务器管理 —— 服务器地址，游客态没意义。
///   与其在同一页里塞一堆 `if (guest)` 判断（容易漏、难维护），
///   不如**独立成页**：游客态页面结构简单、行为明确，
///   也不会因为「服务器态页面新增了一个入口」而误漏隐藏。
///
/// 【游客态保留什么】
///   · 播放记录 —— 本地播放记录在游客态**完全可用**（本机播放，无需服务器）；
///   · 软件设置 —— 只保留与服务器无关的部分（见 [GuestSettingsScreen]）；
///   · 隐私政策与用户协议 —— AppGallery 上架合规要求，**必须任何状态下都可访问**。
///
/// 【不保留什么】
///   收藏夹 / 账号管理 / 服务器管理 —— 全部与服务器强相关。
///   **连接服务器的入口仍在首页右上角的「加号」**（[showAddMenuSheet]），
///   游客态首页引导条里也有同名按钮 ⇒ 登录路径完整保留。
class MobileGuestProfileScreen extends StatefulWidget {
  const MobileGuestProfileScreen({super.key});

  @override
  State<MobileGuestProfileScreen> createState() =>
      _MobileGuestProfileScreenState();
}

class _MobileGuestProfileScreenState extends State<MobileGuestProfileScreen> {
  List<models.PlayRecord> _history = [];

  @override
  void initState() {
    super.initState();
    _loadHistory();
    PlayRecordRefreshNotifier.instance.addListener(_onPlayRecordRefresh);
  }

  @override
  void dispose() {
    PlayRecordRefreshNotifier.instance.removeListener(_onPlayRecordRefresh);
    super.dispose();
  }

  void _onPlayRecordRefresh() {
    if (mounted) _loadHistory();
  }

  Future<void> _loadHistory() async {
    List<models.PlayRecord> history = [];
    try {
      history = await PlayRecordService.getAllLocal();
    } catch (e) {}
    if (!mounted) return;
    setState(() => _history = history);
  }

  /// 打开播放记录条目。
  ///
  /// 🔴 2026-11-04：**本地视频记录**直接打开本地视频播放页（续播到记录位置），
  ///   不走详情页（本地视频没有服务器详情页）。
  Future<void> _openHistory(models.PlayRecord record) async {
    if (PlayRecordService.isLocalVideoRecord(record)) {
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LocalVideoPlayerScreen.fromPlayRecord(record),
        ),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileDetailScreen.fromPlayRecord(record),
      ),
    );
  }

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const GuestSettingsScreen()));
  }

  void _showRecords() {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: AppColors.bgApp,
        insetPadding: const EdgeInsets.all(AppSpacing.md),
        child: Container(
          width: MediaQuery.of(context).size.width * 0.92,
          height: MediaQuery.of(context).size.height * 0.88,
          padding: const EdgeInsets.all(AppSpacing.md),
          child: RecordManageView<models.PlayRecord>(
            title: '播放记录',
            items: _history,
            emptyMessage: '暂无播放记录',
            // 🔴 2026-11-04：本地视频记录按**路径**作 key，
            //   否则两个同名本地文件会被当成同一条。
            toKey: (r) => PlayRecordService.isLocalVideoRecord(r)
                ? '${PlayRecordService.kLocalVideoSource}|${r.id}'
                : r.title,
            toPosterItem: (r) => PosterItem(
              id: r.id,
              title: r.title,
              posterUrl: r.cover.isNotEmpty ? r.cover : null,
              // 🔴 2026-11-04：本地视频记录显示「本地视频 · 已看 xx%」，
              //   而不是把内部标记 `__local_video__` 露给用户。
              subtitle: PlayRecordService.isLocalVideoRecord(r)
                  ? '本地视频${r.totalTime > 0 ? ' · 已看 ${((r.playTime / r.totalTime) * 100).clamp(0, 100).round()}%' : ''}'
                  : (r.sourceName.isNotEmpty ? r.sourceName : r.source),
              onTap: () => _openHistory(r),
            ),
            onDeleteKeys: (keys) => PlayRecordService.deleteByKeys(keys),
            onClear: () => PlayRecordService.clear(),
            onItemsChanged: (remaining) => setState(() => _history = remaining),
          ),
        ),
      ),
    );
  }

  Widget _buildMenuTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Card(
      color: AppColors.bgElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: Icon(icon, color: AppColors.primary),
        title: Text(
          title,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
        subtitle: Text(
          subtitle,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 12,
            color: AppColors.textSecondary,
          ),
        ),
        trailing: Icon(
          Icons.chevron_right,
          color: AppColors.textSecondary,
        ),
        onTap: onTap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: const Key('mobile_guest_profile_screen'),
      onVisibilityChanged: (info) {
        if (info.visibleFraction > 0.5) {
          _loadHistory();
        }
      },
      child: Scaffold(
        backgroundColor: AppColors.bgApp,
        body: SafeArea(
          bottom: false,
          child: SingleChildScrollView(
            padding: EdgeInsets.only(
              left: AppSpacing.md,
              right: AppSpacing.md,
              top: AppSpacing.md,
              bottom:
                  AppSpacing.md + GlassStyleService.navBarTotalHeight(context),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(vertical: AppSpacing.md),
                  child: Text(
                    '我的',
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
                _buildMenuTile(
                  icon: Icons.history,
                  title: '播放记录',
                  subtitle: _history.isEmpty ? '暂无播放记录' : '${_history.length} 部',
                  onTap: _showRecords,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.settings_outlined,
                  title: '软件设置',
                  subtitle: '直播、主题、其它',
                  onTap: _openSettings,
                ),
                const SizedBox(height: AppSpacing.md),
                const SizedBox(height: AppSpacing.xl),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
