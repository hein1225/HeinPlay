// 播放调试信息浮层（2026-11-09）
//
// 由「我的 → 软件设置 → 其他设置 → 播放调试信息」开关控制，默认关闭。
//
// 用途：播放时实时显示
//   · 播放参数：分辨率 / 帧率 / 编码 / 硬解状态 / 丢帧 / 音画同步 / 缓冲时长
//   · 网络参数：代理地址 / 起播耗时 / 分片请求数 / 实测下载速率 / 预取命中
//
// 设计约束：
//   · **只读**：不改变任何播放行为，仅采样 mpv 属性与代理侧计数。
//   · **低开销**：默认 1 秒采样一次，取属性走一次批量 IPC（getProperties）。
//   · **自绘**：不依赖额外依赖包，直接用 Text 拼一列，便于在 TV 上读。

import 'package:flutter/material.dart';

/// 一次采样得到的调试信息。
class DebugSnapshot {
  DebugSnapshot({
    required this.play,
    required this.network,
  });

  /// 播放参数（键值对，已格式化）。
  final Map<String, String> play;

  /// 网络参数。
  final Map<String, String> network;

  static final DebugSnapshot empty = DebugSnapshot(play: const {}, network: const {});
}

/// 调试信息浮层：右上角半透明面板。
class PlayerDebugOverlay extends StatefulWidget {
  const PlayerDebugOverlay({
    super.key,
    required this.snapshot,
  });

  final DebugSnapshot snapshot;

  @override
  State<PlayerDebugOverlay> createState() => _PlayerDebugOverlayState();
}

class _PlayerDebugOverlayState extends State<PlayerDebugOverlay> {
  @override
  Widget build(BuildContext context) {
    final snap = widget.snapshot;
    if (snap.play.isEmpty && snap.network.isEmpty) return const SizedBox.shrink();

    Widget section(String title, Map<String, String> rows) {
      if (rows.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Color(0xFF4FC3F7),
              fontSize: 12,
              fontWeight: FontWeight.bold,
              height: 1.4,
            ),
          ),
          for (final e in rows.entries)
            Text(
              '${e.key}: ${e.value}',
              style: const TextStyle(
                color: Color(0xFFE0E0E0),
                fontSize: 11,
                height: 1.35,
              ),
            ),
        ],
      );
    }

    final screenW = MediaQuery.of(context).size.width;
    return Positioned(
      right: 24,
      top: 64,
      child: IgnorePointer(
        child: Container(
          constraints: BoxConstraints(
              // 📐 宽度自适应：TV / 平板上限 340；手机按屏宽收窄
              //    （窄屏下 340 会几乎铺满整屏，把画面全遮住）。
              maxWidth: screenW < 500 ? screenW * 0.62 : 340.0,
            ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.62),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white24),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              section('播放参数', snap.play),
              const SizedBox(height: 8),
              section('网络参数', snap.network),
            ],
          ),
        ),
      ),
    );
  }
}
