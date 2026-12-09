import 'dart:async';

import 'package:flutter/material.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:hain_tv/models/account_info.dart';
import 'package:hain_tv/models/favorite.dart';
import 'package:hain_tv/models/play_record.dart' as models;
import 'package:hain_tv/screens/mobile/hein_apps_screen.dart';
import 'package:hain_tv/screens/mobile/detail_screen.dart';
import 'package:hain_tv/screens/settings/settings_screen.dart';
import 'package:hain_tv/screens/settings/account_management_screen.dart';
import 'package:hain_tv/screens/settings/server_management_screen.dart';
import 'package:hain_tv/screens/settings/privacy_policy_screen.dart';
import 'package:hain_tv/screens/mobile/update_screen.dart';
import 'package:hain_tv/services/favorite_refresh_notifier.dart';
import 'package:hain_tv/services/favorite_service.dart';
import 'package:hain_tv/services/glass_style_service.dart';
import 'package:hain_tv/services/play_record_refresh_notifier.dart';
import 'package:hain_tv/services/play_record_service.dart';
import 'package:hain_tv/services/profile_refresh_notifier.dart';
import 'package:hain_tv/services/app_info_service.dart';
import 'package:hain_tv/services/user_data_service.dart';
import 'package:hain_tv/services/update_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/mobile/record_manage_view.dart';
import 'package:hain_tv/widgets/tv/tv_grid.dart';

class MobileProfileScreen extends StatefulWidget {
  const MobileProfileScreen({super.key});

  @override
  State<MobileProfileScreen> createState() => _MobileProfileScreenState();
}

class _MobileProfileScreenState extends State<MobileProfileScreen> {
  List<Favorite> _favorites = [];
  List<models.PlayRecord> _history = [];
  AccountInfo? _currentAccount;
  String _currentServerUrl = '';

  @override
  void initState() {
    super.initState();
    _initVersion();
    _loadData();
    ProfileRefreshNotifier.instance.addListener(_onProfileRefresh);
    PlayRecordRefreshNotifier.instance.addListener(_onPlayRecordRefresh);
    FavoriteRefreshNotifier.instance.addListener(_onFavoriteRefresh);
  }

  Future<void> _initVersion() async {
    await AppInfoService.init();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    ProfileRefreshNotifier.instance.removeListener(_onProfileRefresh);
    PlayRecordRefreshNotifier.instance.removeListener(_onPlayRecordRefresh);
    FavoriteRefreshNotifier.instance.removeListener(_onFavoriteRefresh);
    super.dispose();
  }

  void _onProfileRefresh() {
    if (mounted) _loadData();
  }

  void _onPlayRecordRefresh() {
    if (mounted) _loadHistory();
  }

  void _onFavoriteRefresh() {
    if (mounted) _loadFavorites();
  }

  /// 切换到“我的”分页时读取本地缓存即可；
  /// 首次进入首页时已强制全量同步服务器数据到本地。
  Future<void> refresh() async {
    await _loadData();
  }

  Future<void> _loadData() async {
    // 首次进入首页时已强制全量刷新并缓存，这里直接读取本地。
    await _loadFavorites();
    await _loadHistory();
    await _loadAccountAndServer();
  }

  Future<void> _loadAccountAndServer() async {
    final account = await UserDataService.getCurrentAccount();
    final serverUrl = await UserDataService.getLastSelectedServerUrl() ??
        await UserDataService.getServerUrl() ??
        await UserDataService.getBackupServerUrl();
    if (!mounted) return;
    setState(() {
      _currentAccount = account;
      _currentServerUrl = serverUrl;
    });
  }

  Future<void> _loadFavorites() async {
    List<Favorite> favorites = [];
    try {
      favorites = await FavoriteService.getAll();
    } catch (e) {}

    if (!mounted) return;
    setState(() => _favorites = favorites);
  }

  Future<void> _loadHistory() async {
    List<models.PlayRecord> history = [];
    try {
      history = await PlayRecordService.getAllLocal();
    } catch (e) {}

    if (!mounted) return;
    setState(() => _history = history);
  }

  Future<void> _openFavorite(Favorite favorite) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileDetailScreen.fromFavorite(favorite),
      ),
    );
  }

  Future<void> _openHistory(models.PlayRecord record) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileDetailScreen.fromPlayRecord(record),
      ),
    );
  }

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
  }

  /// 打开「更新设置」页（默认更新仓库选择 + 检测更新）。
  void _openUpdateScreen() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const MobileUpdateScreen()));
  }

  void _openAccountManagement() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const AccountManagementScreen()));
  }

  void _openServerManagement() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const ServerManagementScreen()));
  }

  /// 打开隐私政策与用户协议（上架合规要求）。
  void _openPrivacyPolicy() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const PrivacyPolicyScreen()));
  }

  void _openHeinApps() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const HeinAppsScreen()));
  }

  void _showFavorites() {
    _showRecordSheet<Favorite>(
      title: '收藏夹',
      items: _favorites,
      emptyMessage: '暂无收藏内容',
      toKey: (f) => '${f.source}+${f.id}',
      toPosterItem: (f) => PosterItem(
        id: f.id,
        title: f.title,
        posterUrl: f.cover.isNotEmpty ? f.cover : null,
        year: '',
        onTap: () => _openFavorite(f),
      ),
      onDeleteKeys: (keys) => FavoriteService.deleteByKeys(keys),
      onClear: () => FavoriteService.clear(),
      onItemsChanged: (remaining) => setState(() => _favorites = remaining),
    );
  }

  void _showRecords() {
    _showRecordSheet<models.PlayRecord>(
      title: '播放记录',
      items: _history,
      emptyMessage: '暂无播放记录',
      // 🔴 2026-11-04：本地视频记录按**路径**作 key，
      //   否则两个同名本地文件会被当成同一条（删除/合并都会出错）。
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
    );
  }

  void _showRecordSheet<T>({
    required String title,
    required List<T> items,
    required String emptyMessage,
    required String Function(T) toKey,
    required PosterItem Function(T) toPosterItem,
    required Future<void> Function(List<String>) onDeleteKeys,
    required Future<void> Function() onClear,
    required void Function(List<T>) onItemsChanged,
  }) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: AppColors.bgApp,
        insetPadding: const EdgeInsets.all(AppSpacing.md),
        child: Container(
          width: MediaQuery.of(context).size.width * 0.92,
          height: MediaQuery.of(context).size.height * 0.88,
          padding: const EdgeInsets.all(AppSpacing.md),
          child: RecordManageView<T>(
            title: title,
            items: items,
            emptyMessage: emptyMessage,
            toKey: toKey,
            toPosterItem: toPosterItem,
            onDeleteKeys: onDeleteKeys,
            onClear: onClear,
            onItemsChanged: onItemsChanged,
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
    Widget? trailing,
  }) {
    // 【2026-11-30 风格统一】菜单卡片改用影视播放页同款玻璃面板。
    return Container(
      decoration: AppGlass.panelDecoration(radius: 16),
      child: ListTile(
        leading: Icon(icon, color: AppColors.primary, size: 28),
        title: Text(
          title,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
        subtitle: Text(
          subtitle,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 13,
            color: AppColors.textSecondary,
          ),
        ),
        trailing: trailing ??
            Icon(
              Icons.chevron_right,
              color: AppColors.textSecondary,
            ),
        onTap: onTap,
      ),
    );
  }

  Widget _buildFooter() {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: AppGlass.panelDecoration(radius: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '软件介绍',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '海因影视是一款基于 Flutter 开发的跨平台影视应用，共 5 个版本：鸿蒙移动版、安卓移动版、安卓 TV 版、安卓 TVLegacy 版、桌面版（Windows / Linux）。各版本均支持多源播放与豆瓣数据展示，可前往下方开源仓库下载。',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 13,
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          _buildRepoLink(
            label: '国内仓库',
            url: 'https://gitcode.com/gcw_QbmhmbO8/HeinPlay',
          ),
          const SizedBox(height: AppSpacing.sm),
          _buildRepoLink(
            label: 'GitHub 仓库',
            url: 'https://github.com/hein1225/HeinPlay',
          ),
        ],
      ),
    );
  }

  Widget _buildRepoLink({required String label, required String url}) {
    return InkWell(
      onTap: () async {
        final uri = Uri.parse(url);
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      },
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.code, color: AppColors.primary, size: 16),
            const SizedBox(width: AppSpacing.xs),
            Text(
              '$label：',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 13,
                color: AppColors.textSecondary,
              ),
            ),
            Expanded(
              child: Text(
                url,
                style: TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 13,
                  color: AppColors.primary,
                  decoration: TextDecoration.underline,
                  decorationColor: AppColors.primary,
                ),
                softWrap: true,
                overflow: TextOverflow.visible,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: const Key('mobile_profile_screen'),
      onVisibilityChanged: (info) {
        // 移动版切换到“我的”分页时强制刷新服务器播放记录与收藏夹。
        if (info.visibleFraction > 0.5) {
          refresh();
        }
      },
      child: Scaffold(
        backgroundColor: AppColors.bgApp,
        // bottom:false —— 内容视口延伸至屏幕最底，列表可滚到底部磨砂导航栏之下
        // 被真实模糊；底部避让由滚动 padding 承担。
        body: SafeArea(
          bottom: false,
          child: SingleChildScrollView(
            // 底部留出浮动磨砂导航栏总高，避免最后一项被永久遮挡。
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
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                      letterSpacing: 0.5,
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
                  icon: Icons.favorite_outline,
                  title: '收藏夹',
                  subtitle: _favorites.isEmpty
                      ? '暂无收藏'
                      : '${_favorites.length} 部',
                  onTap: _showFavorites,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.person_outline,
                  title: '账号管理',
                  subtitle: _currentAccount != null &&
                          _currentAccount!.password.isNotEmpty
                      ? (_currentAccount!.username.isEmpty
                          ? '当前账号已配置'
                          : _currentAccount!.username)
                      : '未配置，点击填写',
                  onTap: _openAccountManagement,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.dns_outlined,
                  title: '服务器管理',
                  subtitle: _currentServerUrl.isEmpty
                      ? '未配置，点击填写'
                      : _currentServerUrl,
                  onTap: _openServerManagement,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.settings_outlined,
                  title: '软件设置',
                  subtitle: '播放器、数据源、缓存',
                  onTap: _openSettings,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.system_update,
                  title: '更新设置',
                  subtitle: '当前版本 ${UpdateService.currentVersion}',
                  onTap: _openUpdateScreen,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.privacy_tip_outlined,
                  title: '隐私政策与用户协议',
                  subtitle: '了解数据处理与使用约定',
                  onTap: _openPrivacyPolicy,
                ),
                const SizedBox(height: AppSpacing.md),
                _buildMenuTile(
                  icon: Icons.apps_outlined,
                  title: '海因软件',
                  subtitle: '海因成长助手、海因分享',
                  onTap: _openHeinApps,
                ),
                const SizedBox(height: AppSpacing.xl),
                _buildFooter(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
