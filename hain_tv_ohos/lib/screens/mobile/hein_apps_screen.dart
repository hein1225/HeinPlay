import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:hain_tv/theme.dart';

/// 「海因软件」推荐页：列出本团队其它软件，展示简介与开源仓库地址。
///
/// 参考 HiShare 的「海因软件分享」区块（`MainActivity.showSisterAppDialog`），
/// 区别在于这里做成独立页面而不是弹窗：条目多、简介长，页面更易读，
/// 也便于后续继续追加软件。
///
/// 简介与仓库地址**硬编码**在 [_HeinApp.items] 里，不走网络：
/// - GitHub 在境内经常不可达，动态拉取会让页面长时间空白或报错；
/// - 简介改动的频率极低，随版本更新即可，比网络请求可靠。
class HeinAppsScreen extends StatelessWidget {
  const HeinAppsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgApp,
      appBar: AppBar(
        backgroundColor: AppColors.bgSurface,
        elevation: 0,
        title: const Text('海因软件'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          Padding(
            padding: const EdgeInsets.only(
              left: AppSpacing.xs,
              bottom: AppSpacing.md,
            ),
            child: Text(
              '本团队的开源软件，点击可前往仓库查看源码与下载安装包。',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 13,
                color: AppColors.textMuted,
                height: 1.5,
              ),
            ),
          ),
          for (final app in _HeinApp.items) ...[
            _AppCard(app: app),
            const SizedBox(height: AppSpacing.md),
          ],
        ],
      ),
    );
  }
}

/// 单个软件的展示卡片：图标 + 名称 + 简介 + 仓库地址。
class _AppCard extends StatelessWidget {
  const _AppCard({required this.app});

  final _HeinApp app;

  Future<void> _openRepo(BuildContext context) async {
    final uri = Uri.parse(app.repoUrl);
    final messenger = ScaffoldMessenger.of(context);
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {
      // 落到下面的提示，不吞掉异常细节也能给出明确反馈。
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text('无法打开链接：${app.repoUrl}'),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.bgElevated,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.border),
      ),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.primaryTint,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Icon(app.icon, color: AppColors.primary, size: 22),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  app.name,
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            app.intro,
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 13,
              color: AppColors.textSecondary,
              height: 1.6,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          InkWell(
            onTap: () => _openRepo(context),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.code, color: AppColors.primary, size: 16),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      app.repoUrl,
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 13,
                        color: AppColors.primary,
                        decoration: TextDecoration.underline,
                        decorationColor: AppColors.primary,
                      ),
                      softWrap: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 推荐软件的静态数据。
class _HeinApp {
  const _HeinApp({
    required this.name,
    required this.intro,
    required this.repoUrl,
    required this.icon,
  });

  final String name;
  final String intro;
  final String repoUrl;
  final IconData icon;

  static const List<_HeinApp> items = [
    _HeinApp(
      name: '海因成长助手',
      intro: '记录孩子的成长过程，支持相册、身高体重与成长里程碑的持续留存。',
      repoUrl: 'https://github.com/hein1225/Height4Kid',
      icon: Icons.child_care_outlined,
    ),
    _HeinApp(
      name: '海因分享',
      intro: '在安卓手机与华为设备、Windows 版 HiShare 之间双向互传文件，'
          '走局域网直连，不需要登录与云盘中转。',
      repoUrl: 'https://github.com/hein1225/HeinShare',
      icon: Icons.swap_horiz,
    ),
  ];
}
