import 'package:flutter/material.dart';

import '../../services/cast_service.dart';
import '../../theme.dart';
import '../common/tech_loading_indicator.dart';

/// 🔴 2026-11-04（1.4.2 · F3）「推送到 TV」设备选择弹窗。
///
/// 【交互顺序：扫描优先】
///   1. 打开弹窗即自动执行**局域网扫描**（[CastService.discoverDevices]），
///      扫描中显示加载态，扫到的设备直接列出来供点击选择；
///   2. 扫描失败 / 超时 / 结果为空 ⇒ 弹窗切换到**手动输入 IP/端口**模式，
///      并给出「未扫描到设备，可手动输入 IP」提示；
///   3. 扫描成功时仍保留「最近使用过的电视」快捷入口（点击即选）。
///
/// 【发送】发送中显示加载态，失败时把错误文案就地展示。
class CastDeviceDialog extends StatefulWidget {
  /// 发送回调：入参 `host:port`，返回 null 表示成功，否则为错误文案。
  final Future<String?> Function(String hostPort) onSend;

  const CastDeviceDialog({super.key, required this.onSend});

  @override
  State<CastDeviceDialog> createState() => _CastDeviceDialogState();
}

class _CastDeviceDialogState extends State<CastDeviceDialog> {
  final TextEditingController _controller = TextEditingController();

  /// 最近使用过的电视（`host:port`）。
  List<String> _recentDevices = const [];

  /// 局域网扫描到的电视设备。
  List<CastDevice> _foundDevices = const [];

  String? _error;

  bool _sending = false;

  /// 扫描中。
  bool _scanning = true;

  /// 扫描失败或结果为空 ⇒ 允许手动输入 IP。
  bool _manualMode = false;

  /// 扫描提示文案（如「未扫描到设备，可手动输入 IP」）。
  String? _scanHint;

  @override
  void initState() {
    super.initState();
    _loadRecentDevices();
    _startScan();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadRecentDevices() async {
    final devices = await CastService.getRecentDevices();
    if (!mounted) return;
    setState(() => _recentDevices = devices);
  }

  /// 打开弹窗后立即自动扫描局域网设备。
  Future<void> _startScan() async {
    setState(() {
      _scanning = true;
      _manualMode = false;
      _scanHint = null;
    });
    List<CastDevice> found;
    try {
      found = await CastService.discoverDevices();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _foundDevices = const [];
        _manualMode = true;
        _scanHint = '扫描失败，可手动输入 IP';
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _foundDevices = found;
      if (found.isEmpty) {
        // 扫不到 ⇒ 切换到手填模式并给出提示。
        _manualMode = true;
        _scanHint = '未扫描到设备，可手动输入 IP';
      } else {
        _manualMode = false;
        _scanHint = null;
      }
    });
  }

  Future<void> _send(String hostPort) async {
    final invalid = CastService.validateHostPort(hostPort);
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final error = await widget.onSend(hostPort);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _error = error;
    });
    if (error == null) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.bgSurface,
      title: const Text('推送到 TV'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ===== 扫描中 =====
            if (_scanning) ...[
              Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: TechLoadingIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Text(
                    '正在扫描局域网电视…',
                    style: TextStyle(
                      fontSize: 13,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
            ],

            // ===== 扫描到的设备 =====
            if (!_scanning && _foundDevices.isNotEmpty) ...[
              Text(
                '扫描到的电视',
                style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.xs),
              ..._foundDevices.map(
                (d) => ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cast_connected, color: AppColors.primary),
                  title: Text(
                    d.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(
                    d.hostPort,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                  ),
                  onTap: _sending ? null : () => _send(d.hostPort),
                ),
              ),
              const Divider(height: AppSpacing.lg),
            ],

            // ===== 最近使用 =====
            if (!_scanning && _recentDevices.isNotEmpty) ...[
              Text(
                '最近使用的电视',
                style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.xs),
              ..._recentDevices.map(
                (d) => ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.tv, color: AppColors.primary),
                  title: Text(
                    d,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14),
                  ),
                  onTap: _sending ? null : () => _send(d),
                ),
              ),
              const Divider(height: AppSpacing.lg),
            ],

            // ===== 扫描失败/无结果 ⇒ 手填模式 =====
            if (_manualMode) ...[
              if (_scanHint != null)
                Text(
                  _scanHint!,
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
              Text(
                '手动输入电视 IP（仅局域网）',
                style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.xs),
              TextField(
                controller: _controller,
                keyboardType: TextInputType.text,
                style: TextStyle(color: AppColors.textPrimary),
                decoration: InputDecoration(
                  hintText: '例：192.168.1.20',
                  hintStyle: TextStyle(color: AppColors.textMuted),
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: _sending
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: TechLoadingIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send),
                    onPressed: _sending
                        ? null
                        : () => _send(_controller.text),
                  ),
                ),
                onSubmitted: _sending ? null : (_) => _send(_controller.text),
              ),
            ],

            // ===== 重新扫描 =====
            if (!_scanning) ...[
              const SizedBox(height: AppSpacing.sm),
              Row(
                children: [
                  TextButton.icon(
                    onPressed: _sending ? null : _startScan,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('重新扫描'),
                  ),
                  // 扫描成功时也允许用户主动切到手动输入（不阻断主流程）。
                  if (!_manualMode)
                    TextButton(
                      onPressed: _sending
                          ? null
                          : () => setState(() {
                                _manualMode = true;
                                _scanHint = null;
                              }),
                      child: const Text('手动输入 IP'),
                    ),
                ],
              ),
            ],

            if (_error != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                _error!,
                style: TextStyle(fontSize: 12, color: Color(0xFFFF6B6B)),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            Text(
              '需手机与电视连接同一局域网；本功能不支持公网/跨网投屏。',
              style: TextStyle(fontSize: 11, color: AppColors.textMuted),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
