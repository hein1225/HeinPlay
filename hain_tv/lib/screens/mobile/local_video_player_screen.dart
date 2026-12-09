import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../player/player_backend_factory.dart';
import '../../player/video_player_backend.dart';
import '../../models/play_record.dart' as models;
import '../../theme.dart';
import '../../services/local_video_service.dart';
import '../../services/play_record_service.dart';
import '../../services/user_data_service.dart' show PlayerBackendType;

/// 本地视频播放页（单机使用，无服务器也能看本机视频）。
///
/// 【为什么单独做一页，而不是复用影视播放页】
/// 影视播放页（MobilePlayerScreen）围绕「服务器剧集 / 多线路 / 续播」设计，
/// 依赖服务器返回的剧集列表与源信息；本地视频没有这些概念，
/// 强行复用会把一堆服务器逻辑带进单机路径，风险高。
/// 故本页只保留播放器必需的最小能力：画面、播放/暂停、进度拖动、标题。
///
/// 【播放链路】
/// 沙箱内绝对路径 → `file://` URL → [PlayerBackendFactory] 的 avplayer 后端
/// → video_player_ohos 转成 `fd://` 文件描述符交给系统 AVPlayer。
class LocalVideoPlayerScreen extends StatefulWidget {
  const LocalVideoPlayerScreen({
    super.key,
    required this.item,
    this.initialPosition = Duration.zero,
  });

  final LocalVideoItem item;

  /// 🔴 2026-11-04：**续播起点**（从播放记录恢复时传入）。
  final Duration initialPosition;

  /// 🔴 2026-11-04（华为应用商店审核意见：本地视频也应有播放记录）：
  /// 从**播放记录**进入本页的构造入口。
  ///
  /// 【为什么需要】播放记录里的本地视频条目只存了「路径 + 标题 + 进度」，
  ///   没有 [LocalVideoItem] 的完整信息（size/addedAt）⇒ 这里按路径重建。
  ///   文件若已被用户删除，则构造一个占位 item，由本页在打开失败时给出提示。
  factory LocalVideoPlayerScreen.fromPlayRecord(
    models.PlayRecord record, {
    LocalVideoItem? item,
  }) {
    final path = record.id;
    final name = path.split('/').last;
    return LocalVideoPlayerScreen(
      item:
          item ??
          LocalVideoItem(
            path: path,
            name: record.title.isNotEmpty ? record.title : name,
            size: 0,
            addedAt: record.saveTime,
          ),
      initialPosition: Duration(seconds: record.playTime),
    );
  }

  @override
  State<LocalVideoPlayerScreen> createState() => _LocalVideoPlayerScreenState();
}

class _LocalVideoPlayerScreenState extends State<LocalVideoPlayerScreen> {
  VideoPlayerBackend? _backend;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _ready = false;
  String? _error;

  /// 🔴 2026-11-04：周期写播放记录的定时器（每 5 秒一次）。
  Timer? _recordTimer;

  /// 🔴🔴🔴 2026-11-04（用户反馈：「本地视频播放没有横屏控件」）：
  /// 进入本页时**原始屏幕方向**，用于退出时恢复。
  ///
  /// 【为什么必须记录】`SystemChrome.setPreferredOrientations` 是**全局**设置，
  /// 一旦在这里锁成横屏，退出播放页后整个应用都会停在横屏 ⇒ 必须还原。
  Orientation? _originalOrientation;

  /// 🔴 2026-11-04：当前是否处于横屏。
  bool _landscape = false;

  /// 🔴 2026-11-04：控制条是否显示（自动隐藏）。
  bool _controlsVisible = true;

  Timer? _hideControlsTimer;

  @override
  void initState() {
    super.initState();
    _captureOriginalOrientation();
    _start();
  }

  /// 记录进入本页时的屏幕方向。
  void _captureOriginalOrientation() {
    final size = MediaQuery.of(context).size;
    _originalOrientation =
        size.width < size.height ? Orientation.portrait : Orientation.landscape;
    _landscape = _originalOrientation == Orientation.landscape;
  }

  Future<void> _start() async {
    try {
      // 🔴 2026-12-04：安卓/桌面工程**没有** avplayer 后端（那是鸿蒙独有的
      //   系统原生播放器），这里改用 mpv —— 本地文件兼容性同样好，
      //   且 mpv 支持 file:// / 本地路径直读。
      final backend = PlayerBackendFactory.create(PlayerBackendType.mpv);
      if (!mounted) {
        await backend.dispose();
        return;
      }
      _backend = backend;
      backend.fit = BoxFit.contain;

      _posSub = backend.positionStream.listen((p) {
        if (mounted) setState(() => _position = p);
      });
      _durSub = backend.durationStream.listen((d) {
        if (mounted) setState(() => _duration = d);
      });
      _playingSub = backend.playingStream.listen((v) {
        if (mounted) setState(() => _playing = v);
      });

      await backend.open(widget.item.playUrl);
      if (mounted) {
        setState(() => _ready = true);
      }
      // 🔴 2026-11-04：开始播放后启动控制条自动隐藏计时。
      _scheduleHideControls();

      // 🔴🔴🔴 2026-11-04（华为应用商店审核意见：本地视频也应有播放记录）：
      // **续播定位** —— 从播放记录进入时跳到上次位置。
      //
      // 【为什么放在 open 之后】AVPlayer 对本地文件必须先完成 prepare
      //   才接受 seek；open() 返回即代表首帧就绪。
      final resume = widget.initialPosition;
      if (resume > Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        try {
          await backend.seek(resume);
        } catch (e) {
          debugPrint('本地视频续播定位失败: $e');
        }
      }

      // 🔴 2026-11-04：**周期写播放记录**。
      // 【节流】每 5 秒写一次（写盘是 SharedPreferences，不能太频繁）。
      _recordTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        _saveProgress();
      });
    } catch (e) {
      if (mounted) {
        setState(() => _error = '本地视频播放失败：$e');
      }
    }
  }

  /// 🔴 2026-11-04：把当前进度写入**本地视频播放记录**。
  ///
  /// 【为什么不走 PlayRecordService.save】那条路会把记录**上传到 LunaTV
  ///   后端**⇒ 本机文件路径会泄露到服务器，且后端也认不出这条记录。
  ///   这里走 [PlayRecordService.saveLocalVideo]，只写本机。
  void _saveProgress() {
    if (!mounted) return;
    _writeProgress();
  }

  /// 🔴 2026-11-04：真正写进度（**不检查 mounted**）。
  ///
  /// 【为什么要拆开】`dispose()` 时 `mounted` 已经是 false，
  ///   若在 `_saveProgress` 里检查 mounted ⇒ 退出时的**最终进度会被丢掉**
  ///   （用户退出前最后几秒的进度不存 ⇒ 续播位置偏前）。
  ///   ⇒ dispose 里改调本方法（此时字段仍可读，只是不能 setState）。
  void _writeProgress() {
    final dur = _duration;
    final pos = _position;
    // 还没拿到时长/位置时不写（避免写出一堆 0 秒的脏记录）。
    if (dur <= Duration.zero) return;
    // 看完（或看到片尾）就删掉记录，避免「已看完」还占着一条。
    if (pos >= dur - const Duration(seconds: 10)) {
      PlayRecordService.deleteLocalVideoRecord(widget.item.path);
      return;
    }
    PlayRecordService.saveLocalVideo(
      path: widget.item.path,
      title: widget.item.name,
      position: pos,
      duration: dur,
    );
  }

  /// 🔴🔴🔴 2026-11-04（用户反馈：「本地视频播放没有横屏控件」）：
  /// 切换横屏 / 竖屏。
  ///
  /// 【为什么用 setPreferredOrientations 而不是只旋转 Widget】
  /// 系统的 `setPreferredOrientations` 会同时旋转**画面**与**系统 UI**
  /// （状态栏、导航栏），是真正的全屏横屏体验；
  /// 而 `Transform.rotate` 只是把画面转过来，系统栏还在，播放器 PlatformView
  /// 还会出现裁切/黑边。
  Future<void> _toggleOrientation() async {
    final size = MediaQuery.of(context).size;
    final isPortrait = size.width < size.height;
    try {
      if (isPortrait) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      } else {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      }
      if (mounted) {
        setState(() => _landscape = !isPortrait);
      }
    } catch (e) {
      debugPrint('本地视频横竖屏切换失败: $e');
    }
  }

  /// 退出时恢复进入本页前的屏幕方向。
  Future<void> _restoreOrientation() async {
    try {
      final original = _originalOrientation;
      if (original == Orientation.landscape) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      } else if (original == Orientation.portrait) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      }
    } catch (e) {
      debugPrint('本地视频恢复方向失败: $e');
    }
  }

  /// 🔴 2026-11-04：自动隐藏控制条（4 秒无操作后淡出，触摸画面唤回）。
  void _scheduleHideControls() {
    _hideControlsTimer?.cancel();
    _hideControlsTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleHideControls();
  }

  @override
  void dispose() {
    _recordTimer?.cancel();
    _hideControlsTimer?.cancel();
    // 🔴 2026-11-04：退出时恢复屏幕方向（setPreferredOrientations 是全局设置）。
    _restoreOrientation();
    // 🔴 2026-11-04：退出时**补写一次**最终进度
    //   （否则最后 5 秒内的进度会丢）。
    //   用 _writeProgress（不检查 mounted）—— dispose 时 mounted 已是 false。
    _writeProgress();
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _backend?.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: _backend == null
                ? const Center(child: CircularProgressIndicator())
                : Center(child: _backend!.buildVideoWidget()),
          ),
          // 🔴 2026-11-04：点击画面切换控制条显隐（横屏全屏观感）。
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              child: const SizedBox.expand(),
            ),
          ),
          // 顶部标题栏
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: AnimatedOpacity(
              opacity: _controlsVisible ? 1 : 0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_controlsVisible,
                child: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.arrow_back, color: Colors.white),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        Expanded(
                          child: Text(
                            widget.item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'NotoSansSC',
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        // 🔴🔴🔴 2026-11-04（用户反馈：「本地视频播放没有横屏控件」）：
                        // 横屏 / 竖屏切换按钮。
                        IconButton(
                          icon: Icon(
                            _landscape
                                ? Icons.screen_rotation_alt
                                : Icons.screen_rotation,
                            color: Colors.white,
                          ),
                          tooltip: _landscape ? '切换竖屏' : '切换横屏',
                          onPressed: _toggleOrientation,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 底部控制条
          if (_error == null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: AnimatedOpacity(
                opacity: _controlsVisible ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: SafeArea(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.sm,
                      ),
                      color: Colors.black54,
                      child: Row(
                        children: [
                          IconButton(
                            icon: Icon(
                              _playing ? Icons.pause : Icons.play_arrow,
                              color: Colors.white,
                            ),
                            onPressed: () async {
                              final backend = _backend;
                              if (backend == null) return;
                              if (_playing) {
                                await backend.pause();
                              } else {
                                await backend.play();
                              }
                              _scheduleHideControls();
                            },
                          ),
                          Expanded(
                            child: Slider(
                              value: _position.inMilliseconds
                                  .clamp(
                                    0,
                                    _duration.inMilliseconds > 0
                                        ? _duration.inMilliseconds
                                        : 1,
                                  )
                                  .toDouble(),
                              max: _duration.inMilliseconds > 0
                                  ? _duration.inMilliseconds.toDouble()
                                  : 1,
                              onChanged: (v) {
                                setState(() {
                                  _position = Duration(milliseconds: v.round());
                                });
                              },
                              onChangeEnd: (v) {
                                _backend?.seek(Duration(milliseconds: v.round()));
                              },
                              activeColor: AppColors.primary,
                              inactiveColor: Colors.white24,
                            ),
                          ),
                          Text(
                            '${_fmt(_position)} / ${_fmt(_duration)}',
                            style: const TextStyle(
                              fontFamily: 'NotoSansSC',
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: 'NotoSansSC',
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          if (_error == null && !_ready)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }
}
