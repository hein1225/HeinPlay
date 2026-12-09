import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:hain_tv/services/ad_filter_service.dart';
import 'package:hain_tv/services/user_data_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/platform/device_utils.dart';
import 'package:hain_tv/player/buffer_profile_config.dart';
import 'package:hain_tv/player/player_backend_factory.dart';
import 'package:hain_tv/screens/tv/settings/settings_helpers.dart';
import 'package:hain_tv/widgets/tv/focusable.dart';

class VodSettingsPage extends StatefulWidget {
  const VodSettingsPage({super.key});

  @override
  State<VodSettingsPage> createState() => _VodSettingsPageState();
}

class _VodSettingsPageState extends State<VodSettingsPage> {
  PlayerBackendType _playerBackend = PlayerBackendType.exo;
  bool _autoSkipOpeningEnding = true;
  bool _autoPlayNextEpisode = true;
  bool _autoSwitchSource = true;
  int _autoSwitchSourceTimeout = 15;
  bool _autoSpeedTest = true;
  String _m3u8ProxyUrl = '';
  bool _adFilterEnabled = false;
  bool _hlsPrefetchEnabled = false;
  bool _hardwareDecoding = true;

  /// 「搜索结果聚合」开关（默认开启）。
  bool _aggregateSearchEnabled = true;

  /// 「详情页首段预取」开关（默认关闭，与鸿蒙版一致）。
  bool _precacheOnDetailEnabled = false;

  /// 「画面插帧」开关（默认关闭）。
  bool _videoInterpolation = false;
  BufferProfile _bufferProfile = BufferProfile.standard;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final backend = await UserDataService.getPlayerBackend();
    final skip = await UserDataService.getAutoSkipOpeningEnding();
    final next = await UserDataService.getAutoPlayNextEpisode();
    final autoSwitchSource = await UserDataService.getAutoSwitchSource();
    final autoSwitchSourceTimeout =
        await UserDataService.getAutoSwitchSourceTimeout();
    final autoSpeedTest = await UserDataService.getAutoSpeedTest();
    final m3u8ProxyUrl = await UserDataService.getM3u8ProxyUrl();
    final adFilterEnabled = await AdFilterService.isEnabled();
    final hlsPrefetchEnabled = await UserDataService.getHlsPrefetchEnabled();
    final hardwareDecoding = await UserDataService.getHardwareDecoding();
    final aggregateSearchEnabled = await UserDataService.getAggregateSearch();
    final precacheOnDetailEnabled =
        await UserDataService.getDetailFirstSegmentPrefetch();
    final videoInterpolation = await UserDataService.getVideoInterpolation();
    final bufferProfile = await UserDataService.getBufferProfile();
    if (!mounted) return;
    setState(() {
      _playerBackend = backend;
      _autoSkipOpeningEnding = skip;
      _autoPlayNextEpisode = next;
      _autoSwitchSource = autoSwitchSource;
      _autoSwitchSourceTimeout = autoSwitchSourceTimeout;
      _autoSpeedTest = autoSpeedTest;
      _m3u8ProxyUrl = m3u8ProxyUrl;
      _adFilterEnabled = adFilterEnabled;
      _hlsPrefetchEnabled = hlsPrefetchEnabled;
      _hardwareDecoding = hardwareDecoding;
      _aggregateSearchEnabled = aggregateSearchEnabled;
      _precacheOnDetailEnabled = precacheOnDetailEnabled;
      _videoInterpolation = videoInterpolation;
      _bufferProfile = bufferProfile;
    });
  }

  Future<void> _setPlayerBackend(PlayerBackendType value) async {
    await UserDataService.savePlayerBackend(value);
    setState(() => _playerBackend = value);
  }

  Future<void> _setAutoSkip(bool value) async {
    await UserDataService.saveAutoSkipOpeningEnding(value);
    setState(() => _autoSkipOpeningEnding = value);
  }

  Future<void> _setAutoNext(bool value) async {
    await UserDataService.saveAutoPlayNextEpisode(value);
    setState(() => _autoPlayNextEpisode = value);
  }

  Future<void> _setAutoSwitchSource(bool value) async {
    await UserDataService.saveAutoSwitchSource(value);
    setState(() => _autoSwitchSource = value);
  }

  Future<void> _setAutoSpeedTest(bool value) async {
    await UserDataService.saveAutoSpeedTest(value);
    setState(() => _autoSpeedTest = value);
  }

  Future<void> _setM3u8ProxyUrl(String url) async {
    await UserDataService.saveM3u8ProxyUrl(url);
    setState(() => _m3u8ProxyUrl = url.trim());
  }

  Future<void> _setAdFilterEnabled(bool value) async {
    await AdFilterService.setEnabled(value);
    setState(() => _adFilterEnabled = value);
  }

  Future<void> _setHlsPrefetchEnabled(bool value) async {
    await UserDataService.saveHlsPrefetchEnabled(value);
    setState(() => _hlsPrefetchEnabled = value);
    // 提示下次播放生效：预取开关在 AdFilterEngine 建代理时读取一次，
    // 已建好的代理不会中途改变行为（换源/换集时才会重建）。
    showSettingsSnackBar(context, value ? '已开启（下次播放生效）' : '已关闭（下次播放生效）');
  }

  Future<void> _setPrecacheOnDetail(bool value) async {
    await UserDataService.saveDetailFirstSegmentPrefetch(value);
    if (!mounted) return;
    setState(() => _precacheOnDetailEnabled = value);
  }

  Future<void> _setVideoInterpolation(bool value) async {
    await UserDataService.saveVideoInterpolation(value);
    if (!mounted) return;
    setState(() => _videoInterpolation = value);
  }

  Future<void> _setAggregateSearch(bool value) async {
    await UserDataService.saveAggregateSearch(value);
    if (!mounted) return;
    setState(() => _aggregateSearchEnabled = value);
  }

  Future<void> _setHardwareDecoding(bool value) async {
    await UserDataService.saveHardwareDecoding(value);
    setState(() => _hardwareDecoding = value);
  }

  Future<void> _setBufferProfile(BufferProfile value) async {
    await UserDataService.saveBufferProfile(value);
    setState(() => _bufferProfile = value);
    showSettingsSnackBar(context, '已切换为 ${bufferProfileLabel(value)}');
  }

  Future<void> _setAutoSwitchSourceTimeout(int seconds) async {
    await UserDataService.saveAutoSwitchSourceTimeout(seconds);
    setState(() => _autoSwitchSourceTimeout = seconds);
    showSettingsSnackBar(context, '切换源超时时间已设为 $seconds 秒');
  }

  String _playerBackendTitle(PlayerBackendType type) {
    final isDefault = PlayerBackendFactory.platformDefault == type;
    switch (type) {
      case PlayerBackendType.exo:
        return isDefault ? 'ExoPlayer（默认）' : 'ExoPlayer';
      // fvp 已摘除，保留分支仅为穷尽 switch（历史存储值由迁移兜底）
      case PlayerBackendType.fvp:
        return 'FVP（已移除）';
      case PlayerBackendType.vlc:
        return isDefault ? 'VLC（默认）' : 'VLC';
      case PlayerBackendType.mpv:
        return isDefault ? 'MPV（默认）' : 'MPV';
    }
  }

  String _playerBackendSubtitle(PlayerBackendType type) {
    switch (type) {
      case PlayerBackendType.exo:
        return 'Android 原生播放器，硬解能力强';
      case PlayerBackendType.fvp:
        return '基于 libmdk，兼容性较好';
      case PlayerBackendType.mpv:
        return '官方 mpv 内核 + 自写绑定，硬解/兼容兼顾';
      case PlayerBackendType.vlc:
        return '基于 libvlc，格式兼容性最强';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgApp,
      appBar: buildSettingsAppBar(
        context: context,
        title: '点播设置',
        isWindows: DeviceUtils.isComputer,
      ),
      body: buildSettingsScrollView(
        children: [
          buildSectionTitle('点播设置'),
          _buildPlayerBackendCard(),
          buildSwitchTile(
            context: context,
            title: '自动跳过片头片尾',
            subtitle: '到达片头/片尾区域时自动跳转',
            value: _autoSkipOpeningEnding,
            onChanged: _setAutoSkip,
          ),
          buildSwitchTile(
            context: context,
            title: '自动播放下一集',
            subtitle: '片尾结束后自动播放下一集',
            value: _autoPlayNextEpisode,
            onChanged: _setAutoNext,
          ),
          buildSwitchTile(
            context: context,
            title: '进入详情页自动测速',
            subtitle: '多源时自动测试各源速度并排序，关闭后仍支持手动测速',
            value: _autoSpeedTest,
            onChanged: _setAutoSpeedTest,
          ),
          _buildAutoSwitchSourceCard(),
          _buildM3u8ProxyTile(),
          buildSwitchTile(
            context: context,
            title: 'M3U8 去广告（本地过滤）',
            subtitle: '播放 M3U8 时使用本地规则过滤片头贴片广告',
            value: _adFilterEnabled,
            onChanged: _setAdFilterEnabled,
          ),
          buildSwitchTile(
            context: context,
            title: 'HLS 并发分片预取',
            subtitle: '开启后并发预取后续分片，弱网/换段缓冲更快；会额外消耗带宽（建议 Wi-Fi 下开启）',
            value: _hlsPrefetchEnabled,
            onChanged: _setHlsPrefetchEnabled,
          ),
          buildSwitchTile(
            context: context,
            title: '详情页首段预取',
            subtitle: '从播放记录进入详情页时提前预取首段，点播放起播更快',
            value: _precacheOnDetailEnabled,
            onChanged: _setPrecacheOnDetail,
          ),
          buildSwitchTile(
            context: context,
            title: '搜索结果聚合',
            subtitle: '同一部影片的多来源合并为一条结果，进入详情页后可切换播放源',
            value: _aggregateSearchEnabled,
            onChanged: _setAggregateSearch,
          ),
          buildSwitchTile(
            context: context,
            title: '硬件解码',
            // 仅 mpv 后端消费该设置（exo / vlc / avplayer 不读取）：
            // 关闭 = 强制软解；开启 = 要求真硬解，硬解失败不再静默回落软解。
            subtitle: '仅对 MPV 播放器有效；关闭后强制软解，可能解决部分花屏问题',
            value: _hardwareDecoding,
            onChanged: _setHardwareDecoding,
          ),
          // 「自动屏幕刷新匹配」（插帧）仅 Android / TV 的 mpv 后端消费
          // （lib/player/mpv_backend.dart）；桌面版走 C++ 壳 MpvDesktopBackend，
          // 壳内硬编码 interpolation=no，开关形同虚设 ⇒ 桌面版不显示此开关。
          if (!DeviceUtils.isComputer)
            buildSwitchTile(
              context: context,
              title: '自动屏幕刷新匹配',
              subtitle: '把视频帧率自动匹配到屏幕刷新率（如 25fps 片源放在 59.94Hz 屏上时，'
                  '由 GPU 生成中间帧消除顿挫）；会增加 GPU 负载，弱机顶盒可能反而更卡（默认关闭）',
              value: _videoInterpolation,
              onChanged: _setVideoInterpolation,
            ),
          _buildBufferProfileCard(),
        ],
      ),
    );
  }

  Widget _buildPlayerBackendCard() {
    final tiles = <Widget>[];
    for (final type in PlayerBackendFactory.availableBackends) {
      if (tiles.isNotEmpty) {
        tiles.add(Divider(height: 1, color: AppColors.border));
      }
      tiles.add(
        buildRadioTile<PlayerBackendType>(
          title: _playerBackendTitle(type),
          subtitle: _playerBackendSubtitle(type),
          value: type,
          groupValue: _playerBackend,
          onChanged: _setPlayerBackend,
        ),
      );
    }
    return buildSettingsCard(
      child: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Text(
              '点播源默认播放器',
              style: TextStyle(fontSize: 12, color: AppColors.textMuted),
            ),
          ),
          Divider(height: 1, color: AppColors.border),
          ...tiles,
        ],
      ),
    );
  }

  Widget _buildAutoSwitchSourceCard() {
    return buildSettingsCard(
      child: Column(
        children: [
          buildSwitchTile(
            context: context,
            title: '播放失败自动切换播放源',
            subtitle: '当前源无法播放时按测速顺序自动尝试其他源',
            value: _autoSwitchSource,
            onChanged: _setAutoSwitchSource,
          ),
          if (_autoSwitchSource) ...[
            Divider(height: 1, color: AppColors.border),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              child: Text(
                '当前：$_autoSwitchSourceTimeout 秒',
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ),
            buildRadioTile<int>(
              title: '10 秒',
              subtitle: '默认较短等待时间',
              value: 10,
              groupValue: _autoSwitchSourceTimeout,
              onChanged: _setAutoSwitchSourceTimeout,
            ),
            Divider(height: 1, color: AppColors.border),
            buildRadioTile<int>(
              title: '15 秒',
              subtitle: '适中等待时间',
              value: 15,
              groupValue: _autoSwitchSourceTimeout,
              onChanged: _setAutoSwitchSourceTimeout,
            ),
            Divider(height: 1, color: AppColors.border),
            buildRadioTile<int>(
              title: '30 秒',
              subtitle: '较长等待时间，适合弱网或源响应慢的环境',
              value: 30,
              groupValue: _autoSwitchSourceTimeout,
              onChanged: _setAutoSwitchSourceTimeout,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBufferProfileCard() {
    final tiles = <Widget>[
      Container(
        width: double.infinity,
        padding: const EdgeInsets.only(
          left: AppSpacing.md,
          right: AppSpacing.md,
          top: AppSpacing.md,
          bottom: AppSpacing.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '缓冲模式',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '当前：${bufferProfileLabel(_bufferProfile)}',
              style: TextStyle(fontSize: 12, color: AppColors.textMuted),
            ),
          ],
        ),
      ),
      Divider(height: 1, color: AppColors.border),
    ];

    for (final profile in BufferProfile.values) {
      tiles.add(
        buildRadioTile<BufferProfile>(
          title: bufferProfileLabel(profile),
          subtitle: bufferProfileSubtitle(profile),
          value: profile,
          groupValue: _bufferProfile,
          onChanged: _setBufferProfile,
        ),
      );
      if (profile != BufferProfile.values.last) {
        tiles.add(Divider(height: 1, color: AppColors.border));
      }
    }

    return buildSettingsCard(child: Column(children: tiles));
  }

  Widget _buildM3u8ProxyTile() {
    return buildSettingsCard(
      child: Builder(
        builder: (ctx) => FocusableWidget(
          onTap: () async {
            final controller = TextEditingController(text: _m3u8ProxyUrl);
            final fieldNode = FocusNode();
            final cancelNode = FocusNode();
            final saveNode = FocusNode();

            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dialogContext) {
                void closeDialog(bool value) {
                  if (Navigator.of(dialogContext).canPop()) {
                    Navigator.of(dialogContext).pop(value);
                  }
                }

                return FocusScope(
                  child: AlertDialog(
                    backgroundColor: AppColors.bgSurface,
                    title: const Text('M3U8 代理地址'),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Focus(
                          onKeyEvent: (node, event) {
                            if (event is! KeyDownEvent &&
                                event is! KeyRepeatEvent) {
                              return KeyEventResult.ignored;
                            }
                            final key = event.logicalKey;
                            if (key == LogicalKeyboardKey.arrowDown ||
                                key == LogicalKeyboardKey.select ||
                                key == LogicalKeyboardKey.enter ||
                                key == LogicalKeyboardKey.numpadEnter) {
                              cancelNode.requestFocus();
                              return KeyEventResult.handled;
                            }
                            if (key == LogicalKeyboardKey.goBack ||
                                key == LogicalKeyboardKey.escape) {
                              closeDialog(false);
                              return KeyEventResult.handled;
                            }
                            return KeyEventResult.ignored;
                          },
                          child: TextField(
                            controller: controller,
                            focusNode: fieldNode,
                            autofocus: true,
                            style: TextStyle(color: AppColors.textPrimary),
                            decoration: InputDecoration(
                              hintText: '例如 http://127.0.0.1:8080/proxy?url=',
                              hintStyle: TextStyle(color: AppColors.textMuted),
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.lg),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            _buildDialogButton(
                              node: cancelNode,
                              fieldNode: fieldNode,
                              label: '取消',
                              color: AppColors.textPrimary,
                              onClose: () => closeDialog(false),
                            ),
                            _buildDialogButton(
                              node: saveNode,
                              fieldNode: fieldNode,
                              label: '保存',
                              color: AppColors.primary,
                              onClose: () => closeDialog(true),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            );
            fieldNode.dispose();
            cancelNode.dispose();
            saveNode.dispose();
            if (confirmed == true) {
              await _setM3u8ProxyUrl(controller.text);
            }
            controller.dispose();
          },
          onFocusChange: (focused) => ensureVisibleOnFocus(ctx, focused),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'M3U8 代理地址',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  _m3u8ProxyUrl.isEmpty ? '未配置' : _m3u8ProxyUrl,
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '配置后 M3U8/HLS 播放地址将通过代理请求，用于解决跨域或 Referer 限制',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDialogButton({
    required FocusNode node,
    required FocusNode fieldNode,
    required String label,
    required Color color,
    required VoidCallback onClose,
  }) {
    return FocusableWidget(
      focusNode: node,
      onTap: onClose,
      onKeyEvent: (n, event) {
        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
          return KeyEventResult.ignored;
        }
        final key = event.logicalKey;
        if (key == LogicalKeyboardKey.arrowUp) {
          fieldNode.requestFocus();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.goBack ||
            key == LogicalKeyboardKey.escape) {
          onClose();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ),
    );
  }
}
