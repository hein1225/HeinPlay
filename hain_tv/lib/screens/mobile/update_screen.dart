import 'package:flutter/material.dart';
import 'package:hain_tv/services/update_service.dart';
import 'package:hain_tv/services/user_data_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/mobile/update_channel_sheet.dart';

/// 移动版「更新设置」页（不参照 TV 版布局）。
///
/// 两项：
/// 1. 更新渠道：选择默认更新仓库（国内 / GitHub），立即生效；
/// 2. 检测更新：立即检查是否有新版本。
class MobileUpdateScreen extends StatefulWidget {
  const MobileUpdateScreen({super.key});

  @override
  State<MobileUpdateScreen> createState() => _MobileUpdateScreenState();
}

class _MobileUpdateScreenState extends State<MobileUpdateScreen> {
  String _channel = 'domestic';

  @override
  void initState() {
    super.initState();
    _loadChannel();
  }

  Future<void> _loadChannel() async {
    final channel = await UserDataService.getDefaultUpdateChannel();
    if (!mounted) return;
    setState(() => _channel = channel);
  }

  String get _channelLabel => _channel == 'github' ? 'GitHub 仓库' : '国内仓库';

  Future<void> _selectChannel() async {
    final picked = await showUpdateChannelSheet(context);
    if (picked == null || !mounted) return;
    final key = picked == UpdateChannel.github ? 'github' : 'domestic';
    await UserDataService.saveDefaultUpdateChannel(key);
    if (!mounted) return;
    setState(() => _channel = key);
  }

  Future<void> _checkUpdate() async {
    await UpdateService.checkAndPrompt(
      context,
      force: true,
      manual: true,
      channel: _channel == 'github'
          ? UpdateChannel.github
          : UpdateChannel.domestic,
      platform: 'mobile',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgApp,
      appBar: AppBar(
        backgroundColor: AppColors.bgSurface,
        elevation: 0,
        title: const Text(
          '更新设置',
          style: TextStyle(fontFamily: 'NotoSansSC'),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        children: [
          _buildTile(
            icon: Icons.swap_horiz,
            title: '更新渠道',
            subtitle: _channelLabel,
            onTap: _selectChannel,
          ),
          const SizedBox(height: AppSpacing.md),
          _buildTile(
            icon: Icons.system_update,
            title: '检测更新',
            subtitle: '立即检查是否有新版本',
            onTap: _checkUpdate,
          ),
        ],
      ),
    );
  }

  Widget _buildTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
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
        trailing: Icon(Icons.chevron_right, color: AppColors.textSecondary),
        onTap: onTap,
      ),
    );
  }
}
