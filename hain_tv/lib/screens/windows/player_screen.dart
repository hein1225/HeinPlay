import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';
import 'package:hain_tv/models/play_record.dart';
import 'package:hain_tv/models/source_option.dart';
import 'package:hain_tv/services/playback_activity.dart';
import 'package:hain_tv/models/skip_segment.dart';
import 'package:hain_tv/models/video_detail.dart';
import 'package:hain_tv/player/player_backend_factory.dart';
import 'package:hain_tv/player/mpv_desktop_backend.dart';
import 'package:hain_tv/player/vlc_backend.dart';
import 'package:hain_tv/player/video_player_backend.dart';
import 'package:hain_tv/player/switch_gate.dart';
import 'package:hain_tv/services/ad_filter_engine.dart';
import 'package:hain_tv/services/lunatv_service.dart';
import 'package:hain_tv/services/play_record_service.dart';
import 'package:hain_tv/services/playback_position_handoff.dart';
import 'package:hain_tv/services/user_data_service.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/widgets/common/tech_loading_indicator.dart';
import 'package:hain_tv/widgets/windows/skip_config_dialog.dart';
import 'package:hain_tv/platform/device_utils.dart';
import 'package:hain_tv/platform/desktop_fullscreen_mixin.dart';
import 'package:hain_tv/platform/windows_window_utils.dart';
import 'package:hain_tv/utils/app_logger.dart';
import 'package:hain_tv/utils/windows_logger.dart';
import 'package:hain_tv/widgets/tv/focusable.dart';

class WindowsPlayerScreen extends StatefulWidget {
  final VideoDetail videoDetail;
  final int episodeIndex;
  final List<SourceOption>? sources;
  final ValueNotifier<List<SourceOption>>? sourcesNotifier;
  final int initialSourceIndex;
  final PlayerBackendType playerBackend;
  final int initialPositionMs;

  WindowsPlayerScreen({
    super.key,
    required this.videoDetail,
    this.episodeIndex = 0,
    this.sources,
    this.sourcesNotifier,
    this.initialSourceIndex = 0,
    this.playerBackend = PlayerBackendType.exo,
    this.initialPositionMs = 0,
  });


  @override
  State<WindowsPlayerScreen> createState() => _WindowsPlayerScreenState();
}

class _WindowsPlayerScreenState extends State<WindowsPlayerScreen>
    with DesktopFullscreenMixin<WindowsPlayerScreen> {
  late VideoDetail _currentVideoDetail;
  late int _currentSourceIndex;
  // 记录进入播放页时详情页选中的源标识，用于 sourcesNotifier 更新后
  // 仍能准确找回当前源，避免仅依赖 VideoDetail 的 source/id 匹配失败
  // 导致播放源被重置到列表首位。
  String? _initialSourceKey;
  VideoPlayerBackend? _backend;

  /// 🔴🔴🔴 2026-11-16：**被停放的旧后端**（切播放器后端时用）。
  ///
  /// 切换后端时**不释放**旧后端（原生释放会在平台线程阻塞十几秒 ⇒ 界面假死，
  /// 详见 [_stopSaveAndReleaseBackend] 的 deferNativeDispose 说明），而是停放在
  /// 这里，等离开播放页时统一释放。
  ///
  /// 上限 3 个：正常用户最多来回切几次；超出时丢弃最旧的（它已被新实例取代，
  /// mpv 壳侧靠代际机制保证不会误关新实例）。
  final List<VideoPlayerBackend> _parkedBackends = <VideoPlayerBackend>[];

  /// 桌面 mpv 的 Flutter 外部纹理 id（原生经事件通道回传）。
  /// 非空时用 `Texture(textureId)` 叠加出画，见 [_buildVideoLayer]。
  int? _mpvTextureId;

  /// 起播纹理预热：驱动 Flutter 持续产帧，催促 native 的首次 populate。
  ///
  /// 🔴 为什么需要：native 侧 render context 要等到**首次 populate** 才创建
  ///    （那时才拿到 Flutter 的 GL 上下文），而 mpv 又要等 render context
  ///    才能 loadfile 出帧。于是「没有帧 ⇒ Flutter 不重绘 ⇒ populate 不来 ⇒
  ///    没有帧」形成闭环，实测每次干等 15 秒（23:30:38 open → 23:30:53 populate）。
  ///    这里每 80ms 主动 setState 一次，强制 Flutter 产帧并采样外部纹理。
  ///
  /// ⚠️ 不能用 `_mpvTextureId != null` 当跳过条件：textureId 在 init 阶段就已
  ///    回传（tid=93825295593600），但 populate 一次都没发生 —— 有 id ≠ 已采样。
  int _textureWarmupTick = 0;
  Timer? _textureWarmupTimer;

  void _startTextureWarmup() {
    _textureWarmupTimer?.cancel();
    _textureWarmupTimer = null;
    // 🔴🔴 2026-11-21：**纹理预热只对 mpv 后端有意义**。
    //
    //   这套「每 80ms 强制 setState + 换 Key 逼 raster 线程采样外部纹理」
    //   的机制是给 **mpv 的 D3D11 外部纹理**用的（mpv 首帧不 populate ⇒ 黑屏）。
    //   VLC 走的是**软件纹理**（libvlc 回调 RGBA 到内存），由 libvlc 自己的
    //   vout 线程持续产帧，根本不需要催 populate。
    //   此前切到 VLC 也会空跑这 8 秒（每 80ms 一次 setState ⇒ 持续重建部件树），
    //   白白占用主 isolate，正是「切换到 VLC 时界面发木」的一部分原因。
    if (_currentPlayerBackend != PlayerBackendType.mpv) {
      debugPrint('[MPV-DIAG] 跳过起播纹理预热（非 mpv 后端）');
      return;
    }
    debugPrint('[MPV-DIAG] 起播纹理预热开始：主动驱动重绘，催促首次 populate');
    _textureWarmupTimer = Timer.periodic(const Duration(milliseconds: 80), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() => _textureWarmupTick++);
    });
    // 兜底：最多催 8 秒。链路一旦打通，mpv 自己的帧会持续驱动重绘。
    Timer(const Duration(seconds: 8), () {
      if (_textureWarmupTimer != null) {
        _textureWarmupTimer!.cancel();
        _textureWarmupTimer = null;
        debugPrint('[MPV-DIAG] 起播纹理预热结束（8 秒上限）');
      }
    });
  }

  /// 包一层预热用的纹理层。
  ///
  /// 🔴 不能只 `setState` 重建：`Texture(textureId:)` 的 id 不变时
  ///    `updateRenderObject` 不会 `markNeedsPaint`，该 RenderObject 保持干净，
  ///    引擎可能直接复用上一帧 layer tree —— raster 线程**根本不采样**外部纹理，
  ///    populate 依旧不会来。用随 tick 变化的 Key 强制重建这一层。
  Widget _warmupTexture(int textureId) {
    final t = _textureWarmupTick;
    if (t == 0) return Texture(textureId: textureId);
    return RepaintBoundary(
      key: ValueKey<int>(t),
      child: Texture(textureId: textureId),
    );
  }

  /// 上一次上报给壳的视频层物理像素尺寸（避免每帧重复下发）。
  int _reportedViewW = 0;
  int _reportedViewH = 0;

  /// 把视频层控件的**物理像素**尺寸上报给桌面 mpv 壳。
  ///
  /// 🔴🔴🔴 2026-10-22 Windows 黑屏根因（关键，且极易漏）：
  ///   TV 版 `lib/screens/tv/player_screen.dart` 里有 `_reportVideoViewSize()`
  ///   + `LayoutBuilder` 上报控件尺寸，但 **Windows 版走的是本文件
  ///   `lib/screens/windows/player_screen.dart`，这里从来没有上报过**。
  ///   于是壳侧 `g_mpv.view_w/view_h` 恒为 0，pump 的尺寸决策只能退到
  ///   `video-out-params`（视频自身尺寸 1920x1080），而引擎回调 populate
  ///   按控件尺寸（1264x681）要纹理 → 两者不符 → 每帧互相重建 →
  ///   共享句柄每帧被换掉 → 引擎采样的永远是空纹理 →
  ///   **点播/直播都黑屏，且不报任何错**（用户实测现象）。
  ///
  ///   实测日志铁证：56 秒内 1251 条「D3D11 纹理已重建」，
  ///   尺寸在 1920x1080 ⇄ 1264x681 之间每 10~20ms 交替一次。
  void _reportVideoViewSize(BoxConstraints constraints) {
    final backend = _backend;
    if (backend == null) return;
    if (!constraints.hasBoundedWidth || !constraints.hasBoundedHeight) return;
    // 🔴🔴 必须 duck-typing，**不能**写 `backend is MpvDesktopBackend`！
    //    本文件下方 _attachMpvTextureListener 已有血泪教训：`is` 判断在
    //    AOT release 下没有命中（见那段注释的 78 真机日志实证）。
    //    若这里也用 `is`，则 setViewSize 永远不会下发 → view_w 恒为 0
    //    → 又回到黑屏。只认「暴露了 updateViewSize 这个能力」。
    final dynamic dyn = backend;
    void Function(int, int)? update;
    try {
      final Object? fn = dyn.updateViewSize;
      if (fn is void Function(int, int)) update = fn;
    } catch (_) {
      update = null;
    }
    if (update == null) return;
    final dpr = MediaQuery.of(context).devicePixelRatio;
    final w = (constraints.maxWidth * dpr).round();
    final h = (constraints.maxHeight * dpr).round();
    if (w <= 0 || h <= 0) return;
    if (w == _reportedViewW && h == _reportedViewH) return;
    _reportedViewW = w;
    _reportedViewH = h;
    debugPrint('[MPV-DIAG] 视频层尺寸上报 ${w}x$h '
        '(逻辑 ${constraints.maxWidth.toStringAsFixed(1)}x'
        '${constraints.maxHeight.toStringAsFixed(1)} dpr=$dpr)');
    update(w, h);
  }

  final PlayerSwitchGate _switchGate = PlayerSwitchGate();
  late int _currentEpisodeIndex;
  bool _controlsVisible = true;
  /// 控制栏键盘焦点态：按下方向键“下”激活后，方向键在控制栏按钮间移动、
  /// 回车激活当前按钮，不再做快退快进 / 播放暂停。控制栏隐藏时复位。
  bool _controlBarFocused = false;
  /// 控制栏当前聚焦按钮索引（对应 [_controlBarButtons] 列表）。
  int _controlFocusIndex = 0;
  bool _playing = true;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffered = Duration.zero;

  bool _initialized = false;
  String? _error;
  bool _switchingSource = false;
  late PlayerBackendType _currentPlayerBackend;

  /// 🔴🔴🔴 2026-11-17：**按后端分别记忆画面比例**（此前是全局一个值）。
  ///
  /// 【为什么必须分后端】
  ///   用户实测反馈：「**mpv 播放器并没有两侧黑边，只有 vlc 播放时才会有**」。
  ///   ⇒ 两条路径的适配位置不同，黑边只出现在 VLC 一侧：
  ///     · mpv ：原生把画面渲染进 **控件尺寸**的 FBO（原生日志「渲染尺寸
  ///             1582x853（来源 view）」），Flutter 侧是**裸 Texture 铺满**
  ///             （无 FittedBox）⇒ mpv 路径的画面**天然占满整个窗口**；
  ///     · VLC ：libvlc 的纹理是**源帧尺寸**（真机日志「视频尺寸=1920x1090
  ///             宽高比=1.761」），Dart 侧 `vlc_player` 再用
  ///             `FittedBox(contain)` 把它塞进控件（1582x853，比例 1.854）
  ///             ⇒ 比例不等 ⇒ **左右各留一条黑边**（每边 ≈ 32 逻辑像素）。
  ///   ⇒ 黑边是 **Dart 侧二次适配**造成的，不是 libvlc、也不是 monitor-par。
  ///
  /// 【本轮处置（2026-11-21 用户复核后调整）】
  ///   用户反馈：「**去除黑边并不是简单的把默认改为"填充"**；如果本身去除不了
  ///   就保持"原始比例"」。
  ///   ⇒ 上一轮把 VLC 默认改成 `cover`（靠裁切掩盖黑边）**撤回**：
  ///     · `cover` 会把 16:9 内容在宽窗口里**裁掉上下 ~2.6%**（画面被放大、
  ///       构图被切），属于「用裁切换无黑边」，不是真去黑边；
  ///     · 两侧黑边的**几何成因**是「窗口比例 ≠ 片源 DAR」：片源显示宽高比
  ///       1.761（libvlc 上报的 1920x1090，已含 SAR 修正），而窗口视频区更宽
  ///       ⇒ 想既不裁切也不拉伸地铺满，在数学上**不可能**（除非窗口形状恰好
  ///       等于片源比例）。
  ///   ⇒ 现在**两个后端统一为 contain（原始比例）**：同一片源、同一视频区，
  ///     mpv 与 VLC 的 letterbox 几何完全一致（上轮已修掉旧 FittedBox
  ///     「自身收缩到子控件比例」的缺陷），VLC 不再比 mpv 多出黑边。
  ///   「填充/拉伸」仍保留在「画面比例」按钮上供用户**主动**选择。
  ///   用户在「画面比例」按钮上的选择按后端分别记忆，切换后端不会互相污染。
  BoxFit _mpvFit = BoxFit.contain;
  BoxFit _vlcFit = BoxFit.contain;

  /// 当前生效的画面比例（按后端取值）。
  BoxFit get _videoFit =>
      _currentPlayerBackend == PlayerBackendType.vlc ? _vlcFit : _mpvFit;

  /// 写入当前后端对应的比例档位（供「画面比例」按钮循环切换）。
  void _setVideoFit(BoxFit value) {
    if (_currentPlayerBackend == PlayerBackendType.vlc) {
      _vlcFit = value;
    } else {
      _mpvFit = value;
    }
  }
  double _playbackSpeed = 1.0;

  // 快进/快退手势标识
  bool _gestureIndicatorVisible = false;
  String _gestureIndicatorText = '';
  IconData _gestureIndicatorIcon = Icons.fast_forward;
  Timer? _gestureIndicatorTimer;

  // Windows 小窗播放状态
  bool _isMiniPlayer = false;
  bool _togglingMiniPlayer = false;
  Rect? _previousWindowBounds;
  TitleBarStyle _previousTitleBarStyle = TitleBarStyle.normal;
  bool _isAlwaysOnTop = false;
  bool _wasFullScreenBeforeMini = false;

  // Windows 全屏鼠标自动隐藏（仅全屏时启用）
  /// 鼠标无操作自动隐藏定时器。
  Timer? _mouseInactivityTimer;
  /// 当前光标是否已隐藏。
  bool _isCursorHidden = false;
  /// 鼠标无操作多少秒后自动隐藏光标。
  static Duration _kMouseHideDelay = Duration(seconds: 5);

  /// window_manager 的 SetMaximumSize 不支持 Size.infinite（会传一个异常值给
  /// Windows MINMAXINFO，导致窗口最大尺寸被限制为 0 或极小值），因此用一个大尺寸
  /// 常量代替“无限制”。
  static Size _kUnboundedSize = Size(100000, 100000);

  /// 普通窗口最小尺寸，进入/恢复普通模式时使用。
  static Size _kNormalMinSize = Size(900, 600);

  /// 小窗模式最小尺寸。
  static Size _kMiniMinSize = Size(320, 180);

  /// 判断保存的窗口边界是否为正常窗口尺寸。
  bool _isValidNormalBounds(Rect? bounds) {
    if (bounds == null) return false;
    return bounds.width >= _kNormalMinSize.width &&
        bounds.height >= _kNormalMinSize.height;
  }

  /// 判断窗口边界是否接近屏幕尺寸（用于排除全屏状态）。
  bool _isNearScreenSize(Rect bounds) {
    try {
      final view = View.of(context);
      final pixelRatio = view.devicePixelRatio;
      final displaySize = view.display.size;
      final screenWidth = displaySize.width / pixelRatio;
      final screenHeight = displaySize.height / pixelRatio;
      return bounds.width >= screenWidth * 0.95 &&
          bounds.height >= screenHeight * 0.95;
    } catch (e) {
      return false;
    }
  }

  EpisodeSkipConfig? _skipConfig;
  bool _skipConfigLoading = false;
  final Set<String> _skippedSegments = {};
  bool _autoNextTriggered = false;

  /// 记录最近一次触发片头片尾跳过 seek 的时间，避免 seek 后位置未立即更新导致重复触发。
  DateTime? _lastSkipSeekAt;

  final List<StreamSubscription> _subscriptions = [];

  /// 全局播放活动会话 id（后台测速据此让路），dispose 时释放。
  int? _playbackSessionId;
  Timer? _controlsTimer;
  Timer? _clockTimer;
  Timer? _autoSwitchTimer;
  Timer? _readyRecoveryTimer;
  /// 「就绪后再定位」定时器：起播慢的后端（VLC / 弱源）在 open 返回时
  /// `_duration` 仍为 0，此时不能把续播恢复点钳成 0（否则从头播）。
  /// 等时长上报后再 seek 到恢复点。
  Timer? _initialPositionRestoreTimer;
  DateTime _currentTime = DateTime.now();

  // 固定快进快退步长
  static const int _seekStep = 20;
  static const int _controlsAutoHideSeconds = 10;
  late int _pendingInitialPositionMs;
  bool _isRecordSaveThrottled = false;
  bool _recordSaveInFlight = false;

  // 标记是否有弹窗打开，打开时禁止控制栏自动隐藏。
  bool _dialogOpen = false;

  /// 最近一次切换集数/源的时间，用于跳过片头片尾时避免初始化阶段位置抖动。
  DateTime? _episodeSwitchAt;

  List<SourceOption> get _sources =>
      widget.sourcesNotifier?.value ?? widget.sources ?? [];
  bool get _canSwitchSource => _sources.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _currentVideoDetail = widget.videoDetail;
    _currentEpisodeIndex = widget.episodeIndex;
    _currentSourceIndex = widget.initialSourceIndex.clamp(
      0,
      _sources.isEmpty ? 0 : _sources.length - 1,
    );
    _initialSourceKey =
        _sources.isNotEmpty && _currentSourceIndex < _sources.length
        ? '${_sources[_currentSourceIndex].source}+${_sources[_currentSourceIndex].id}'
        : '${_currentVideoDetail.source}+${_currentVideoDetail.id}';
    _currentPlayerBackend = widget.playerBackend;
    // 若传入的后端在当前平台不可用，回退到平台默认。
    if (!PlayerBackendFactory.availableBackends.contains(
      _currentPlayerBackend,
    )) {
      _currentPlayerBackend = PlayerBackendFactory.platformDefault;
    }
    _pendingInitialPositionMs = widget.initialPositionMs;
    widget.sourcesNotifier?.addListener(_onSourcesChanged);
    _loadSkipConfig();
    // 申请播放会话：后台测速据此给播放缓冲让路
    _playbackSessionId = PlaybackActivity.instance.openSession();
    // 🔴 2026-10-23：上报当前播放的源，供测速跳过该源（只识别分辨率）。
    _syncPlaybackSourceKey();
    // 播放页一打开就可能在拉流（open→initialize→play），
    // 起播加载阶段同样需要带宽，先行标记为取流中。
    PlaybackActivity.instance.reportPlaying(_playbackSessionId ?? -1, true);
    _initBackend();
    _initWakelock();
    _startClock();
    initWindowsFullscreen();
    _resetMouseTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) {
        HardwareKeyboard.instance.addHandler(_handleHardwareKeyEvent);
      }
      if (DeviceUtils.isDesktop && mounted) {
        try {
          final bounds = await windowManager.getBounds();
          if (_isValidNormalBounds(bounds) && !_isNearScreenSize(bounds)) {
            _previousWindowBounds = bounds;
          } else {
            _previousWindowBounds = null;
          }
          debugPrint('Windows 播放页初始化保存窗口边界: $_previousWindowBounds');
        } catch (e) {
          debugPrint('Windows 播放页初始化保存窗口边界失败: $e');
        }
      }
    });
  }

  Future<void> _initWakelock() async {
    try {
      await WakelockPlus.enable();
      debugPrint('PlayerScreen: 已启用屏幕常亮');
    } catch (e) {
      debugPrint('PlayerScreen: 启用屏幕常亮失败: $e');
    }
  }

  void _startClock() {
    _currentTime = DateTime.now();
    _clockTimer = Timer.periodic(Duration(minutes: 1), (_) {
      if (mounted) {
        setState(() => _currentTime = DateTime.now());
      }
    });
  }

  String _formatClock(DateTime time) {
    final h = time.hour.toString().padLeft(2, '0');
    final m = time.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  Future<void> _loadSkipConfig() async {
    final source = _currentVideoDetail.source;
    final id = _currentVideoDetail.id;
    if (source.isEmpty || id.isEmpty) return;

    setState(() => _skipConfigLoading = true);
    final response = await LunaTVService.getSkipConfigs(
      source: source,
      id: id,
      title: _currentVideoDetail.title,
      year: _currentVideoDetail.year,
      doubanId: _currentVideoDetail.doubanId,
      forceRefresh: true,
    );
    if (mounted) {
      setState(() {
        _skipConfigLoading = false;
        if (response.success && response.data != null) {
          _skipConfig = response.data;
          debugPrint(
            '跳过配置加载成功: source=$source id=$id segments=${_skipConfig!.segments.length}',
          );
          // 配置加载后立即检查当前位置是否处于片头片尾区间，
          // 避免网络较慢时初始化阶段已经错过了 _openEpisode 的 startAt。
          _checkSkipSegments(_position);
        } else {
          debugPrint(
            '跳过配置加载失败或为空: source=$source id=$id error=${response.message}',
          );
        }
      });
    }
  }

  Future<void> _saveSkipConfig(List<SkipSegment> segments) async {
    final source = _currentVideoDetail.source;
    final id = _currentVideoDetail.id;
    if (source.isEmpty || id.isEmpty) return;

    final response = await LunaTVService.setSkipConfigs(
      source: source,
      id: id,
      title: _currentVideoDetail.title,
      year: _currentVideoDetail.year,
      doubanId: _currentVideoDetail.doubanId,
      segments: segments,
    );
    if (mounted && response.success && response.data != null) {
      setState(() {
        _skipConfig = response.data;
        _skippedSegments.clear();
        _lastSkipSeekAt = null;
        _autoNextTriggered = false;
      });
    }
  }

  void _onDurationUpdate(Duration duration) {
    if (!mounted) return;
    setState(() => _duration = duration);
    // 如果因超时/异常导致界面显示了播放失败提示，但实际视频已初始化成功（获取到有效时长），
    // 则取消待执行的自动换源并清除错误。
    // 注意：这里**不能**加 `!_initialized` 守卫 —— 超时分支会先把 `_initialized` 置 true，
    // 加了守卫等于把本「清错误」逻辑自己关掉，于是出现「视频已经在播放、却仍显示播放失败」
    // （open 实际耗时 > openTimeout，但随后仍成功起播）。改用时长阈值 >1s 规避插件对
    // 直播/异常流的瞬时假时长（如 1ms）。
    final pendingAutoSwitch =
        _error == '播放失败，即将进行自动换源' ||
        _error == '播放失败，请手动更换播放源' ||
        _error == '播放失败，请尝试切换播放源';
    if (duration.inMilliseconds > 1000 && pendingAutoSwitch) {
      _autoSwitchTimer?.cancel();
      _autoSwitchTimer = null;
      setState(() {
        _error = null;
        _initialized = true;
      });
    }
    // 起播窗口结束（时长已到 ⇒ 首帧/媒体已就绪）：让后台测速恢复常规档位。
    if (duration.inMilliseconds > 1000) {
      PlaybackActivity.instance.reportStarting(_playbackSessionId ?? -1, false);
    }
  }

  /// [autoOpen] 为 true 时，建好后端后立即起播当前集（首播路径）。
  ///
  /// 🔴 2026-10-23：切集路径需要「只重建后端、不自动起播」，
  ///   否则会与 [_openEpisodeImpl] 形成递归（建后端 → 起播 → 释放后端 → 重建 → …）。
  Future<void> _initBackend({bool autoOpen = true}) async {
    final backend = PlayerBackendFactory.create(_currentPlayerBackend);
    _backend = backend;
    _backend?.fit = _videoFit;
    // 🔴 桌面 mpv 出画：原生异步回传 textureId，须「挂载 → 等 id → setState 重建」。
    //    换后端必须丢弃旧 id，否则会继续渲染已 dispose 的后端纹理。
    _mpvTextureId = null;
    // 🔴🔴 2026-10-23 修复「vlc 切回 mpv 后播放比例异常、且无法再改比例」：
    //   视频层尺寸上报带去重缓存（尺寸没变就不重复上报），而 native 侧 FBO
    //   是按**上一次上报的尺寸**建的。切到 VLC 时视频层换成 libvlc 的
    //   PlatformView，切回 mpv 时又换回 Texture —— 若缓存命中导致「不再上报」，
    //   native 侧 FBO 尺寸就停留在旧值 → 画面按旧尺寸渲染 → 比例错乱；
    //   而比例设置本身也是按该尺寸换算的，所以「改了也不生效」。
    //   日志实证：切回 mpv 后**没有**出现「[MPV-DIAG] 视频层尺寸上报」，
    //   而首次进入 mpv 播放时是有的（1264x681）。
    //   故换后端时清空缓存，强制下一次 build 重新上报当前控件尺寸。
    _reportedViewW = 0;
    _reportedViewH = 0;
    // 🔴🔴 2026-10-21 点播黑屏真因（日志实锤）：
    //    原先写的是 `if (backend is MpvDesktopBackend)`。78 真机日志里
    //    整段点播**从未出现**「桌面播放页收到 mpv textureId」，而同一次运行
    //    的直播段（live_player.dart 用的是按能力判断）正常打印
    //    「直播页收到 mpv textureId=...」并出画。
    //    结论：`is MpvDesktopBackend` 在 AOT release 下没有命中，
    //    监听器从未挂上 → `_mpvTextureId` 恒为 null → `Texture(textureId)`
    //    那一层永远不构建 → 壳侧渲染帧涨到 #301、share_ok=yes、FBO 无错，
    //    但 Flutter 一次都不来采样（populate=0）→ 有声音无画面。
    //    改为 duck-typing：只认「暴露了 textureReadyStream 这个能力」，不认类型。
    {
      Stream<int>? stream;
      try {
        final dynamic dyn = backend;
        final Object? s = dyn.textureReadyStream;
        if (s is Stream<int>) stream = s;
      } catch (_) {
        stream = null;
      }
      debugPrint('[MPV-DIAG] 桌面 attach backend=${backend.runtimeType} '
          'stream=${stream == null ? "null" : "ok"}');
      if (stream != null) {
        _subscriptions.add(
          stream.listen((tid) {
            if (!mounted) return;
            debugPrint('桌面播放页收到 mpv textureId=$tid，重建视频层出画');
            setState(() => _mpvTextureId = tid);
          }),
        );
        // 时序兜底：init 通常早于本监听建立，那一帧事件已经丢了，
        // 订阅后立刻主动读一次当前值。
        try {
          final dynamic dyn = backend;
          final Object? cur = dyn.currentTextureId;
          if (cur is int && cur >= 0) {
            debugPrint('桌面播放页补取 mpv textureId=$cur（监听建立时已有）');
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              setState(() => _mpvTextureId = cur);
            });
          }
        } catch (_) {}
      }
    }
    _subscriptions
      ..add(
        backend.positionStream.listen((position) {
          _reportBufferHealth(position);
          if (!mounted) return;
          _position = position;
          // 只有当控制栏（进度条）真的在画面上时才重建 UI。
          //
          // 位置流是 200ms 一跳的常驻定时器：此前无条件 setState 会让整页
          // （含视频层）每秒重建 5 次，raster 线程被反复打断 → 画面「一卡一卡」，
          // 且与焦点/鼠标操作无关。控制栏隐藏时进度条不渲染，此处的 setState
          // 纯属浪费；下次显示控制栏时会用最新值重建，不存在显示滞后。
          if (_controlsVisible) setState(() {});
          _checkSkipSegments(position);
          _savePlayRecordThrottled();
        }),
      )
      ..add(backend.durationStream.listen(_onDurationUpdate))
      ..add(
        backend.bufferedStream.listen((buffered) {
          if (!mounted) return;
          _buffered = buffered;
          if (_controlsVisible) setState(() {});
        }),
      )
      ..add(
        backend.playingStream.listen((playing) {
          PlaybackActivity.instance.reportPlaying(_playbackSessionId ?? -1, playing);
          if (mounted) setState(() => _playing = playing);
        }),
      )
      ..add(
        backend.completedStream.listen((_) {
          if (mounted &&
              !_autoNextTriggered &&
              _currentEpisodeIndex < _currentVideoDetail.episodes.length - 1) {
            _autoNextTriggered = true;
            debugPrint('播放器报告播放完成，触发下一集');
            _nextEpisode();
          }
        }),
      );

    // 🔴 2026-10-23：首播必须带 isFirstOpen —— 后端刚由本方法建好，
    //   若 _openEpisodeImpl 走「切集释放」分支会把它置空，
    //   `_backend?.open(...)` 被 ?. 短路，open() 根本不执行，
    //   表现为「尝试播放」后直接超时、屏幕上无任何画面。
    if (autoOpen) {
      await _openEpisodeImpl(_currentEpisodeIndex, isFirstOpen: true);
    }
  }

  void _safeSeekToSeconds(double targetSeconds) {
    if (_backend == null || _duration.inMilliseconds <= 0) return;
    final currentMs = _position.inMilliseconds;
    var targetMs = (targetSeconds * 1000).toInt();
    // 避免跳到片尾导致播放器卡死，最多跳到总时长前 500ms
    final maxMs = _duration.inMilliseconds - 500;
    if (targetMs > maxMs) targetMs = maxMs;
    if (targetMs < 0) targetMs = 0;
    // 目标与当前位置太近时不执行 seek，减少抖动
    if ((targetMs - currentMs).abs() < 500) return;
    _backend?.seek(Duration(milliseconds: targetMs));
  }

  void _checkSkipSegments(Duration position) {
    // 刚切换集数/源的前 2 秒内不处理跳过/自动下一集，避免初始化阶段位置抖动导致误触发。
    final switchAt = _episodeSwitchAt;
    if (switchAt != null &&
        DateTime.now().difference(switchAt) < Duration(seconds: 2)) {
      return;
    }

    final seconds = position.inMilliseconds / 1000.0;
    final totalSeconds = _duration.inMilliseconds / 1000.0;
    if (totalSeconds <= 0) return;

    // 跳过 seek 冷却：触发一次跳过后 3 秒内不再重复触发，避免 seek 后画面未更新
    // 导致位置流仍报告在片头片尾区间内而连续 seek。
    final skipSeekCooldown =
        _lastSkipSeekAt != null &&
        DateTime.now().difference(_lastSkipSeekAt!) <
            Duration(seconds: 3);

    if (_skipConfig != null && _skipConfig!.segments.isNotEmpty) {
      for (final segment in _skipConfig!.segments) {
        final key = '${segment.type}_${segment.start}_${segment.end}';
        if (!segment.autoSkip) continue;

        // 过滤时长异常/超出总时长的无效 segment
        if (segment.end - segment.start < 1.0) continue;
        if (segment.type == 'opening' && segment.end >= totalSeconds - 1.0) {
          continue;
        }
        if (segment.type == 'ending' && segment.start <= 1.0) continue;

        final inSegment = seconds >= segment.start && seconds <= segment.end;
        final passedSegment = seconds > segment.end + 0.5;

        if (inSegment) {
          if (skipSeekCooldown) {
            // 冷却期内仅打印一次日志，避免刷屏
            if (!_skippedSegments.contains(key)) {
              debugPrint(
                '跳过片段冷却中: type=${segment.type} start=${segment.start} end=${segment.end}',
              );
              _skippedSegments.add(key);
            }
            continue;
          }
          // 仅在首次触发时打印日志，但允许重复 seek 直到真正离开片段。
          if (!_skippedSegments.contains(key)) {
            debugPrint(
              '触发跳过片段: type=${segment.type} start=${segment.start} end=${segment.end}',
            );
          }
          // 跳到片段结束后 0.3 秒处，减少跳转到非关键帧导致画面卡住的概率；
          // 同时仍保留少量缓冲余量，避免解码器停在片尾关键帧上。
          _lastSkipSeekAt = DateTime.now();
          _safeSeekToSeconds(segment.end + 0.3);
          break;
        } else if (passedSegment && !_skippedSegments.contains(key)) {
          // 播放器位置已确实越过片段，才标记为已跳过，避免 seek 失效后不再重试。
          _skippedSegments.add(key);
          debugPrint(
            '跳过片段已生效: type=${segment.type} end=${segment.end} current=$seconds',
          );
        }
      }
    }

    // 总时长过短（如 HLS 直播或解析异常）时不触发片尾下一集
    if (totalSeconds <= 10) return;

    if (!_autoNextTriggered &&
        _skipConfig != null &&
        _skipConfig!.segments.isNotEmpty) {
      for (final segment in _skipConfig!.segments) {
        // 只有片尾类型的 segment 才允许触发自动下一集
        if (segment.type != 'ending' || !segment.autoNextEpisode) continue;
        var remainingTime = segment.remainingTime;
        if (remainingTime == null) {
          remainingTime = totalSeconds - segment.start;
        }
        // 限制 remainingTime 不超过实际剩余时长，且不超过总时长一半，
        // 避免播放器报告错误时长时误触发。
        final actualRemaining = totalSeconds - segment.start;
        if (remainingTime > actualRemaining) remainingTime = actualRemaining;
        // 小于 1 秒视为无效，防止立即触发下一集导致卡死
        if (remainingTime < 1.0) continue;
        // 超过总时长一半视为异常配置，不触发
        if (remainingTime > totalSeconds * 0.5) continue;
        if (totalSeconds - seconds <= remainingTime) {
          _autoNextTriggered = true;
          debugPrint(
            '触发自动下一集: type=${segment.type} remainingTime=$remainingTime',
          );
          _nextEpisode();
          return;
        }
      }
    }

    // 兜底：即使没有片尾跳过配置，播放到最后 3 秒也自动下一集
    const fallbackRemaining = 3.0;
    if (!_autoNextTriggered &&
        _currentEpisodeIndex < _currentVideoDetail.episodes.length - 1 &&
        totalSeconds - seconds <= fallbackRemaining) {
      _autoNextTriggered = true;
      debugPrint('触发片尾自动下一集: position=$seconds total=$totalSeconds');
      _nextEpisode();
    }
  }

  /// 等待播放器报告有效时长，超时返回 false。
  Future<bool> _waitForPlayerReady(Duration timeout) async {
    if (_duration.inMilliseconds > 0) return true;
    final start = DateTime.now();
    while (DateTime.now().difference(start) < timeout) {
      if (_duration.inMilliseconds > 0) return true;
      await Future.delayed(Duration(milliseconds: 200));
    }
    return _duration.inMilliseconds > 0;
  }

  /// 「就绪后再定位」：起播慢的后端（VLC / 弱源）在 open() 返回时
  /// `_duration` 仍为 0，此时若直接用 `_duration` 给恢复点做上限钳制，
  /// 恢复点会被压成 0 —— 新后端便从头播放（实测 mpv→vlc 切到 1311s 处
  /// 却从 0 开始播）。这里挂一个定时器轮询时长，一旦拿到有效时长就 seek
  /// 到恢复点；超时仍未就绪则放弃定位（绝不阻断播放）。
  static const Duration _kInitialPositionRestoreTimeout = Duration(seconds: 30);

  void _scheduleInitialPositionRestore() {
    _initialPositionRestoreTimer?.cancel();
    final targetMs = _pendingInitialPositionMs;
    final deadline = DateTime.now().add(_kInitialPositionRestoreTimeout);
    _initialPositionRestoreTimer = Timer.periodic(
      const Duration(milliseconds: 300),
      (t) {
        if (!mounted || _backend == null) {
          t.cancel();
          _initialPositionRestoreTimer = null;
          return;
        }
        final durMs = _duration.inMilliseconds;
        if (durMs > 0) {
          t.cancel();
          _initialPositionRestoreTimer = null;
          final maxMs = durMs > 500 ? durMs - 500 : durMs;
          final clampedMs = targetMs.clamp(0, maxMs);
          _backend?.seek(Duration(milliseconds: clampedMs));
          debugPrint(
            '[HeinPlay] 就绪后定位到恢复点: ${clampedMs}ms（时长=${durMs}ms）',
          );
          _pendingInitialPositionMs = 0;
          return;
        }
        if (DateTime.now().isAfter(deadline)) {
          t.cancel();
          _initialPositionRestoreTimer = null;
          debugPrint(
            '[HeinPlay] 恢复点定位超时（时长始终未就绪），放弃定位: ${targetMs}ms',
          );
          _pendingInitialPositionMs = 0;
        }
      },
    );
  }

  /// open() 成功但有效时长未就绪时的恢复监听。
  ///
  /// VLC 等后端起播/渲染较慢，若直接判失败会误报“播放失败”。这里先标记已起播，
  /// 待播放器上报有效时长后清除错误；超过安全上限仍无时长才判定为真正失败，
  /// 提示手动换源，避免误伤慢后端又保留失败兜底。
  static const Duration _kReadyRecoveryTimeout = Duration(seconds: 30);
  void _scheduleReadyRecovery() {
    _autoSwitchTimer?.cancel();
    _autoSwitchTimer = null;
    _readyRecoveryTimer?.cancel();
    _readyRecoveryTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (t) {
        if (!mounted) {
          t.cancel();
          _readyRecoveryTimer = null;
          return;
        }
        if (_duration.inMilliseconds > 0) {
          t.cancel();
          _readyRecoveryTimer = null;
          if (_error != null) {
            setState(() {
              _error = null;
              _initialized = true;
            });
          }
        }
      },
    );
    Future.delayed(_kReadyRecoveryTimeout, () {
      if (_readyRecoveryTimer != null) {
        _readyRecoveryTimer?.cancel();
        _readyRecoveryTimer = null;
      }
      if (mounted && _duration.inMilliseconds == 0 && _error == null) {
        setState(() {
          _error = '播放失败，请手动更换播放源';
          _initialized = true;
        });
      }
    });
  }

  Future<void> _openEpisode(int index) =>
      _switchGate.run(() => _openEpisodeImpl(index));

  Future<void> _openEpisodeImpl(int index, {bool isFirstOpen = false}) async {
    final episodes = _currentVideoDetail.episodes;
    if (index < 0 || index >= episodes.length) return;

    _autoSwitchTimer?.cancel();
    _autoSwitchTimer = null;
    _readyRecoveryTimer?.cancel();
    _readyRecoveryTimer = null;

    // 🔴 切集：先停止播放、保存播放记录、释放旧后端，再加载新集。
    //    桌面端须先 pause，避免播放中直接 release 阻塞 UI 线程。
    //    首次进入播放页时 _backend 为 null，helper 自动退化为空操作。
    if (!isFirstOpen) {
      // 🔴🔴 桌面端：复用同一个后端实例切集（只换 URL）——
      //   不关壳 → 纹理 id 不变 → 视频层不重建 → **不闪屏**；
      //   也不与新实例抢渲染线程 → **不卡死**。
      final reuseBackend = _reuseDesktopBackend;
      await _stopSaveAndReleaseBackend(
        pauseBeforeDispose: true,
        keepBackend: reuseBackend,
      );
      if (reuseBackend) {
        debugPrint('[HeinPlay] 桌面端切换集：复用后端实例（不重建，避免闪屏/卡死）');
      } else {
        debugPrint('[HeinPlay] 旧后端已释放（播放记录已落盘），进入重建/起播阶段');
      }
      // 🔴 2026-10-23 修复：切集必须清零上一集的续播位置。
      //   播放记录是「每部剧一条」（含 index=集号、playTime=该集秒数），
      //   上一集的位置套到新集上会直接落在错误的时间点（用户实测：记录错乱）。
      _pendingInitialPositionMs = 0;
      debugPrint('[HeinPlay] 切换集：目标 index=$index，续播位置已归零（避免沿用上一集）');
      if (!reuseBackend) {
        // 🔴 2026-10-23 修复：释放后必须重建后端。
        //    _stopSaveAndReleaseBackend 会把 _backend 置 null，而下面 tryOpen 用的是
        //    `_backend?.open(...)` —— _backend 为 null 时 Dart 的 ?. 直接短路，
        //    open() 根本不会被调用，tryOpen 只能轮询 _duration 到超时 →
        //    每次切集白等 15 秒后判失败（用户实测：加载反而变慢、记录读不出来）。
        //    autoOpen:false = 只重建后端，不在此递归触发起播。
        await _initBackend(autoOpen: false);
      }
    }

    setState(() {
      _initialized = false;
      _error = null;
      _skippedSegments.clear();
      _lastSkipSeekAt = null;
      _autoNextTriggered = false;
    });

    // 记录切换时间，用于跳过逻辑冷却。
    _episodeSwitchAt = DateTime.now();

    // 跳过配置改为后台加载，不再阻塞 open() 起播：片头片尾跳过本就是非关键功能，
    // 其网络往返若放在起播关键路径上会显著拖慢首帧（fvp/vlc 均受影响）。
    // 配置加载完成后 _loadSkipConfig 内部会 _checkSkipSegments 补偿定位。
    unawaited(_loadSkipConfig().catchError((_) {}));

    final timeoutSeconds = await UserDataService.getAutoSwitchSourceTimeout();
    final openTimeout = Duration(seconds: timeoutSeconds);

    Future<bool> tryOpen(String url, {int initialPositionMs = 0}) async {
      final startTime = DateTime.now();
      // 🔴 2026-11-14 Windows VLC 起播慢修复：
      //   VLC/mpv 在**缓冲期**（open 已发出、首帧未到）上报的 isPlaying=false，
      //   若据此把会话标记为「没在取流」，后台测速就会在起播最关键的十几秒里
      //   按空闲档全速抢带宽（还会连带卡住跑在主 isolate 的本地代理 HttpServer）。
      //   故单独上报「起播窗口」，让让路在起播期间同样成立。
      PlaybackActivity.instance.reportStarting(_playbackSessionId ?? -1, true);
      try {
        debugPrint('PlayerScreen 尝试播放 [$_currentPlayerBackend]: $url');
        _startTextureWarmup();
        await _backend
            ?.open(
              url,
              proxyMode: _currentVideoDetail.proxyMode,
              startAt: initialPositionMs > 0
                  ? Duration(milliseconds: initialPositionMs)
                  : null,
            )
            .timeout(openTimeout);

        // 🔴🔴🔴 2026-11-16：**open 之后必须重建一次视频层**。
        //
        //   VLC 的 controller 是在 `open()` **内部**创建的（此时还没进 widget
        //   树），而 `vlc_player` 只有在 `VlcPlayer` widget 建进树、controller
        //   attach 之后才会真正把媒体交给 native（未 attach 时 `setMedia`
        //   被**静默丢弃**，只记在 `_pendingMediaSource` 里等 attach 后补发）。
        //
        //   所以：open 返回时立刻重建一次视频层 ⇒ widget 进树 ⇒ attach ⇒
        //   补发媒体 ⇒ 立刻开始播放（否则要等到 `_initialized` 翻转的
        //   那次重建，白等一个 openTimeout）。
        if (mounted) setState(() {});

        // 🔴 2026-10-23：桌面端复用同一实例换源时，显式把播放态拉回来。
        //   mpv 的 pause 是持久属性，native open 只做 loadfile，不会复位 pause；
        //   一旦残留 pause=yes，新源会停在首帧不动。play() 幂等（set pause no）。
        if (_reuseDesktopBackend) {
          await _backend?.play();
        }

        // 等待播放器真正就绪（获取到有效时长），总耗时不超过 openTimeout
        final elapsed = DateTime.now().difference(startTime);
        final remaining = openTimeout - elapsed;
        final ready = remaining > Duration.zero
            ? await _waitForPlayerReady(remaining)
            : _duration.inMilliseconds > 0;
        if (ready) {
          debugPrint('PlayerScreen 播放初始化成功 [$_currentPlayerBackend]');
          return true;
        }

        // open() 已成功（后端已接受地址），但首帧/有效时长尚未就绪。
        // VLC 等后端起播/渲染较慢，不应因“时长未就绪”就误报“播放失败”。
        // 先标记已起播，启动恢复监听：时长就绪后自动清除错误；超过安全上限
        // 仍无时长才判定为真正失败，避免误伤慢后端又保留失败兜底。
        _scheduleReadyRecovery();
        debugPrint('PlayerScreen open 成功但时长未就绪（后端起播较慢），先标记起播: $url');
        return true;
      } catch (e, stackTrace) {
        debugPrint('PlayerScreen 播放失败 [$_currentPlayerBackend]: $url');
        debugPrint('错误: $e');
        debugPrint('$stackTrace');
        // 起播失败：结束起播窗口，避免让路状态一直挂着。
        PlaybackActivity.instance.reportStarting(_playbackSessionId ?? -1, false);
        if (e is StateError && e.message.isNotEmpty) {
          _error = e.message;
        }
        return false;
      }
    }

    final rawUrl = episodes[index];
    var url = rawUrl.trim();
    if (url.isEmpty) {
      setState(() {
        _error = '播放地址为空';
        _initialized = true;
      });
      return;
    }

    // 对 M3U8 地址应用本地去广告过滤
    final filteredUrl = await AdFilterEngine.filterM3u8(
      sourceType: _currentVideoDetail.source,
      originalUrl: url,
      // 🔴 2026-11-14：传**实际生效**的后端。
      //   引擎原先读全局后端设置，而这里是按视频后端，两者可能不一致 ⇒
      //   VLC 播放时引擎仍以为后端是 mpv，白跑一轮 mpv 专属的 PTS 源轴
      //   预探测（Windows 真机日志 2026-11-14：预探测超时，白等 6836ms）。
      backendOverride: _currentPlayerBackend,
      // 🔴🔴 2026-11-14：Windows + **VLC / mpv** 都强制走本地代理。
      //   该 CDN 单连接只有 164~240 KB/s，撑不住 1080P 播放所需的 ~550 KB/s；
      //   直连时播放器只能靠自己拉，播放中必然反复卡顿。
      //   走代理后分片由 4 路并发回源（实测 754 KB/s）+ 50MB 预取缓存供给。
      //
      //   mpv 侧另有一层收益：mpv 走代理时，代理会把**整段**缓存下来，
      //   mpv 因 206 语义不符而重试同一分片时直接命中本地字节
      //   （Windows 真机日志 2026-11-14：同一段 620KB 曾被下载 3 遍）。
      forceLocalProxy: _currentPlayerBackend == PlayerBackendType.vlc ||
          _currentPlayerBackend == PlayerBackendType.mpv,
    );
    if (filteredUrl != null && filteredUrl.isNotEmpty) {
      url = filteredUrl;
    }

    // 若已配置自动跳过片头，且待恢复位置落在片头区间内，
    // 则直接从片头结束处开始播放，避免初始化完成后再 seek 失效。
    final openingSegment = _skipConfig?.segments
        .where((s) => s.type == 'opening' && s.autoSkip)
        .firstOrNull;
    if (openingSegment != null) {
      final startMs = (openingSegment.start * 1000).toInt();
      final endMs = (openingSegment.end * 1000).toInt();
      if (_pendingInitialPositionMs >= startMs &&
          _pendingInitialPositionMs <= endMs) {
        _pendingInitialPositionMs = endMs;
        _skippedSegments.add(
          '${openingSegment.type}_${openingSegment.start}_${openingSegment.end}',
        );
        debugPrint('PlayerScreen 片头起始定位: ${openingSegment.end}s');
      }
    }

    var success = await tryOpen(
      url,
      initialPositionMs: _pendingInitialPositionMs,
    );

    if (!mounted) return;

    // 如果判定失败，但当前源实际已就绪（duration 有效），修正为成功，
    // 避免初始化较慢或 open 抛出异常但仍在后台播放的源误报失败。
    if (!success && _backend != null && _duration.inMilliseconds > 0) {
      debugPrint('PlayerScreen 当前源已就绪，修正失败判定为成功');
      _error = null;
      success = true;
    }

    final autoSwitchSource = await UserDataService.getAutoSwitchSource();

    if (success) {
      _autoSwitchTimer?.cancel();
      _autoSwitchTimer = null;
      setState(() {
        _currentEpisodeIndex = index;
        _initialized = true;
        _error = null;
      });
      // 恢复上次播放位置，并限制在新视频总时长范围内。
      // 这里也作为 startAt 的二次确认，稍作延迟确保播放器已真正就绪。
      //
      // ⚠️ fvp 后端必须跳过这段：fvp 的起点定位已由 VideoPlayerBackendImpl 在
      // initialize() 完成后**立即**执行（2026-09-22 起不再延后 —— 即「播放记录
      // 第一时间读取」）。
      // 若此处赶在 open 后约 200ms 抢先 seek，会在 libmdk 尚未稳定时把它打进冻结：
      // 2026-09-20 17:20 日志实证第 1 次会话「起播稳定」读到的 position 已是续播点
      // 125000ms（即本段先动了手），随后冻结；而换源后未走本段的两次会话
      // （起播稳定时 position=1520ms）全部一次定位成功。
      // 🔴 2026-10-16：原「fvp 后端跳过本段」的特判已删除（fvp 已摘除）。
      //   历史背景：fvp 的起点定位由 VideoPlayerBackendImpl 在 initialize() 后立即
      //   执行，若此处再赶在 open 后 ~200ms 抢先 seek，会把 libmdk 打进冻结
      //   （2026-09-20 17:20 日志实证）。该缺陷属 libmdk 专有，mpv/exo/vlc 无此问题，
      //   故不再需要后端特判。
      if (_pendingInitialPositionMs > 0) {
        // 🔴🔴 2026-10-23 修复「切播放器后从头播放」（mpv→vlc 实测复现）：
        //   原实现用 `_duration` 给恢复点做上限钳制，而**起播慢的后端
        //   （VLC / 弱源）此时 `_duration` 仍是 0** → maxMs=0 →
        //   恢复点被 clamp 成 0 → 紧接着 seek(0) 并把 `_pendingInitialPositionMs`
        //   清零 → **恢复点彻底丢失，新后端从头播**（实测：切到 1311s 处，
        //   VLC 却从 0 开始播；第二次切换时因为源已在开头反而「看起来正常」）。
        //
        //   修法：时长未就绪时**不钳制、不清零**，改为挂一个「就绪后再定位」的
        //   定时器；时长一到立刻 seek 到恢复点。
        final durMs = _duration.inMilliseconds;
        if (durMs <= 0) {
          debugPrint(
            '[HeinPlay] 恢复点待定位（时长未就绪）: ${_pendingInitialPositionMs}ms',
          );
          _scheduleInitialPositionRestore();
        } else {
          final maxMs = durMs > 500 ? durMs - 500 : durMs;
          final clampedMs = _pendingInitialPositionMs.clamp(0, maxMs);
          await Future.delayed(Duration(milliseconds: 200));
          if (mounted) {
            _backend?.seek(Duration(milliseconds: clampedMs));
          }
          debugPrint(
            '[HeinPlay] 已定位到恢复点: ${clampedMs}ms（时长=${durMs}ms）',
          );
          _pendingInitialPositionMs = 0;
        }
      }
      _showControlsWithoutFocusShift();
    } else if (autoSwitchSource && _sources.length > 1) {
      // 自动换源开启且有其他源时，按设置时间延迟后尝试下一个源。
      // 若已有具体错误信息，优先保留。
      final hasSpecificError = _error != null && _error!.isNotEmpty;
      setState(() {
        if (!hasSpecificError) {
          _error = '播放失败，即将进行自动换源';
        }
        _initialized = true;
      });
      _autoSwitchTimer = Timer(Duration(seconds: timeoutSeconds), () async {
        if (!mounted) return;
        bool? _switchedResult;
        await _switchGate.run(() async {
          _switchedResult = await _tryAutoSwitchSource(
            index,
            timeoutSeconds: timeoutSeconds,
          );
        });
        final switched = _switchedResult ?? false;
        if (mounted && !switched) {
          setState(() {
            if (_error == null || _error!.isEmpty) {
              _error = '播放失败，请手动更换播放源';
            }
            _initialized = true;
          });
        }
      });
    } else {
      setState(() {
        if (_error == null || _error!.isEmpty) {
          _error = '播放失败，请手动更换播放源';
        }
        _initialized = true;
      });
    }
  }

  /// 当前源播放失败时，按详情页已有的测速排序依次尝试其他源。
  /// 全屏播放期间不再重新测速，仅做播放可用性切换。
  Future<bool> _tryAutoSwitchSource(
    int targetEpisodeIndex, {
    required int timeoutSeconds,
  }) async {
    if (_sources.length <= 1) return false;

    final previousPositionMs = _position.inMilliseconds;

    // 直接使用详情页测速后的源顺序（速度快的排在前面）
    for (var i = 0; i < _sources.length; i++) {
      if (i == _currentSourceIndex) continue;
      if (!mounted) break;

      setState(() {
        _switchingSource = true;
        _error = null;
      });

      final option = _sources[i];
      final response = await LunaTVService.getDetail(
        source: option.source,
        id: option.id,
        title: option.title,
      );

      if (!mounted) {
        setState(() => _switchingSource = false);
        break;
      }

      if (!response.success || response.data == null) {
        setState(() => _switchingSource = false);
        continue;
      }

      final newEpisodes = response.data!.episodes;
      if (targetEpisodeIndex >= newEpisodes.length) {
        setState(() => _switchingSource = false);
        continue;
      }

      // 🔴 桌面端自动换源：复用同一后端实例（只换 URL）——
      //   不关壳 → 纹理 id 不变、视频层不重建（不闪屏），
      //   也不与新实例抢渲染线程（不卡死）。
      final reuseBackend = _reuseDesktopBackend;
      if (!reuseBackend) {
        await _backend?.dispose();
        for (final sub in _subscriptions) {
          sub.cancel();
        }
        _subscriptions.clear();
      }

      setState(() {
        _currentVideoDetail = response.data!;
        _currentSourceIndex = i;
        _currentEpisodeIndex = targetEpisodeIndex;
        _switchingSource = false;
        _skipConfig = null;
        _skippedSegments.clear();
        _lastSkipSeekAt = null;
        _autoNextTriggered = false;
        _initialized = false;
        _error = null;
      });

      _syncPlaybackSourceKey();
      _loadSkipConfig();

      if (!reuseBackend) {
        final backend = PlayerBackendFactory.create(_currentPlayerBackend);
        _backend = backend;
        _backend?.fit = _videoFit;
        _subscriptions
          ..add(
            backend.positionStream.listen((position) {
              _reportBufferHealth(position);
              if (!mounted) return;
              _position = position;
              // 同 _initBackend：控制栏隐藏时不必重建整页（详见那里的说明）。
              if (_controlsVisible) setState(() {});
              _checkSkipSegments(position);
            }),
          )
          ..add(backend.durationStream.listen(_onDurationUpdate))
          ..add(
            backend.bufferedStream.listen((buffered) {
              if (!mounted) return;
              _buffered = buffered;
              if (_controlsVisible) setState(() {});
            }),
          )
          ..add(
            backend.playingStream.listen((playing) {
              PlaybackActivity.instance.reportPlaying(_playbackSessionId ?? -1, playing);
              if (mounted) setState(() => _playing = playing);
            }),
          );
      }

      var url = newEpisodes[targetEpisodeIndex].trim();
      final filteredUrl = await AdFilterEngine.filterM3u8(
        sourceType: _currentVideoDetail.source,
        originalUrl: url,
        // 🔴 2026-11-14：传实际生效的后端（见上方同名校验注释）。
        backendOverride: _currentPlayerBackend,
        // 🔴🔴 2026-11-14：与首播保持一致 —— Windows + VLC/mpv 都强制走
        //   本地代理（该 CDN 单连接带宽不足，且代理有并发预取与整段缓存）。
        forceLocalProxy: _currentPlayerBackend == PlayerBackendType.vlc ||
            _currentPlayerBackend == PlayerBackendType.mpv,
      );
      if (filteredUrl != null && filteredUrl.isNotEmpty) {
        url = filteredUrl;
      }

      try {
        debugPrint('自动切换源播放: ${option.title} -> $url');
        final startTime = DateTime.now();
        await _backend
            ?.open(
              url,
              proxyMode: _currentVideoDetail.proxyMode,
              startAt: previousPositionMs > 0
                  ? Duration(milliseconds: previousPositionMs)
                  : null,
            )
            .timeout(Duration(seconds: timeoutSeconds));

        final elapsed = DateTime.now().difference(startTime);
        final remaining = Duration(seconds: timeoutSeconds) - elapsed;
        final ready = remaining > Duration.zero
            ? await _waitForPlayerReady(remaining)
            : _duration.inMilliseconds > 0;
        if (!ready) {
          debugPrint('自动切换源等待播放就绪超时');
          continue;
        }

        if (mounted) {
          setState(() => _initialized = true);
          _showControlsWithoutFocusShift();
          return true;
        }
      } catch (e, stackTrace) {
        debugPrint('自动切换源播放失败: $e');
        debugPrint('$stackTrace');
      }
    }

    return false;
  }

  Future<void> _switchSource(int index) =>
      _switchGate.run(
        () => _switchSourceImpl(index),
        label: 'windows 换源 #$index',
        onTimeout: () {
          // 🔴 熔断后必须复位 UI 状态，否则「切换中」遮罩永久停留 = 看起来卡死。
          if (!mounted) return;
          setState(() {
            _switchingSource = false;
            _error = '切换播放源超时，请重试';
          });
        },
      );

  Future<void> _switchSourceImpl(int index) async {
    if (index < 0 || index >= _sources.length) return;
    if (index == _currentSourceIndex) return;

    _autoSwitchTimer?.cancel();
    _autoSwitchTimer = null;

    setState(() => _switchingSource = true);
    try {
      final option = _sources[index];
      debugPrint(
        '[HeinPlay] 换源开始: index=$index source=${option.source} id=${option.id}',
      );
      final response = await LunaTVService.getDetail(
        source: option.source,
        id: option.id,
        title: option.title,
      ).timeout(
        // 🔴 2026-10-23：详情请求必须带超时。个别源（如 iqiyizyapi.com）
        //   的 /api/detail 会 404 或长时间不返回，不能让换源流程无限期挂住。
        const Duration(seconds: 25),
        onTimeout: () {
          debugPrint('[HeinPlay] 换源详情请求超时: source=${option.source}');
          throw TimeoutException('换源详情请求超时', const Duration(seconds: 25));
        },
      );

      if (!mounted) return;

      // 🔴 2026-10-23 换源分段埋点：用于精确定位「换源卡死」卡在哪一步。
      debugPrint(
        '[HeinPlay] 换源详情已返回: index=$index success=${response.success} '
        'episodes=${response.data?.episodes.length ?? -1}',
      );

      if (!response.success || response.data == null) {
        setState(() {
          _switchingSource = false;
          _error = response.message ?? '切换播放源失败';
        });
        return;
      }

      final previousEpisodeIndex = _currentEpisodeIndex;
      // 🔴 停止播放 → 保存播放记录 → 释放旧后端（桌面端先 pause）。
      //   桌面端改为「复用同一后端实例、只换 URL」：不关壳 → 纹理 id 不变 →
      //   视频层不重建（不闪屏），也不与新实例抢渲染线程（不卡死）。
      final reuseBackend = _reuseDesktopBackend;
      final previousPositionMs = await _stopSaveAndReleaseBackend(
        pauseBeforeDispose: true,
        keepBackend: reuseBackend,
      ).timeout(
        // 🔴 2026-10-23：释放旧后端带超时。该步骤内部含「保存播放记录」，
        //   一旦存储层或原生回调不返回，整个换源（连同闸门队列）都会挂死。
        const Duration(seconds: 30),
        onTimeout: () {
          debugPrint('[HeinPlay] 停止/释放旧后端超时，继续走换源起播');
          return 0;
        },
      );
      if (reuseBackend) {
        debugPrint('[HeinPlay] 桌面端换源：复用后端实例（不重建，避免闪屏/卡死）');
      } else {
        debugPrint('[HeinPlay] 旧后端已释放（播放记录已落盘），进入重建/起播阶段');
      }
      // 🔴 2026-10-23 换源分段埋点：确认释放阶段完成并带上恢复点。
      debugPrint(
        '[HeinPlay] 换源释放阶段完成: reuseBackend=$reuseBackend '
        '恢复点=${previousPositionMs}ms',
      );

      if (!mounted) return;

      // 🔴 2026-10-23：新源可能没有剧集（详情为空/404）。此时 clamp(0, -1)
      //   会抛 ArgumentError（min > max），把整条换源流程打断。
      final maxEpisodeIndex = response.data!.episodes.length - 1;
      final safeEpisodeIndex =
          maxEpisodeIndex < 0 ? 0 : previousEpisodeIndex.clamp(0, maxEpisodeIndex);

      setState(() {
        _currentVideoDetail = response.data!;
        _currentSourceIndex = index;
        _currentEpisodeIndex = safeEpisodeIndex;
        _switchingSource = false;
        _skipConfig = null;
        _skippedSegments.clear();
        _lastSkipSeekAt = null;
        _autoNextTriggered = false;
      });

      _syncPlaybackSourceKey();
      _loadSkipConfig();
      // 切换源后恢复上次播放位置
      _pendingInitialPositionMs = previousPositionMs;
      if (reuseBackend) {
        // 桌面端：不重建后端，直接用同一实例起播新源（mpv loadfile 换 URL）。
        await _openEpisodeImpl(_currentEpisodeIndex, isFirstOpen: true);
      } else {
        _initBackend();
      }
    } catch (e) {
      // 🔴 2026-10-23：换源任何异常都要落到这里，不能让异常冒泡成「无响应」。
      debugPrint('[HeinPlay] 换源失败: $e');
      if (!mounted) return;
      setState(() {
        _switchingSource = false;
        _error = '切换播放源失败: $e';
      });
    }
  }

  void _togglePlay() {
    if (_playing) {
      _backend?.pause();
    } else {
      _backend?.play();
    }
    _showControlsWithoutFocusShift();
  }

  Duration _clampDuration(Duration value) {
    if (value < Duration.zero) return Duration.zero;
    if (value > _duration) return _duration;
    return value;
  }

  void _seekBy(Duration delta) {
    final target = _clampDuration(_position + delta);
    _backend?.seek(target);
    _showControlsWithoutFocusShift();
  }

  void _seekToPercent(double percent) {
    final target = _clampDuration(
      Duration(milliseconds: (_duration.inMilliseconds * percent).toInt()),
    );
    _backend?.seek(target);
    _showControls();
  }

  void _nextEpisode() {
    if (_currentEpisodeIndex < _currentVideoDetail.episodes.length - 1) {
      _openEpisode(_currentEpisodeIndex + 1);
    }
  }

  void _previousEpisode() {
    if (_currentEpisodeIndex > 0) {
      _openEpisode(_currentEpisodeIndex - 1);
    }
  }

  void _startControlsTimer() {
    // 先取消旧计时器：无论本次是否要重新计时，都不能留下一个「到点就隐藏」的
    // 遗留计时器去打断正在进行的操作。
    _controlsTimer?.cancel();
    _controlsTimer = null;
    // 弹窗打开时保持控制栏可见，不启动隐藏定时器
    if (_dialogOpen) return;
    _controlsTimer = Timer(
      Duration(seconds: _controlsAutoHideSeconds),
      () {
        debugPrint('控制栏自动隐藏定时器触发');
        _hideControls();
      },
    );
  }

  void _showControls() {
    debugPrint('显示控制栏');
    setState(() {
      _controlsVisible = true;
      // 按下“下”激活控制栏键盘焦点，默认聚焦第一个按钮（播放/暂停）。
      _controlBarFocused = true;
      _controlFocusIndex = 0;
    });
    _startControlsTimer();
  }

  void _showControlsWithoutFocusShift() {
    debugPrint('显示控制栏（不移动焦点）');
    setState(() => _controlsVisible = true);
    _startControlsTimer();
  }

  void _hideControls() {
    // 弹窗打开时不隐藏控制栏
    if (_dialogOpen) return;
    debugPrint('隐藏控制栏: _controlsVisible=$_controlsVisible');
    _controlsTimer?.cancel();
    _controlsTimer = null;
    setState(() {
      _controlsVisible = false;
      // 控制栏隐藏即退出键盘焦点态，方向键恢复为快退快进。
      _controlBarFocused = false;
    });
  }

  void _toggleControls() {
    if (_controlsVisible) {
      debugPrint('切换：隐藏控制栏');
      _hideControls();
    } else {
      debugPrint('切换：显示控制栏');
      _showControls();
    }
  }

  // 快进/快退时显示手势标识，1 秒后自动隐藏。
  void _showGestureIndicator(String text, IconData icon) {
    setState(() {
      _gestureIndicatorVisible = true;
      _gestureIndicatorText = text;
      _gestureIndicatorIcon = icon;
    });
    _gestureIndicatorTimer?.cancel();
    _gestureIndicatorTimer = Timer(Duration(seconds: 1), () {
      if (mounted) {
        setState(() => _gestureIndicatorVisible = false);
      }
    });
  }

  /// 快进/快退手势标识浮层（居中显示，样式与手机/TV 版一致）。
  Widget _buildGestureIndicator() {
    if (!_gestureIndicatorVisible) return SizedBox.shrink();
    return Center(
      child: Container(
        padding: EdgeInsets.all(AppSpacing.lg),
        decoration: BoxDecoration(
          color: Color(0xD90A0A0F),
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_gestureIndicatorIcon, color: Color(0xFFF0F0F5), size: 32),
            SizedBox(height: AppSpacing.sm),
            Text(
              _gestureIndicatorText,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 14,
                color: Color(0xFFF0F0F5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showSkipConfigDialog() {
    _showControls();
    _controlsTimer?.cancel();
    setState(() => _dialogOpen = true);
    showDialog(
      context: context,
      builder: (context) => SkipConfigDialog(
        segments: _skipConfig?.segments ?? [],
        getCurrentPosition: () => _position,
        duration: _duration,
        onSave: _saveSkipConfig,
      ),
    ).then((_) {
      if (mounted) {
        setState(() => _dialogOpen = false);
        _startControlsTimer();
      }
    });
  }

  void _showSourceSelectorDialog() {
    _showControls();
    _controlsTimer?.cancel();
    setState(() => _dialogOpen = true);
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Color(0xFF14141F),
          title: Text(
            '切换播放源',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              color: Color(0xFFF0F0F5),
            ),
          ),
          content: SizedBox(
            width: 480,
            height: 360,
            child: ListView.builder(
              itemCount: _sources.length,
              itemBuilder: (context, index) {
                final source = _sources[index];
                final selected = index == _currentSourceIndex;
                final speedText = _formatSpeed(source.speed);
                final resolutionText = source.resolution?.trim() ?? '';
                return FocusableWidget(
                  // 弹窗选项纳入全局焦点体系：鼠标悬停即显示焦点、方向键上下移动、
                  // 回车 / 小键盘回车 = 鼠标左键 = 确认选中该项（与全平台语义一致）。
                  autofocus: index == math.max(_currentSourceIndex, 0),
                  padding: EdgeInsets.zero,
                  onTap: () {
                    Navigator.of(context).pop();
                    _switchSource(index);
                  },
                  child: ListTile(
                    selected: selected,
                    selectedTileColor: AppColors.primaryTint,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      side: BorderSide(
                        color: selected ? AppColors.primary : Color(0x14FFFFFF),
                      ),
                    ),
                    leading: selected
                        ? Icon(Icons.check, color: AppColors.primary)
                        : Text(
                            'No.${index + 1}',
                            style: TextStyle(
                              fontFamily: 'NotoSansSC',
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: selected
                                  ? AppColors.primary
                                  : Color(0xFF9CA3AF),
                            ),
                          ),
                    title: Text(
                      source.title,
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? AppColors.primary
                            : Color(0xFFF0F0F5),
                      ),
                    ),
                    subtitle: Text(
                      '${source.sourceName}${speedText.isNotEmpty ? ' · $speedText' : ''}${resolutionText.isNotEmpty ? ' · $resolutionText' : ''}',
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 13,
                        color: selected
                            ? AppColors.primary.withValues(alpha: 0.8)
                            : Color(0xFF9CA3AF),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    ).then((_) {
      if (mounted) {
        setState(() => _dialogOpen = false);
        _startControlsTimer();
      }
    });
  }

  void _showPlayerBackendSelectorDialog() {
    _showControls();
    _controlsTimer?.cancel();
    setState(() => _dialogOpen = true);
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Color(0xFF14141F),
          title: Text(
            '切换播放器',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              color: Color(0xFFF0F0F5),
            ),
          ),
          content: SizedBox(
            width: 400,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: PlayerBackendFactory.availableBackends.length,
              itemBuilder: (context, index) {
                final type = PlayerBackendFactory.availableBackends[index];
                final selected = type == _currentPlayerBackend;
                final String label;
                switch (type) {
                  case PlayerBackendType.exo:
                    label = 'ExoPlayer';
                    break;
                  case PlayerBackendType.fvp:
                    // fvp 已摘除，仅保留分支以满足穷尽 switch。
                    label = 'FVP（已移除）';
                    break;
                  case PlayerBackendType.vlc:
                    label = 'VLC';
                    break;
                  case PlayerBackendType.mpv:
                    label = 'MPV';
                    break;
                }
                return FocusableWidget(
                  // 同“切换播放源”：选项纳入全局焦点体系，回车 = 鼠标左键 = 选中。
                  autofocus: index ==
                      math.max(
                        PlayerBackendFactory.availableBackends
                            .indexOf(_currentPlayerBackend),
                        0,
                      ),
                  padding: EdgeInsets.zero,
                  onTap: () {
                    Navigator.of(context).pop();
                    _switchPlayerBackend(type);
                  },
                  child: ListTile(
                    selected: selected,
                    selectedTileColor: AppColors.primaryTint,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      side: BorderSide(
                        color: selected ? AppColors.primary : Color(0x14FFFFFF),
                      ),
                    ),
                    title: Text(
                      label,
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? AppColors.primary
                            : Color(0xFFF0F0F5),
                      ),
                    ),
                    leading: selected
                        ? Icon(Icons.check, color: AppColors.primary)
                        : null,
                  ),
                );
              },
            ),
          ),
        );
      },
    ).then((_) {
      if (mounted) {
        setState(() => _dialogOpen = false);
        _startControlsTimer();
      }
    });
  }


  /// 🔴🔴 统一「停止播放 → 保存播放记录 → 释放旧后端」收尾链（2026-10-23 全平台统一）。
  ///
  /// 【背景】切换播放器 / 切换播放源 / 切换集 三种操作原先都只把 `_initialized`
  ///   置假，然后直接让旧后端 open() 新地址。平台播放器（ExoPlayer / AVPlayer /
  ///   libmpv / libvlc）在 open() 新源时**不会**自行停止旧的音频与解码线程，
  ///   于是切换瞬间出现「旧源仍在后台出声 + 新源同时起播」的双重解码，
  ///   低端电视/手机上表现为卡顿、音画不同步、内存与 CPU 峰值飙升。
  ///
  /// 【用法】任何要换后端/换源/换集的地方，**必须先 await 本方法**，再走后续
  ///   的 setState + _initBackend / _openEpisodeImpl 流程。
  ///
  /// 【顺序】save → dispose，不可颠倒：
  ///   · dispose 之后 _position/_duration 都停止更新，播放记录就写不准；
  ///   · 且 `_isPlaybackReadyForRecord()` 里 `_backend != null` 的前置条件失效，
  ///     会直接跳过保存，用户进度丢失。
  ///
  /// 【返回】旧后端的最后播放位置（ms），调用方应赋给 `_pendingInitialPositionMs`
  ///   以恢复续播。
  ///
  /// [pauseBeforeDispose] 为 true 时先 pause 并等一小段时间再 dispose。桌面端
  /// （VLC / mpv 原生壳）播放中直接 release 媒体播放器会等待网络/解码线程退出，
  /// 在卡顿源上可能永久阻塞 UI 线程，故桌面必须走这条路。
  /// 桌面端（Windows / Linux）换源/换集时是否**复用同一个后端实例**。
  ///
  /// 桌面壳里的 mpv 是**进程级全局单例**（native 侧 g_mpv，壳只向 Flutter
  /// 注册一次纹理）。换源时若把旧后端连壳一起关掉再重建，会连带：
  ///   ① 重建 mpv + EGL 两阶段 + 纹理注册 → **纹理 id 变化** → Flutter 必须
  ///      重建 `Texture(textureId:)` 与 PlatformView → 中间一帧黑屏 → **闪屏**；
  ///   ② 旧实例的延迟 dispose 与新实例的创建在桌面端抢同一个渲染线程 →
  ///      表现为**换源/换播放器时软件卡死**（Windows server 实测）。
  /// 复用同一实例、只换 URL（mpv loadfile 语义），上述问题都不发生。
  bool get _reuseDesktopBackend =>
      DeviceUtils.isComputer &&
      (_backend is MpvDesktopBackend || _backend is VlcBackend);

  Future<int> _stopSaveAndReleaseBackend({
    bool pauseBeforeDispose = false,
    bool keepBackend = false,
    bool deferNativeDispose = false,
  }) async {
    final lastPositionMs = _position.inMilliseconds;

    debugPrint('[HeinPlay] 切换操作开始：停止播放 → 保存播放记录 → 释放旧后端');
    // 1) 先落一次播放记录（节流窗口内也强制写，因为这是用户主动切换的明确意图）。
    // 🔴🔴 2026-10-23：这里必须带超时 + 计时日志。
    //   实测卡死现场（Windows 12:55:13 换源到 iqiyizyapi.com）：本行打印后
    //   再无任何日志，进程最终被强杀；本次新增的计时日志用于下次精确定位，
    //   超时则**继续切换**，绝不让「存记录」拖死整条切源链路。
    if (!_recordSaveInFlight && _isPlaybackReadyForRecord()) {
      final sw = Stopwatch()..start();
      debugPrint('[HeinPlay] 保存播放记录开始');
      try {
        await _savePlayRecordToLunaTV().timeout(const Duration(seconds: 20));
        debugPrint(
          '[HeinPlay] 保存播放记录完成 耗时=${sw.elapsedMilliseconds}ms',
        );
      } catch (e) {
        debugPrint(
          '[HeinPlay] 保存播放记录异常/超时（继续切换）: $e '
          '耗时=${sw.elapsedMilliseconds}ms',
        );
      }
    }

    // 🔴🔴 桌面端换源/换集：保留同一个后端实例，只换 URL。
    //   不关壳 → 纹理 id 不变 → 视频层不重建 → **不闪屏**；
    //   也不与新实例抢渲染线程 → **不卡死**。
    //   订阅保持不变（继续用同一个后端的流），所以必须**先于**退订返回。
    if (keepBackend && _reuseDesktopBackend) {
      debugPrint('[HeinPlay] 桌面端：保留后端实例（不关壳、不重建），仅换 URL');
      // 🔴🔴 2026-10-23：这里**不能**再调 pause()。
      //   mpv 的 pause 是**持久属性**（native: set pause yes），而 native open
      //   只做 loadfile(url, replace) —— 不会把 pause 复位。残留 pause=yes 时，
      //   新源解码完会**停在首帧不动**（看起来就是换源后黑屏/卡住）。
      //   旧播放的停止由 loadfile replace 本身完成，无需在此 pause。
      // 旧的时长/进度会让「等待播放就绪」判据立刻命中（_duration > 0 即返回
      // true），换源后就会误判为已就绪 → 画面还没出来就当成功。必须清零。
      if (mounted) {
        setState(() {
          _initialized = false;
          _duration = Duration.zero;
          _position = Duration.zero;
        });
      }
      return lastPositionMs;
    }

    // 1.5) 可选：先暂停旧后端，让原生播放线程停止拉流/解码，
    //      避免直接在播放中 dispose 触发原生释放阻塞 UI 线程。
    if (pauseBeforeDispose) {
      try {
        await _backend?.pause().timeout(const Duration(seconds: 2));
      } catch (_) {
        // 忽略暂停异常（如控制器尚未 attach），继续释放。
      }
      await Future.delayed(const Duration(milliseconds: 150));
    }

    // 2) 停止并释放旧后端。必须先 await dispose 完成再返回，
    //    否则平台播放器会在后台继续播放。
    final previousBackend = _backend;
    _backend = null;
    // 先摘引用并等一帧，让视频层（PlatformView）先卸载，再释放原生播放器。
    // 否则 Android 侧重建 platformView 时 surface 回调可能打到已释放的
    // player handle 上（fvp 时代实测 SIGSEGV 闪退，mpv/exo 同样有风险）。
    if (mounted) {
      setState(() => _initialized = false);
      // 🔴 2026-10-23：endOfFrame 在无帧调度时可能长时间不返回（窗口最小化/
      //   后台/渲染阻塞），必须带超时，否则释放旧后端这一步就能把切源挂死。
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    }
    // 🔴 2026-10-23：必须先退订、再 dispose。
    //    dispose() 会关闭后端的全部 StreamController，若此时订阅仍挂着，
    //    期间到达的原生事件会抛「Cannot add new events after calling close」
    //    并中断整个切换流程（表现为播放记录存不下去、切换变慢甚至直接失败）。
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    _subscriptions.clear();
    // 🔴 2026-10-23：原生 dispose 可能阻塞（等网络/解码线程退出），
    //   必须带超时，避免整个切源流程（含闸门队列）永久挂死。
    //
    // 🔴🔴🔴 2026-11-16：[deferNativeDispose] 为 true 时**不释放**旧后端，
    //   改为「停放（park）」——旧后端继续存活，等离开播放页时再统一释放。
    //
    //   【为什么不能在这里释放】
    //     桌面 mpv 的 dispose 会在**平台线程**同步执行
    //     `hein_mpv_shutdown()` → `mpv_terminate_destroy()` 要等 mpv core 线程
    //     退出。它此刻正从本地代理拉流，**代理一旦被关，mpv 的读会卡住**，
    //     core 线程迟迟退不出来 ⇒ 平台线程被占住十几秒 ⇒
    //     Flutter 一帧都渲染不出来 ⇒ 用户看到「软件假死一阵子才开始播放」。
    //
    //     实测（Windows 真机日志 2026-11-16）：
    //       20:55:50  用户点击「从 mpv 切到 VLC」
    //       20:56:04  新后端才 attach          ← 中间 **14 秒**界面无响应
    //       20:56:08  open
    //       20:56:15  首个 proxySegment request ← 又 7 秒才开始拉流
    //
    //   【停放为什么安全】
    //     · 旧后端已 pause（停止拉流），与新后端是两套独立引擎，可以并存；
    //     · mpv 壳侧是**进程级单例**，切回 mpv 时新实例的 init 会复用它
    //       （并让旧实例的代际失效 ⇒ 旧实例释放时不会关掉新实例的 mpv，
    //        见 `MpvDesktopBackend._engineGeneration`）；
    //     · 真正的原生释放推迟到**离开播放页**时统一做（此时界面已关闭，
    //       冻结不可见），与今天的退出行为一致。
    if (deferNativeDispose) {
      final toPark = previousBackend;
      if (toPark != null) {
        // 上限 3 个：正常用户最多来回切几次；超出时丢掉最旧的
        // （它已被后来的实例取代；mpv 壳侧靠代际机制保证不会误关新实例）。
        while (_parkedBackends.length >= 3) {
          _parkedBackends.removeAt(0);
        }
        _parkedBackends.add(toPark);
        debugPrint(
          '[HeinPlay] 旧后端已停放（不阻塞界面），将在离开播放页时统一释放',
        );
      }
      return lastPositionMs;
    }
    try {
      await previousBackend?.dispose().timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('[HeinPlay] 释放旧后端异常/超时（继续）: $e');
    }
    return lastPositionMs;
  }

  Future<void> _switchPlayerBackend(PlayerBackendType type) async {
    if (type == _currentPlayerBackend) return;

    _autoSwitchTimer?.cancel();
    _autoSwitchTimer = null;

    // 🔴🔴🔴 2026-11-16：带时间戳的切换起止日志（排障用）。
    //   「切后端假死/起播慢」这类问题只能靠时间戳差值量化，
    //   debugPrint 没有时间戳 ⇒ 这里统一走 WindowsLogger（自带时间戳）。
    WindowsLogger.log(
      'HeinPlay',
      '切换播放器开始: $_currentPlayerBackend → $type',
    );
    final switchStartMs = DateTime.now().millisecondsSinceEpoch;

    setState(() => _switchingSource = true);

    await UserDataService.savePlayerBackendForVideo(
      _currentVideoDetail.source,
      _currentVideoDetail.id,
      type,
    );

    // 🔴 停止播放 → 保存播放记录 → 释放旧后端（桌面端须先 pause，见 helper 说明）。
    //
    // 🔴🔴 2026-10-23 修复「切播放器后从头播放」：
    //   恢复点改为走**全平台统一链路**（保存播放记录 → 读取播放记录 → 恢复播放），
    //   即 [PlaybackPositionHandoff.capture]。原先只取内存里的 `_position`，
    //   一旦旧后端此刻没上报 position（刚起播 / 后端异常），恢复点就是 0 →
    //   新后端必然从头播。capture 会「落盘后再读回」，记录里已有的进度就能兜底。
    final restoreMs = await PlaybackPositionHandoff.capture(
      livePositionMs: _position.inMilliseconds,
      canSaveRecord: _isPlaybackReadyForRecord(),
      title: _currentVideoDetail.title,
      year: _currentVideoDetail.year,
      source: _currentVideoDetail.source,
      id: _currentVideoDetail.id,
      cover: _currentVideoDetail.poster,
      index: _currentEpisodeIndex + 1,
      totalEpisodes: _currentVideoDetail.episodes.length,
      durationMs: _duration.inMilliseconds,
    );
    _pendingInitialPositionMs = restoreMs;
    debugPrint('切换播放器：$_currentPlayerBackend → $type 恢复点=${restoreMs}ms');
    // 🔴🔴🔴 2026-11-16：**旧后端的原生释放延后**（消除「切后端假死」）。
    //
    //   【为什么原来会假死】
    //     旧后端（桌面 mpv）的 dispose 会在**平台线程**同步执行
    //     `hein_mpv_shutdown()` → `mpv_terminate_destroy()` 要等 mpv core 线程
    //     退出（正在拉流的源可能耗时数秒）⇒ **平台线程被占住** ⇒
    //     Flutter 整个窗口连一帧都渲染不出来 ⇒ 用户看到「软件假死」。
    //     实测（Windows 真机日志 2026-11-16）：用户点击切换到
    //     20:56:04 新后端才 attach，中间 **14 秒**没有任何反应。
    //
    //   【修法】
    //     先 pause 旧后端（停止拉流），再把旧后端**停放**（park）——
    //     新后端（VLC）与旧 mpv 是两套独立引擎，可以并存；
    //     旧 mpv 的原生释放推迟到**离开播放页**时统一做。
    //     平台线程不再被占住 ⇒ 界面全程可响应（能看到加载态动画）。
    await _stopSaveAndReleaseBackend(
      pauseBeforeDispose: true,
      deferNativeDispose: true,
    );
    debugPrint('[HeinPlay] 旧后端已停放（原生释放延后到离开播放页），进入重建/起播阶段');

    // 🔴🔴🔴 2026-11-16：**不再销毁本地代理**（切后端时）。
    //
    //   【为什么原来要销毁】
    //     历史注释说「旧后端的 keep-alive 连接残留会让新后端经代理拉流时
    //     连接池被占满而阻塞」。但那条经验来自 fvp 时代（fvp 与代理共用
    //     一条直连通道），而现在的下载通道是**全局常驻的 SegmentFetcher
    //     （4 条复用连接）**，与后端无关；而销毁代理的代价却是实打实的：
    //       ① `proxy.stop()` 要**等在途分片下载结束**（弱网源上可达 8 秒
    //          的超时上限）⇒ 直接串在切换链路上 ⇒ 假死；
    //       ② 新代理**从零开始**：要重下 master、重展开变体、重收 1490 段
    //          分片表、重预热分片 ⇒ 起播从「命中本地」退化成「全部回源」。
    //
    //   【现在的做法】同一个代理实例继续用（端口不变 ⇒ 播放器侧地址不变），
    //     `AdFilterEngine.filterM3u8` 会检测到「同源」并走**复用**路径：
    //     已展开的播放列表、分片表、已预热/已预取的字节全部保留。
    //     切后端因此从「14 秒假死 + 7~15 秒起播」变成「秒级切换 + 即刻起播」。
    setState(() {
      _currentPlayerBackend = type;
      _initialized = false;
      _error = null;
    });

    await _initBackend();
    _backend?.fit = _videoFit;

    WindowsLogger.log(
      'HeinPlay',
      '切换播放器完成: $type（耗时 '
      '${DateTime.now().millisecondsSinceEpoch - switchStartMs}ms）',
    );

    if (mounted) {
      setState(() => _switchingSource = false);
    }
  }

  void _showEpisodeSelectorDialog() {
    _showControls();
    _controlsTimer?.cancel();
    setState(() => _dialogOpen = true);
    final titles = _currentVideoDetail.episodesTitles.isNotEmpty
        ? _currentVideoDetail.episodesTitles
        : List.generate(
            _currentVideoDetail.episodes.length,
            (i) => '第${i + 1}集',
          );

    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Color(0xFF14141F),
          title: Text(
            '选集',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              color: Color(0xFFF0F0F5),
            ),
          ),
          content: SizedBox(
            width: 400,
            height: 360,
            child: ListView.builder(
              itemCount: titles.length,
              itemBuilder: (context, index) {
                final selected = index == _currentEpisodeIndex;
                return FocusableWidget(
                  // 同“切换播放源”：选集项纳入全局焦点体系，回车 = 鼠标左键 = 选中。
                  autofocus: index == math.max(_currentEpisodeIndex, 0),
                  padding: EdgeInsets.zero,
                  onTap: () {
                    Navigator.of(context).pop();
                    _openEpisode(index);
                  },
                  child: ListTile(
                    selected: selected,
                    selectedTileColor: AppColors.primaryTint,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      side: BorderSide(
                        color: selected ? AppColors.primary : Color(0x14FFFFFF),
                      ),
                    ),
                    title: Text(
                      titles[index],
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? AppColors.primary
                            : Color(0xFFF0F0F5),
                      ),
                    ),
                    leading: selected
                        ? Icon(Icons.check, color: AppColors.primary)
                        : null,
                  ),
                );
              },
            ),
          ),
        );
      },
    ).then((_) {
      if (mounted) {
        setState(() => _dialogOpen = false);
        _startControlsTimer();
      }
    });
  }

  // 播放记录节流保存（15秒内最多保存一次；未真正起播时不落盘，避免覆盖上次进度）
  void _savePlayRecordThrottled() {
    if (_isRecordSaveThrottled) return;
    if (!_isPlaybackReadyForRecord()) return;
    _isRecordSaveThrottled = true;
    _savePlayRecordToLunaTV();
    Timer(const Duration(seconds: 15), () {
      _isRecordSaveThrottled = false;
    });
  }

  /// 仅当播放器已初始化且已取到有效时长时才允许写播放记录：
  /// 视频未就绪（黑屏卡死、duration 仍为 0）时不落盘，
  /// 防止用 playTime=0/totalTime=0 覆盖掉上次正常的续播进度。
  bool _isPlaybackReadyForRecord() {
    if (!(_initialized && _backend != null && _duration.inMilliseconds > 0)) {
      return false;
    }
    // 🔴 2026-10-23：起播定位尚未落地时，位置流恒为 0（mpv 要等 file-loaded
    //    才真正起播，慢源实测可达 12 秒）。此时写盘会用 playTime=0 覆盖掉
    //    切换前刚保存的有效进度 —— 真机（荣耀平板 V8 Pro 2026-10-23）
    //    实测：换源前存了 431s，换源后被覆盖成 0s，
    //    用户侧表现为「换源后读取播放记录失败 / 进度丢失」。
    if (_pendingInitialPositionMs > 0) return false;
    return true;
  }

  /// Windows 播放页键盘快捷键处理。
  ///
  /// 不再使用 Focus 控件（TV 遥控焦点环不适合桌面鼠标操作），直接通过
  /// HardwareKeyboard 全局监听，确保无论焦点在哪里都能响应播放控制。
  /// 确认键：主键盘回车 / 小键盘回车（Windows 端二者等价，均为“确认”）。
  bool _isConfirmKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;

  /// 播放页按键绑定：把回车/小键盘回车/ESC 改绑到本页 Intent，
  /// 避免被 Flutter 默认的 ActivateIntent / DismissIntent 拿去「激活焦点上的
  /// 任意按钮」（详见 build 中的说明）。
  static const Map<ShortcutActivator, Intent> _playerKeyShortcuts =
      <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.enter): _PlayerConfirmIntent(),
    SingleActivator(LogicalKeyboardKey.numpadEnter): _PlayerConfirmIntent(),
    SingleActivator(LogicalKeyboardKey.escape): _PlayerBackIntent(),
  };

  Map<Type, Action<Intent>> get _playerKeyActions => <Type, Action<Intent>>{
        _PlayerConfirmIntent: CallbackAction<_PlayerConfirmIntent>(
          onInvoke: (_) {
            _onShortcutConfirm();
            return null;
          },
        ),
        _PlayerBackIntent: CallbackAction<_PlayerBackIntent>(
          onInvoke: (_) {
            _onShortcutBack();
            return null;
          },
        ),
      };

  /// 这里**故意不执行任何动作**，只消费回车。
  ///
  /// [HardwareKeyboard] 的 handler（[_handleHardwareKeyEvent]）在焦点树之前收到按键，
  /// 确认逻辑已在那里完成；本 Shortcuts 仅用于把回车从 Flutter 默认的
  /// `ActivateIntent`（激活焦点上的按钮，会触发返回/退出）上摘掉。
  ///
  /// 若此处再确认一次，同一次回车就会执行两次 action：
  /// 倍速 1.0→1.25→1.5 直接跳两档、画面比例跳过一档、
  /// 无弹窗的选项（全屏/小窗）切换两次等于没切。
  void _onShortcutConfirm() {
    // 仅消费，不执行动作。
  }

  /// 这里**故意不执行任何动作**，只消费 ESC（与 [_onShortcutConfirm] 同源）。
  ///
  /// ESC 的返回动作由 [app_windows] 里的全局 handler 统一发起
  /// （`HardwareKeyboard` handler 在焦点树之前收到按键 → `maybePop` →
  /// 本页 `PopScope.onPopInvokedWithResult` 按优先级决策）。
  ///
  /// 若此处再调一次 `maybePop`，同一次 ESC 就会连退两层：
  /// `HardwareKeyboard` 的 handler 返回 true **并不能阻止**事件继续进入焦点树，
  /// 本 Intent 会被再触发一次——第一次 pop 掉本页后，第二次会把上一层页面
  /// （详情页/分类页）也一并 pop 掉。日志实证：一次 ESC 出现两条
  /// `PopScope 被触发`，第二条 `didPop=true` 即多退的那一层。
  void _onShortcutBack() {
    // 仅消费，不执行动作。
  }

  bool _handleHardwareKeyEvent(KeyEvent event) {
    // 页面销毁后 handler 可能仍在收到按键（如 ESC 的 KeyUp 落在 pop 销毁窗口），
    // 访问 defunct context 会抛异常导致闪退，先做 mounted 防护。
    if (!mounted) return false;
    // 仅在当前页面位于栈顶时处理，避免影响其他页面/对话框。
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return false;

    // 处理按键释放：停止长按连续 seek。
    if (event is KeyUpEvent) {
      if (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
          event.logicalKey == LogicalKeyboardKey.arrowRight) {
        // 左右键释放后重新计时，确保操作结束后控制栏不会立刻消失。
        // 控制栏已获得焦点时左右键用于按钮导航，不重启快退快进计时。
        if (_controlsVisible && !_controlBarFocused) _startControlsTimer();
        return true;
      }
      // 确认键（回车 / 小键盘回车）的 KeyUp 必须一并消费，不能放它继续传播：
      // 否则它会进入 Flutter 焦点树，由默认快捷键再触发一次 ActivateIntent，
      // 表现为「回车已经确认生效，紧接着又激活了一次焦点项」——即用户看到的
      // “回车选择了、马上又退出/返回”。KeyDown 与 KeyUp 必须成对消费。
      if (_isConfirmKey(event.logicalKey)) return true;
      return false;
    }

    // 长按产生的 KeyRepeat 同理要点掉，避免焦点树把重复的确认键当成多次激活。
    if (event is! KeyDownEvent) {
      if (_isConfirmKey(event.logicalKey)) return true;
      return false;
    }

    // 控制栏可见期间，任何按键都算「用户仍在操作」，重置自动隐藏倒计时。
    // 超时只能在「不移动焦点、无操作」时才开始计算；否则用户在控制栏上挑选
    // 选项（回车确认、方向键导航）的过程中，控制栏会到点自动隐藏，导致
    // 「还没选完控制栏就消失了」。
    if (_controlsVisible) _startControlsTimer();

    // 回车 / 小键盘回车：统一作为“确认”键，激活当前（悬停 / 默认）控制栏按钮。
    // 与鼠标左键点击 = 确认 完全一致；绝不触发播放/暂停，也绝不退出播放。
    // 控制栏未显示时先显示并聚焦默认（播放）按钮再激活，使“回车=确认”全局一致。
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      // 回车 = 鼠标左键 = 确认「当前（鼠标最后悬停）的控制栏按钮」。
      // 关键：不能用 _showControls() —— 它内部会把 _controlFocusIndex 重置为 0，
      // 导致控制栏自动隐藏后回车永远只激活“播放/暂停”，弹窗选项（选集/换源/
      // 播放器）永远打不开。这里仅显示控制栏（不重置焦点索引），沿用 hover 的 index。
      if (!_controlsVisible) _showControlsWithoutFocusShift();
      _setControlFocus(_controlFocusIndex);
      final btns = _controlBarButtons;
      final ci = _controlFocusIndex.clamp(0, btns.length - 1);
      debugPrint('[回车确认] index=$ci label=${btns[ci].label}');
      _handleControlBarKey(event.logicalKey);
      return true;
    }

    // 控制栏键盘导航：方向键在按钮间移动（不再快退/快进），避免与“确认”冲突。
    // 鼠标悬停已通过 _setControlFocus 进入焦点态，这里补齐键盘路径。
    if (_controlBarFocused && _controlsVisible) {
      final handled = _handleControlBarKey(event.logicalKey);
      if (handled) return true;
    } else if (_controlsVisible &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      // 控制栏可见但未获键盘焦点：**只有「下」键**进入焦点态。
      //
      // 左/右绝不能在这里被截走。左键快退会顺带显示控制栏
      // （_showControlsWithoutFocusShift 令 _controlsVisible = true），
      // 若此处也接管左右键，那么第二次按左键就变成「移动焦点」而不是「快退」，
      // 表现为「快退/快进只灵一下」。左/右保持快退/快进语义（落到下方 switch），
      // 上键仅保持控制栏可见，同样落 switch。
      _setControlFocus(_controlFocusIndex);
      return true;
    }

    debugPrint('Windows 播放页按键: ${event.logicalKey}');

    switch (event.logicalKey) {
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.space:
      case LogicalKeyboardKey.mediaPlayPause:
        _togglePlay();
        return true;
      case LogicalKeyboardKey.mediaPlay:
        _backend?.play();
        return true;
      case LogicalKeyboardKey.mediaPause:
        _backend?.pause();
        return true;
      case LogicalKeyboardKey.arrowLeft:
        _seekBy(Duration(seconds: -_seekStep));
        // 快退时显示控制栏（含进度条）与手势标识，但不抢焦点（与 TV 版一致：
        // 未显示控制栏时左右键只做快退/快进，不激活控制栏焦点）。
        _showControlsWithoutFocusShift();
        _showGestureIndicator('快退', Icons.fast_rewind);
        return true;
      case LogicalKeyboardKey.arrowRight:
        _seekBy(Duration(seconds: _seekStep));
        // 快进时显示控制栏（含进度条）与手势标识，但不抢焦点（与 TV 版一致）。
        _showControlsWithoutFocusShift();
        _showGestureIndicator('快进', Icons.fast_forward);
        return true;
      case LogicalKeyboardKey.arrowUp:
        // 上键仅显示控制栏但不激活控制栏焦点（与 TV 版一致）。
        _showControlsWithoutFocusShift();
        return true;
      case LogicalKeyboardKey.arrowDown:
        // 仅“下”键激活控制栏焦点（与 TV 版一致）。
        _showControls();
        return true;
      case LogicalKeyboardKey.mediaTrackNext:
        _nextEpisode();
        return true;
      case LogicalKeyboardKey.mediaTrackPrevious:
        _previousEpisode();
        return true;
      case LogicalKeyboardKey.contextMenu:
      case LogicalKeyboardKey.mediaFastForward:
      case LogicalKeyboardKey.mediaRewind:
        _toggleControls();
        return true;
      case LogicalKeyboardKey.escape:
        // Windows：ESC 统一交给全局 handler（app_windows._handleEscKey）执行
        // maybePop，由本页 PopScope 决定：全屏先退出全屏、控制栏先隐藏、否则返回。
        // HardwareKeyboard 会调用所有注册的 handler，若这里也处理 ESC 会与全局
        // handler 同时触发异步窗口操作导致并发卡死/闪退，因此返回 false 不消费。
        return false;
      default:
        return false;
    }
  }

  /// 控制栏按钮（顺序与 [_buildBottomControls] 中的视觉顺序一致），用于键盘焦点导航。
  /// 任何一端新增按钮都必须同时更新这里与下方 build 中的 focused 索引。
  List<({IconData icon, String label, VoidCallback action, bool isIcon})>
      get _controlBarButtons {
    final list =
        <({IconData icon, String label, VoidCallback action, bool isIcon})>[];
    list.add((
      icon: _playing ? Icons.pause : Icons.play_arrow,
      label: _playing ? '暂停' : '播放',
      action: _togglePlay,
      isIcon: true,
    ));
    list.add((
      icon: Icons.skip_previous,
      label: '上一集',
      action: _previousEpisode,
      isIcon: true,
    ));
    list.add((
      icon: Icons.skip_next,
      label: '下一集',
      action: _nextEpisode,
      isIcon: true,
    ));
    if (DeviceUtils.isDesktop) {
      list.add((
        icon: isWindowsFullScreen ? Icons.fullscreen_exit : Icons.fullscreen,
        label: isWindowsFullScreen ? '退出全屏' : '全屏',
        action: toggleWindowsFullscreen,
        isIcon: false,
      ));
      list.add((
        icon: _isMiniPlayer
            ? Icons.picture_in_picture_alt
            : Icons.picture_in_picture_alt_outlined,
        label: _isMiniPlayer ? '恢复窗口' : '小窗播放',
        action: _toggleMiniPlayer,
        isIcon: false,
      ));
      list.add((
        icon: _isAlwaysOnTop ? Icons.push_pin : Icons.push_pin_outlined,
        label: _isAlwaysOnTop ? '取消置顶' : '置顶',
        action: _toggleAlwaysOnTop,
        isIcon: false,
      ));
    }
    if (_currentVideoDetail.source.isNotEmpty &&
        _currentVideoDetail.id.isNotEmpty) {
      list.add((
        icon: Icons.skip_next,
        label: '跳过',
        action: _showSkipConfigDialog,
        isIcon: false,
      ));
    }
    list.add((
      icon: Icons.aspect_ratio,
      label: _videoFitLabel(_videoFit),
      action: _cycleVideoFit,
      isIcon: false,
    ));
    list.add((
      icon: Icons.settings_applications,
      label: _playerBackendLabel(_currentPlayerBackend),
      action: _showPlayerBackendSelectorDialog,
      isIcon: false,
    ));
    list.add((
      icon: Icons.speed,
      label: _playbackSpeedLabel(_playbackSpeed),
      action: _cyclePlaybackSpeed,
      isIcon: false,
    ));
    if (_canSwitchSource) {
      list.add((
        icon: Icons.swap_horiz,
        label: '换源',
        action: _showSourceSelectorDialog,
        isIcon: false,
      ));
    }
    if (_currentVideoDetail.episodes.length > 1) {
      list.add((
        icon: Icons.list,
        label: '选集',
        action: _showEpisodeSelectorDialog,
        isIcon: false,
      ));
    }
    return list;
  }

  /// 鼠标悬停或键盘导航到达某控制栏按钮时，统一设置单一焦点。
  ///
  /// 鼠标与键盘共用同一个 [_controlFocusIndex]：鼠标移到哪个按钮，焦点就显示
  /// 在那里；键盘左右键也移动同一索引。由此消除“鼠标焦点 + 键盘焦点”两重视觉。
  void _setControlFocus(int index) {
    if (!_controlsVisible) {
      // 鼠标悬停控制栏按钮时先显示控制栏，否则悬停无法聚焦、回车无法确认。
      _showControlsWithoutFocusShift();
    } else {
      // 控制栏已显示：鼠标在按钮上移动 / 键盘导航到某个按钮都算「有操作」，
      // 必须重置自动隐藏倒计时，否则用户还在挑选按钮时控制栏就超时消失。
      _startControlsTimer();
    }
    if (_controlFocusIndex == index && _controlBarFocused) return;
    setState(() {
      _controlBarFocused = true;
      _controlFocusIndex = index;
    });
  }

  /// 控制栏是否显示焦点高亮。
  ///
  /// 弹窗（选集 / 换源 / 播放器 / 跳过）打开时必须为 false：弹窗内自成一套焦点
  /// 体系，此时控制栏按钮再亮着焦点框，画面上就会出现「弹窗内一个焦点 + 弹窗外
  /// 一个焦点」的双高亮，用户会以为焦点跑到了弹窗外。
  bool get _controlFocusVisible => _controlBarFocused && !_dialogOpen;

  /// 控制栏获得键盘焦点后，方向键在按钮间移动、回车激活当前按钮。
  /// 返回 true 表示已消费该键；返回 false 的键（如 ESC）交回常规逻辑处理。
  bool _handleControlBarKey(LogicalKeyboardKey key) {
    final btns = _controlBarButtons;
    if (btns.isEmpty) return false;
    switch (key) {
      case LogicalKeyboardKey.arrowLeft:
        setState(() =>
            _controlFocusIndex = (_controlFocusIndex - 1).clamp(0, btns.length - 1));
        return true;
      case LogicalKeyboardKey.arrowRight:
        setState(() =>
            _controlFocusIndex = (_controlFocusIndex + 1).clamp(0, btns.length - 1));
        return true;
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.arrowDown:
        // 控制栏为单行，上下键不移动焦点，仅保持控制栏可见（避免误触快退/快进）。
        return true;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.space:
        btns[_controlFocusIndex.clamp(0, btns.length - 1)].action();
        return true;
      default:
        return false;
    }
  }

  void _onTapScreen() {
    _toggleControls();
  }

  void _onDoubleTapScreen() {
    if (_isMiniPlayer) {
      // 小窗双击：先恢复普通窗口，再进入全屏；
      // 直接从受限的小窗切全屏可能导致退出全屏后回到小窗尺寸。
      _restoreAndEnterFullscreen();
    } else {
      // 普通/全屏双击：切换全屏状态。
      // 先同步一次窗口状态，避免本地变量失步导致双击进入全屏被误判为退出。
      onWindowsDoubleTap();
    }
  }

  /// 小窗模式下双击：先恢复到普通窗口，再进入全屏。
  Future<void> _restoreAndEnterFullscreen() async {
    try {
      if (_isMiniPlayer) {
        debugPrint('小窗双击：先恢复普通窗口');
        await _toggleMiniPlayer();
        // 等待窗口管理器完成恢复，避免尺寸/状态不同步。
        await Future.delayed(Duration(milliseconds: 400));
        await WindowsWindowUtils.ensureResizableFrame();
      }
      // 若恢复后已经处于全屏（进入小窗前就是全屏），无需再次切换。
      if (isWindowsFullScreen) {
        debugPrint('小窗双击：恢复后已是全屏，跳过切换');
        return;
      }
      debugPrint('小窗双击：再进入全屏');
      onWindowsDoubleTap();
    } catch (e) {
      debugPrint('小窗双击进入全屏失败: $e');
    }
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    final twoDigits = (int n) => n.toString().padLeft(2, '0');
    if (hours > 0) {
      return '${twoDigits(hours)}:${twoDigits(minutes)}:${twoDigits(seconds)}';
    }
    return '${twoDigits(minutes)}:${twoDigits(seconds)}';
  }

  String get _episodeTitle {
    final titles = _currentVideoDetail.episodesTitles;
    if (titles.isNotEmpty && _currentEpisodeIndex < titles.length) {
      return titles[_currentEpisodeIndex];
    }
    return '第${_currentEpisodeIndex + 1}集';
  }

  String _formatSpeed(double? speedBps) {
    if (speedBps == null) return '';
    if (speedBps == -1.0) return '可用';
    if (speedBps <= 0) return '不可用';
    if (speedBps >= 1024 * 1024) {
      return '${(speedBps / 1024 / 1024).toStringAsFixed(2)} MB/s';
    }
    return '${(speedBps / 1024).toStringAsFixed(1)} KB/s';
  }

  void _cycleVideoFit() {
    setState(() {
      switch (_videoFit) {
        case BoxFit.contain:
          _setVideoFit(BoxFit.cover);
          break;
        case BoxFit.cover:
          _setVideoFit(BoxFit.fill);
          break;
        default:
          _setVideoFit(BoxFit.contain);
      }
    });
    _backend?.fit = _videoFit;
    _showControlsWithoutFocusShift();
  }

  void _cyclePlaybackSpeed() {
    setState(() {
      switch (_playbackSpeed) {
        case 1.0:
          _playbackSpeed = 1.25;
          break;
        case 1.25:
          _playbackSpeed = 1.5;
          break;
        case 1.5:
          _playbackSpeed = 2.0;
          break;
        default:
          _playbackSpeed = 1.0;
      }
    });
    _backend?.setSpeed(_playbackSpeed);
    _showControlsWithoutFocusShift();
  }

  String _playbackSpeedLabel(double speed) {
    if (speed == 1.0) return '倍速';
    return '${speed}x';
  }

  String _videoFitLabel(BoxFit fit) {
    switch (fit) {
      case BoxFit.contain:
        return '原始比例';
      case BoxFit.cover:
        return '填充';
      case BoxFit.fill:
        return '拉伸';
      default:
        return '原始比例';
    }
  }

  String _playerBackendLabel(PlayerBackendType type) {
    switch (type) {
      case PlayerBackendType.exo:
        return 'ExoPlayer';
      // fvp 已摘除，保留分支仅为穷尽 switch（历史存储值由迁移兜底）
      case PlayerBackendType.fvp:
        return 'FVP（已移除）';
      case PlayerBackendType.vlc:
        return 'VLC';
      case PlayerBackendType.mpv:
        return 'MPV';
    }
  }

  Future<void> _toggleMiniPlayer() async {
    if (!DeviceUtils.isDesktop || _togglingMiniPlayer) return;
    _togglingMiniPlayer = true;
    try {
      if (_isMiniPlayer) {
        // 恢复普通窗口：必须先放开尺寸限制，否则 setBounds/setFullScreen 会被小窗的
        // 最大尺寸截断，导致窗口无法放大、无法真正全屏。
        await windowManager.setMaximumSize(_kUnboundedSize);
        await windowManager.setMinimumSize(Size(320, 180));
        await windowManager.setResizable(true);
        await windowManager.setTitleBarStyle(_previousTitleBarStyle);
        await windowManager.setAlwaysOnTop(false);
        await WindowsWindowUtils.ensureResizableFrame();

        if (_wasFullScreenBeforeMini) {
          // 进入小窗前是全屏：先恢复保存的窗口尺寸，再重新进入全屏。
          if (_isValidNormalBounds(_previousWindowBounds)) {
            await windowManager.setBounds(_previousWindowBounds!);
            await Future.delayed(Duration(milliseconds: 200));
          } else {
            await windowManager.setSize(_kNormalMinSize);
            await windowManager.center();
            await Future.delayed(Duration(milliseconds: 200));
          }
          // 进入全屏前必须先恢复普通标题栏，否则 window_manager 在 is_frameless_
          // 为 true 时不会执行实际全屏 resize。
          await windowManager.setTitleBarStyle(TitleBarStyle.normal);
          await windowManager.setFullScreen(true);
          setWindowsFullScreenState(true);
        } else if (_isValidNormalBounds(_previousWindowBounds)) {
          await windowManager.setBounds(_previousWindowBounds!);
        } else {
          // 兜底：恢复到默认居中窗口。
          await windowManager.setSize(_kNormalMinSize);
          await windowManager.center();
        }
        // 恢复正常窗口的最小尺寸限制，并强制刷新框架确保可拉伸。
        await Future.delayed(Duration(milliseconds: 100));
        await windowManager.setMinimumSize(_kNormalMinSize);
        await windowManager.setMaximumSize(_kUnboundedSize);
        await WindowsWindowUtils.ensureResizableFrame();
        // 兜底：如果恢复后的窗口仍然过小，强制设置为默认正常尺寸并居中。
        try {
          final restoredBounds = await windowManager.getBounds();
          if (restoredBounds.width < _kNormalMinSize.width ||
              restoredBounds.height < _kNormalMinSize.height) {
            debugPrint('小窗恢复后尺寸异常，强制恢复默认尺寸: $restoredBounds');
            await windowManager.setSize(_kNormalMinSize);
            await windowManager.center();
            await WindowsWindowUtils.ensureResizableFrame();
          }
        } catch (e) {
          debugPrint('小窗恢复后校验尺寸失败: $e');
        }
        if (mounted) setState(() => _isMiniPlayer = false);
      } else {
        // 进入小窗前若处于全屏，先通过 mixin 退出全屏（会正确保存/恢复窗口边界）。
        // 先同步一次窗口状态，避免本地变量与 window_manager 内部变量不一致。
        await syncWindowsFullscreenState();
        _wasFullScreenBeforeMini = isWindowsFullScreen;
        if (_wasFullScreenBeforeMini) {
          await toggleWindowsFullscreen();
          // 等待窗口管理器完成退出全屏，再读取正常窗口尺寸。
          await Future.delayed(Duration(milliseconds: 500));
        }
        // 保存当前窗口尺寸、位置和标题栏样式。
        // 每次进入小窗都刷新保存的边界，避免使用过期尺寸导致恢复后窗口变小。
        // 以插件的 isFullScreen 为准排除全屏状态；若插件报告非全屏但边界接近
        // 屏幕尺寸（可能是手动最大化），则放弃保存，恢复时使用默认居中窗口。
        final isPluginFullscreen = await windowManager.isFullScreen();
        final bounds = await windowManager.getBounds();
        if (!isPluginFullscreen &&
            _isValidNormalBounds(bounds) &&
            !_isNearScreenSize(bounds)) {
          _previousWindowBounds = bounds;
        } else {
          _previousWindowBounds = null;
        }
        _previousTitleBarStyle = TitleBarStyle.normal;
        debugPrint(
          '进入小窗: previousBounds=$_previousWindowBounds, '
          'wasFullScreen=$_wasFullScreenBeforeMini',
        );
        // 使用物理显示器尺寸计算小窗位置，避免依赖当前窗口尺寸导致越界。
        final view = View.of(context);
        final pixelRatio = view.devicePixelRatio;
        final displaySize = view.display.size;
        final screenSize = Size(
          displaySize.width / pixelRatio,
          displaySize.height / pixelRatio,
        );
        const miniSize = Size(480, 270);
        final position = Offset(
          math.max(0, screenSize.width - miniSize.width - 20),
          math.max(0, screenSize.height - miniSize.height - 80),
        );
        // 小窗仅做界面精简，不限制最大尺寸，允许用户自由拉伸。
        await windowManager.setMinimumSize(_kMiniMinSize);
        await windowManager.setMaximumSize(_kUnboundedSize);
        await windowManager.setResizable(true);
        // 隐藏系统标题栏，通过播放区域拖动窗口，通过四周自定义热区调整大小。
        await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
        await WindowsWindowUtils.ensureResizableFrame();
        await windowManager.setBounds(
          Rect.fromLTWH(
            position.dx,
            position.dy,
            miniSize.width,
            miniSize.height,
          ),
        );
        await Future.delayed(Duration(milliseconds: 100));
        await WindowsWindowUtils.ensureResizableFrame();
        if (mounted) setState(() => _isMiniPlayer = true);
      }
    } catch (e) {
      debugPrint('小窗播放切换失败: $e');
    } finally {
      _togglingMiniPlayer = false;
    }
  }

  Future<void> _toggleAlwaysOnTop() async {
    if (!DeviceUtils.isDesktop) return;
    try {
      final current = await windowManager.isAlwaysOnTop();
      final next = !current;
      await windowManager.setAlwaysOnTop(next);
      if (mounted) setState(() => _isAlwaysOnTop = next);
    } catch (e) {
      debugPrint('切换置顶失败: $e');
    }
  }

  Future<void> _restoreNormalWindowIfMini() async {
    if (!DeviceUtils.isDesktop || !_isMiniPlayer || _togglingMiniPlayer) return;
    _togglingMiniPlayer = true;
    try {
      // 先放开尺寸限制，再恢复窗口边界，避免被小窗最大尺寸截断。
      await windowManager.setMaximumSize(_kUnboundedSize);
      await windowManager.setMinimumSize(Size(320, 180));
      await windowManager.setResizable(true);
      await windowManager.setTitleBarStyle(_previousTitleBarStyle);
      await windowManager.setAlwaysOnTop(false);
      await WindowsWindowUtils.ensureResizableFrame();
      if (_isValidNormalBounds(_previousWindowBounds)) {
        await windowManager.setBounds(_previousWindowBounds!);
      } else {
        await windowManager.setSize(_kNormalMinSize);
        await windowManager.center();
      }
      await Future.delayed(Duration(milliseconds: 100));
      await windowManager.setMinimumSize(_kNormalMinSize);
      await windowManager.setMaximumSize(_kUnboundedSize);
      await WindowsWindowUtils.ensureResizableFrame();
      // 兜底：如果恢复后的窗口仍然过小，强制设置为默认正常尺寸并居中。
      try {
        final restoredBounds = await windowManager.getBounds();
        if (restoredBounds.width < _kNormalMinSize.width ||
            restoredBounds.height < _kNormalMinSize.height) {
          debugPrint('退出播放页恢复后尺寸异常，强制恢复默认尺寸: $restoredBounds');
          await windowManager.setSize(_kNormalMinSize);
          await windowManager.center();
          await WindowsWindowUtils.ensureResizableFrame();
        }
      } catch (e) {
        debugPrint('退出播放页恢复后校验尺寸失败: $e');
      }
      if (mounted) setState(() => _isMiniPlayer = false);
    } catch (e) {
      debugPrint('恢复普通窗口失败: $e');
    } finally {
      _togglingMiniPlayer = false;
    }
  }


  /// 上报播放缓冲水位，供后台测速让路判断。
  ///
  /// 缓冲剩余量 = 缓冲末端 - 当前播放位置；低于阈值说明播放器正在等数据，
  /// 此时后台测速应完全停手，把带宽全部让给缓冲。
  void _reportBufferHealth(Duration position) {
    final id = _playbackSessionId;
    if (id == null) return;
    final remaining = _buffered - position;
    PlaybackActivity.instance.reportBufferStarved(
      id,
      remaining < const Duration(seconds: 3),
    );
  }
  @override
  void dispose() {
    _textureWarmupTimer?.cancel();
    _textureWarmupTimer = null;
    disposeWindowsFullscreen();
    _mouseInactivityTimer?.cancel();
    _mouseInactivityTimer = null;
    // 页面销毁时确保光标恢复可见，避免鼠标隐藏状态泄漏到其它页面。
    WindowsWindowUtils.setCursorVisible(true);
    _restoreNormalWindowIfMini();
    HardwareKeyboard.instance.removeHandler(_handleHardwareKeyEvent);
    _controlsTimer?.cancel();
    _gestureIndicatorTimer?.cancel();
    _clockTimer?.cancel();
    _autoSwitchTimer?.cancel();
    _readyRecoveryTimer?.cancel();
    _initialPositionRestoreTimer?.cancel();
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    // 释放播放会话：后台测速恢复全速
    final sessionId = _playbackSessionId;
    if (sessionId != null) {
      PlaybackActivity.instance.closeSession(sessionId);
      _playbackSessionId = null;
    }

    // 立即保存播放记录到 LunaTV
    _savePlayRecordToLunaTV();

    // 销毁播放器后端。
    //
    // 直播页的播放器挂在 LivePlayer widget 上，随 widget 树卸载时销毁，
    // 此时 VideoPlayer 纹理已从渲染树移除，释放无竞态；点播页后端挂在
    // State 上，若在 State.dispose 中立即销毁，VideoPlayer 纹理仍挂载于
    // 正在卸载的子树，Windows FVP 释放纹理时易与渲染线程竞态导致闪退。
    // 因此先立即暂停（停止渲染与声音），再延迟到 widget 树卸载完成后销毁。
    final backend = _backend;
    _backend = null;
    if (backend != null) {
      unawaited(
        backend.pause().catchError((Object e) {
          debugPrint('PlayerScreen 退出暂停播放器失败: $e');
        }),
      );
      unawaited(
        Future<void>.delayed(Duration(milliseconds: 500), () async {
          try {
            await backend.dispose();
          } catch (e) {
            debugPrint('PlayerScreen 延迟销毁播放器失败: $e');
          }
        }),
      );
    }

    // 🔴🔴🔴 2026-11-16：释放**被停放的旧后端**（切播放器后端时停放的）。
    //   此刻页面已关闭，界面冻结不可见 ⇒ 原生释放的耗时不再影响体验。
    final parked = List<VideoPlayerBackend>.from(_parkedBackends);
    _parkedBackends.clear();
    for (final p in parked) {
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 800), () async {
          try {
            await p.dispose().timeout(const Duration(seconds: 15));
            debugPrint('PlayerScreen 停放后端释放完成: ${p.runtimeType}');
          } catch (e) {
            debugPrint('PlayerScreen 停放后端释放失败（忽略）: $e');
          }
        }),
      );
    }

    // 退出播放页后允许系统自动休眠/降亮度
    WakelockPlus.disable().catchError((e) {
      debugPrint('PlayerScreen: 禁用屏幕常亮失败: $e');
    });

    // 释放本地 M3U8 代理
    AdFilterEngine.dispose();

    widget.sourcesNotifier?.removeListener(_onSourcesChanged);

    super.dispose();
  }

  /// 详情页在后台搜索/测速到新源或重排后，通过 [sourcesNotifier] 同步到播放页。
  /// 保持当前正在播放的源仍处于选中状态，确保换源列表实时刷新且不会跳到其他源。
  void _onSourcesChanged() {
    if (!mounted) return;
    setState(() {
      final candidates = [
        '${_currentVideoDetail.source}+${_currentVideoDetail.id}',
        if (_initialSourceKey != null && _initialSourceKey!.isNotEmpty)
          _initialSourceKey!,
      ];
      final currentKey =
          _sources.isNotEmpty && _currentSourceIndex < _sources.length
          ? '${_sources[_currentSourceIndex].source}+${_sources[_currentSourceIndex].id}'
          : null;
      if (currentKey != null &&
          currentKey.isNotEmpty &&
          !candidates.contains(currentKey)) {
        candidates.add(currentKey);
      }

      var newIndex = -1;
      for (final key in candidates) {
        if (key.isEmpty || key == '+') continue;
        final index = _sources.indexWhere((s) => '${s.source}+${s.id}' == key);
        if (index >= 0) {
          newIndex = index;
          break;
        }
      }

      if (newIndex >= 0) {
        _currentSourceIndex = newIndex;
      } else {
        _currentSourceIndex = _currentSourceIndex.clamp(
          0,
          _sources.isEmpty ? 0 : _sources.length - 1,
        );
      }
    });
    _syncPlaybackSourceKey();
  }

  /// 🔴 2026-10-23：把当前正在播放的源标识上报给 [PlaybackActivity]。
  ///
  /// 测速据此**跳过正在播放的源**（该源只识别分辨率、不测速），避免测出的
  /// 速度被自身播放流污染（表现为「一开始播放源速度就显示很慢」），也避免
  /// 对同一份流量重复占用带宽。换源后需要重新上报。
  void _syncPlaybackSourceKey() {
    final sessionId = _playbackSessionId;
    if (sessionId == null) return;
    final key = _sources.isNotEmpty && _currentSourceIndex < _sources.length
        ? '${_sources[_currentSourceIndex].source}+${_sources[_currentSourceIndex].id}'
        : '${_currentVideoDetail.source}+${_currentVideoDetail.id}';
    PlaybackActivity.instance.reportCurrentSource(sessionId, key);
  }

  /// 保存播放记录：先写入本地确保立即可见，再异步上传 LunaTV。
  /// 串行化（同一时间只允许一个保存任务）；未真正起播或进度无效时不落盘，
  /// 进度越界时钳制在 [0, 总时长] 内，防止脏数据导致下次续播 seek 异常。
  Future<void> _savePlayRecordToLunaTV() async {
    if (_recordSaveInFlight) return;
    if (!_isPlaybackReadyForRecord()) return;
    _recordSaveInFlight = true;
    try {
      final totalSec = _duration.inSeconds;
      final rawPos = _position.inSeconds;
      // 🔴 2026-10-23：起播位置为 0 时**不得覆盖**已有的有效进度。
      //   真机（荣耀平板 V8 Pro 2026-10-23 14:58，换源到 zuidazy.co）：
      //   mpv 的 file-loaded 迟了 12 秒，期间位置流恒为 0，被节流保存写盘成
      //   playTime=0s，把切换前刚保存的 431s 抹掉 ——
      //   用户侧表现为「换源后读取播放记录失败 / 进度丢失」。
      //   这里做双保险：既拦「起播定位未落地」，也拦「位置为 0 且已有进度」。
      if (rawPos <= 0) {
        final existing = await PlayRecordService.getLatestLocalByTitle(
          _currentVideoDetail.title,
          year: _currentVideoDetail.year,
        );
        if (existing != null && existing.playTime > 0) {
          debugPrint(
            '[HeinPlay] 起播位置为 0，保留既有进度 playTime=${existing.playTime}s（不覆盖）',
          );
          return;
        }
      }
      final playSec = rawPos < 0 ? 0 : (rawPos > totalSec ? totalSec : rawPos);
      final record = PlayRecord(
        id: _currentVideoDetail.id,
        source: _currentVideoDetail.source,
        title: _currentVideoDetail.title,
        sourceName: _currentVideoDetail.source,
        cover: _currentVideoDetail.poster,
        year: _currentVideoDetail.year,
        index: _currentEpisodeIndex + 1, // 1-based
        totalEpisodes: _currentVideoDetail.episodes.length,
        playTime: playSec,
        totalTime: totalSec,
        saveTime: DateTime.now().millisecondsSinceEpoch,
        searchTitle: _currentVideoDetail.title,
        doubanId: _currentVideoDetail.doubanId?.toString(),
      );

      await PlayRecordService.save(record);
      debugPrint(
        '[HeinPlay] 播放记录已保存: index=${record.index} playTime=${record.playTime}s totalTime=${record.totalTime}s',
      );
    } catch (e) {
      // 保存失败不阻塞退出
      debugPrint('保存播放记录失败: $e');
    } finally {
      _recordSaveInFlight = false;
    }
  }

  /// 🔴🔴 2026-10-27 起播死锁修复：`_initialized` 尚未置位时，先把 mpv 的
  ///   Texture 挂进 widget 树，让引擎有东西可绘制 → populate 被调 →
  ///   native 建 render context → 补发 loadfile → 时长就绪。
  ///
  ///   详见 [_buildVideo] 里的四环死锁注释。
  Widget _buildEarlyTextureLayer() {
    final tid = _mpvTextureId;
    if (tid == null) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        // 尺寸必须照旧上报给壳（壳据此建 FBO），否则 mpv 的 letterbox 无依据。
        _reportVideoViewSize(constraints);
        return Container(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _warmupTexture(tid),
              // 加载指示器**叠在**纹理之上：纹理在树里才能出画，
              // 但此时还没有任何内容可显示，遮罩只是观感。
              Center(child: TechLoadingIndicator()),
            ],
          ),
        );
      },
    );
  }

  Widget _buildVideo() {
    // 🔴🔴 2026-10-23 修复（Windows 换源黑屏根因）：
    //   换源期间**绝不能**把视频层从 widget 树里卸载。
    //
    //   原先这里 `if (_switchingSource) return ColoredBox(color: Colors.black);`
    //   会把 VLC 的 VlcPlayer（PlatformView）整个摘掉 → PlatformView detach →
    //   libvlc 的 controller 失去 attach → 随后 VLC 原地换源里的
    //   `setMedia(source, autoPlay: true)` 落在**未 attach** 的 controller 上
    //   （setMediaFromMedia 被静默跳过）→ 媒体在播但**没有画面输出** → 换源黑屏。
    //   日志实证：换源瞬间紧跟「忽略 controller 未 attach 的 transient 调用」，
    //   而「原地换源成功」却看不到画面。
    //
    //   修法：视频层保持挂载（PlatformView 不 detach → controller 始终 attach），
    //   切换提示由上层的 _buildSwitchingOverlay() 叠加呈现。
    //   换「播放器」时后端本身会被释放重建（_backend 变 null → 这里返回加载指示器），
    //   那种情况下 PlatformView 本就要重建，不受影响。
    if (_backend == null) {
      return Center(
        child: TechLoadingIndicator(),
      );
    }
    // 🔴🔴 2026-10-27 起播 15 秒空等的**真根因**修复（Linux 桌面端点播）。
    //
    //   69 真机日志闭环（2026-10-27 20:07:52 ~ 20:08:06）：
    //     20:07:52 native:「open 早于 render context：已暂存 …」
    //             → mpv 尚未 loadfile
    //     20:07:52 Dart  :「init 返回 textureId」（纹理已注册）
    //     20:08:06 native:「首次 populate」⇒ 才建 render context、才补发 loadfile
    //     20:08:06 Dart  :「视频层尺寸上报」⇒ **这一刻视频层才第一次进树**
    //
    //   四环死锁：
    //     ① mpv 的 render context 只能在**首次 populate** 里创建（Flutter 的
    //        resource_context 只有 populate 回调时才是 current）；
    //     ② 引擎只在 Flutter **真的绘制了该 Texture 层**时才调 populate；
    //     ③ 而 Texture 只在 `_initialized == true` 时才挂进 widget 树
    //        （本函数原来直接 return LoadingIndicator）；
    //     ④ `_initialized` 要等 `_waitForPlayerReady` 拿到**有效时长**才置位，
    //        而时长必须有 loadfile + file-loaded ⇒ 永远等不到。
    //   ⇒ 双方互等 15 秒，直到 openTimeout 超时。
    //
    //   修法：mpv 后端下，只要 textureId 已到手，就**先把 Texture 挂进树**
    //   （加载指示器叠在上面）。于是 ② 立刻成立 → populate 被调 →
    //   render context 建好 → deferred 的 loadfile 补发 → 时长就绪 →
    //   `_initialized` 置位 → 正常显示。起播从 15 秒降到秒级。
    if (!_initialized && Platform.isLinux && _mpvTextureId != null) {
      return _buildEarlyTextureLayer();
    }
    // 🔴🔴🔴 2026-11-16：**后端已就绪但还没拿到有效时长**时，也要把视频层
    // 挂进 widget 树（加载指示器叠在上面），否则 VLC 会**死等 openTimeout**。
    //
    //   【根因：vlc_player 的 setMedia 在 controller 未 attach 时被静默丢弃】
    //     `VlcPlayerController._setMedia()` 的实现是：
    //       final viewId = _viewId;
    //       if (viewId == null) return;      ← **直接返回，什么都没做**
    //     `_viewId` 只有在 `VlcPlayer` widget **真正建进树**之后才有值。
    //     而本函数原来在 `!_initialized` 时直接 return LoadingIndicator
    //     ⇒ 视频层永远不进树 ⇒ `_viewId` 恒为 null ⇒ setMedia 被丢弃 ⇒
    //     **媒体压根没开始播** ⇒ 时长永远为 0 ⇒ `_waitForPlayerReady` 一直
    //     等到 openTimeout（默认 15 秒）才放弃 ⇒ `_initialized` 才置位 ⇒
    //     视频层这才进树 ⇒ 媒体这时才真正开始播 ⇒ **又**要等 libvlc 自己
    //     拉播放列表与首段（再十几秒）。
    //     ⇒ open → 出画面 ≈ **30 秒**（Linux mpv 早在 2026-10-27 就为同一个
    //     死锁做过「提前挂 Texture 层」的修复，Windows 的 VLC 侧漏了）。
    //
    //   【实测（Windows server 真机日志 2026-11-16）】
    //     23:44:36  VlcBackend open 成功（媒体被静默丢弃）
    //     23:45:06  首个 proxySegment request ← **30 秒后**播放器才开始取段
    //     23:45:07  视频尺寸=1920x1090（第一帧到达）
    //
    //   【修法】只要 `_backend != null` 就把视频层挂进树（`_initialized`
    //     只用来决定要不要叠加载指示器）。
    final showSpinner = !_initialized;
    // 🔴 桌面 mpv：原生只给零尺寸锚点，真正出画的是叠上去的 Texture。
    //    比例不在此层设 FittedBox——与 TV 页同一教训：写死 1920x1080 会
    //    造成「mpv 铺满拉伸一次 + FittedBox 再错一次」的双重变形，
    //    正确做法是裸 Texture 铺满，比例交给 mpv 的 keepaspect/panscan。
    //
    // 🔴🔴 2026-10-22：必须用 LayoutBuilder 把控件**物理像素**尺寸上报给壳。
    //    壳据此建 FBO（= 控件尺寸），mpv 才会在该范围内按 video-params
    //    做 letterbox；否则壳退回按视频尺寸建 FBO，与引擎回调互相重建
    //    → 黑屏（详见 _reportVideoViewSize 的注释）。
    return LayoutBuilder(
      builder: (context, constraints) {
        _reportVideoViewSize(constraints);
        return Container(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_mpvTextureId != null) _warmupTexture(_mpvTextureId!),
              _backend!.buildVideoWidget(),
              // 🔴🔴🔴 2026-11-16：时长未就绪时把加载指示器**叠在视频层之上**
              //   （视频层必须进树，否则 VLC 的 setMedia 会被静默丢弃）。
              if (showSpinner) const Center(child: TechLoadingIndicator()),
            ],
          ),
        );
      },
    );
  }

  Widget _buildError() {
    if (_error == null) return SizedBox.shrink();
    return Container(
      color: Colors.black54,
      padding: EdgeInsets.all(AppSpacing.md),
      child: Text(_error!, style: TextStyle(color: AppColors.error)),
    );
  }

  Widget _buildSwitchingOverlay() {
    if (!_switchingSource) return SizedBox.shrink();
    return Container(
      color: Colors.black54,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TechLoadingIndicator(),
            SizedBox(height: AppSpacing.md),
            Text('切换播放源中...', style: TextStyle(color: Color(0xFFF0F0F5))),
          ],
        ),
      ),
    );
  }

  /// 重置鼠标无操作定时器（仅 Windows 全屏时生效）。
  ///
  /// 每次鼠标移动都会触发本方法：取消旧的隐藏定时器，若光标已隐藏则先恢复
  /// 显示，再重新启动 [._kMouseHideDelay] 后的自动隐藏。非全屏时仅确保光标
  /// 可见并取消定时器，不启用自动隐藏。
  void _resetMouseTimer() {
    if (!DeviceUtils.isDesktop) return;
    _mouseInactivityTimer?.cancel();
    _mouseInactivityTimer = null;
    if (!isWindowsFullScreen) {
      // 非全屏不启用自动隐藏，并确保光标恢复可见。
      if (_isCursorHidden) {
        WindowsWindowUtils.setCursorVisible(true);
        _isCursorHidden = false;
      }
      return;
    }
    if (_isCursorHidden) {
      _showCursor();
    }
    _mouseInactivityTimer = Timer(_kMouseHideDelay, _hideCursor);
  }

  /// 隐藏鼠标光标（仅 Windows 全屏时生效）。
  void _hideCursor() {
    if (!DeviceUtils.isDesktop || !isWindowsFullScreen) return;
    if (!mounted || _isCursorHidden) return;
    WindowsWindowUtils.setCursorVisible(false);
    _isCursorHidden = true;
    debugPrint('PlayerScreen: 全屏鼠标无操作，已自动隐藏光标');
  }

  /// 显示鼠标光标。
  void _showCursor() {
    if (!DeviceUtils.isDesktop || !mounted) return;
    if (!_isCursorHidden) return;
    WindowsWindowUtils.setCursorVisible(true);
    _isCursorHidden = false;
  }

  @override
  void onWindowEnterFullScreen() {
    super.onWindowEnterFullScreen();
    // 进入全屏后启动鼠标无操作自动隐藏。
    _resetMouseTimer();
  }

  @override
  void onWindowLeaveFullScreen() {
    super.onWindowLeaveFullScreen();
    // 退出全屏后恢复光标显示并停用自动隐藏。
    _resetMouseTimer();
  }

  Widget _buildGestureOverlay() {
    if (DeviceUtils.isDesktop && _isMiniPlayer) {
      return _buildMiniCentralGestureOverlay();
    }
    return Positioned.fill(
      child: MouseRegion(
        // 鼠标移动时重置无操作定时器（Windows 全屏自动隐藏光标）。
        onHover: (_) => _resetMouseTimer(),
        onExit: (_) => _resetMouseTimer(),
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onScreenPointerDown,
          onPointerUp: _onScreenPointerUp,
        child: Container(color: Colors.transparent),
      ),
      ),
    );
  }

  /// 最近一次指针按下的时间，用于手动识别双击/单击。
  DateTime? _lastPointerDownAt;

  /// 最近一次指针按下的位置，用于手动识别双击/单击。
  Offset? _lastPointerDownPosition;

  /// 最近一次屏幕单击/双击的按下时间。
  DateTime? _screenPointerDownAt;

  /// 最近一次屏幕单击/双击的按下位置。
  Offset? _screenPointerDownPosition;

  /// 双击最大间隔（毫秒）。
  static const int _doubleTapMaxMillis = 300;

  /// 双击最大允许位移（逻辑像素）。
  static const double _doubleTapMaxDistance = 40;

  /// 屏幕单击最大允许位移（逻辑像素）。
  static const double _singleTapMaxDistance = 40;

  /// 屏幕单击最大允许时长（毫秒）。
  static const int _singleTapMaxMillis = 400;

  /// 小窗模式最近一次 pointer down 的时间，用于手动识别双击。
  DateTime? _miniLastPointerDownAt;

  /// 小窗模式最近一次 pointer down 的位置，用于手动识别双击。
  Offset? _miniLastPointerDownPosition;

  /// 小窗模式拖动起始位置。
  Offset? _miniDragStartPosition;

  /// 小窗模式是否已进入拖动状态。
  bool _miniIsDragging = false;

  /// 小窗模式拖动识别阈值（逻辑像素）。
  static const double _miniDragThreshold = 6.0;

  /// 处理屏幕按下：记录单击/双击所需信息，并手动识别双击切换全屏。
  ///
  /// 不使用 [GestureDetector.onDoubleTap]，避免其参与手势竞技场导致
  /// 控制栏按钮的单击产生延迟。
  void _onScreenPointerDown(PointerDownEvent event) {
    final now = DateTime.now();
    final lastAt = _lastPointerDownAt;
    final lastPos = _lastPointerDownPosition;
    _lastPointerDownAt = now;
    _lastPointerDownPosition = event.position;

    _screenPointerDownAt = now;
    _screenPointerDownPosition = event.position;

    if (lastAt == null || lastPos == null) return;

    if (now.difference(lastAt).inMilliseconds > _doubleTapMaxMillis) return;
    if ((event.position - lastPos).distance > _doubleTapMaxDistance) return;

    _onDoubleTapScreen();
  }

  /// 处理屏幕释放：识别为单击时显示/隐藏控制栏。
  ///
  /// 控制栏区域已在外层通过 [GestureDetector] 消费事件，
  /// 因此此处只会收到非控制栏区域的释放事件。
  void _onScreenPointerUp(PointerUpEvent event) {
    final downAt = _screenPointerDownAt;
    final downPos = _screenPointerDownPosition;
    _screenPointerDownAt = null;
    _screenPointerDownPosition = null;

    if (downAt == null || downPos == null) return;

    final elapsed = DateTime.now().difference(downAt).inMilliseconds;
    if (elapsed > _singleTapMaxMillis) return;
    if ((event.position - downPos).distance > _singleTapMaxDistance) return;

    _onTapScreen();
  }

  /// 全屏双击切换覆盖层。
  ///
  /// 普通/全屏模式下已合并到 [_buildGestureOverlay] 的 [Listener] 中，
  /// 避免多个透明 [Listener] 叠加导致 pointer up 事件分发异常。
  /// 小窗模式下不启用此覆盖层，改由 [_buildMiniCentralGestureOverlay]
  /// 统一处理单击/双击/拖动。
  Widget _buildDoubleTapOverlay() {
    return SizedBox.shrink();
  }

  /// 小窗模式的中间手势区：支持单击显示控制栏、双击切换全屏、拖动窗口。
  ///
  /// 四周留出 [edgeSize] 像素给调整大小热区，避免拖动与拉伸手势冲突。
  /// 使用 [Listener] 手动识别，避免 [GestureDetector] 参与手势竞技场
  /// 导致单击/拖动失效。
  Widget _buildMiniCentralGestureOverlay() {
    const edgeSize = 12.0;
    return Positioned(
      left: edgeSize,
      top: edgeSize,
      right: edgeSize,
      bottom: edgeSize,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _onMiniPointerDown,
        onPointerMove: _onMiniPointerMove,
        onPointerUp: _onMiniPointerUp,
        child: Container(color: Colors.transparent),
      ),
    );
  }

  /// 小窗模式 pointer down：记录单击/双击/拖动起始信息，并识别双击全屏。
  void _onMiniPointerDown(PointerDownEvent event) {
    final now = DateTime.now();
    final lastAt = _miniLastPointerDownAt;
    final lastPos = _miniLastPointerDownPosition;

    _miniLastPointerDownAt = now;
    _miniLastPointerDownPosition = event.position;
    _miniDragStartPosition = event.position;
    _miniIsDragging = false;

    if (lastAt == null || lastPos == null) return;
    if (now.difference(lastAt).inMilliseconds > _doubleTapMaxMillis) return;
    if ((event.position - lastPos).distance > _doubleTapMaxDistance) return;

    _onDoubleTapScreen();
  }

  /// 小窗模式 pointer move：移动超过阈值时进入拖动状态并拖动窗口。
  void _onMiniPointerMove(PointerMoveEvent event) {
    if (_miniDragStartPosition == null || _miniIsDragging) return;
    if ((event.position - _miniDragStartPosition!).distance <=
        _miniDragThreshold) {
      return;
    }

    _miniIsDragging = true;
    // 已经开始拖动，取消可能待确认的单击/双击。
    _miniLastPointerDownAt = null;
    _miniLastPointerDownPosition = null;
    debugPrint('Windows 小窗开始拖动');
    windowManager.startDragging();
  }

  /// 小窗模式 pointer up：未拖动时识别为单击，显示/隐藏控制栏。
  void _onMiniPointerUp(PointerUpEvent event) {
    if (_miniIsDragging) {
      _miniDragStartPosition = null;
      _miniIsDragging = false;
      return;
    }

    final downAt = _miniLastPointerDownAt;
    final downPos = _miniLastPointerDownPosition;
    _miniDragStartPosition = null;
    _miniIsDragging = false;

    if (downAt == null || downPos == null) return;

    final elapsed = DateTime.now().difference(downAt).inMilliseconds;
    if (elapsed > _singleTapMaxMillis) return;
    if ((event.position - downPos).distance > _singleTapMaxDistance) return;

    _onTapScreen();
  }

  /// 小窗模式下提供自定义窗口调整热区。
  ///
  /// 隐藏系统标题栏后，Windows 默认的拖拽边距可能无法命中，因此在窗口四周
  /// 放置 12px 热区，调用 window_manager.startResizing 实现自由拉伸。
  /// 使用 [Listener.onPointerDown] 立即触发，避免 [GestureDetector] 的拖拽识别
  /// 延迟导致 Windows 无法进入 resize 循环。
  /// 该热区位于 Stack 最顶层（除中间双击区外），确保控制栏显示时也能命中。
  Widget _buildResizeEdges() {
    if (!_isMiniPlayer) return SizedBox.shrink();
    const edgeSize = 12.0;
    Widget edge({
      required ResizeEdge resizeEdge,
      required MouseCursor cursor,
      double? left,
      double? top,
      double? right,
      double? bottom,
      double? width,
      double? height,
    }) {
      return Positioned(
        left: left,
        top: top,
        right: right,
        bottom: bottom,
        width: width,
        height: height,
        child: MouseRegion(
          cursor: cursor,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) {
              debugPrint('Windows 小窗调整热区触发: $resizeEdge');
              windowManager.startResizing(resizeEdge);
            },
            child: Container(color: Colors.transparent),
          ),
        ),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        edge(
          resizeEdge: ResizeEdge.top,
          cursor: SystemMouseCursors.resizeUp,
          top: 0,
          left: edgeSize,
          right: edgeSize,
          height: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.bottom,
          cursor: SystemMouseCursors.resizeDown,
          bottom: 0,
          left: edgeSize,
          right: edgeSize,
          height: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.left,
          cursor: SystemMouseCursors.resizeLeft,
          left: 0,
          top: edgeSize,
          bottom: edgeSize,
          width: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.right,
          cursor: SystemMouseCursors.resizeRight,
          right: 0,
          top: edgeSize,
          bottom: edgeSize,
          width: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.topLeft,
          cursor: SystemMouseCursors.resizeUpLeft,
          top: 0,
          left: 0,
          width: edgeSize,
          height: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.topRight,
          cursor: SystemMouseCursors.resizeUpRight,
          top: 0,
          right: 0,
          width: edgeSize,
          height: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.bottomLeft,
          cursor: SystemMouseCursors.resizeDownLeft,
          bottom: 0,
          left: 0,
          width: edgeSize,
          height: edgeSize,
        ),
        edge(
          resizeEdge: ResizeEdge.bottomRight,
          cursor: SystemMouseCursors.resizeDownRight,
          bottom: 0,
          right: 0,
          width: edgeSize,
          height: edgeSize,
        ),
      ],
    );
  }

  Widget _buildTopBar() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        // 消费掉顶部控制栏背景点击，避免触发下层屏幕单击事件。
      },
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xD90A0A0F), Colors.transparent],
          ),
        ),
        child: Stack(
          children: [
            Row(
              children: [
                // 返回按钮不参与键盘焦点遍历（鼠标左键点击、ESC、鼠标右键仍然可用）：
                // 它是「返回 / 退出播放」类控件，一旦被方向键遍历到并停在上面，
                // 回车就可能把它激活成“退出播放”；弹窗打开时它还会残留一道焦点
                // 高亮，让用户看到「弹窗外还有一个焦点」。
                ExcludeFocus(
                  child: IconButton(
                    onPressed: () async {
                      // 落盘诊断：若日志出现本行，说明「回车/确认」被焦点树
                      // 误激活到本返回按钮上（即退出播放）。修复后不应再出现。
                      AppLogger.log('WindowsPlayer', '顶栏返回按钮被激活：退出播放页');
                      if (isWindowsFullScreen) {
                        await toggleWindowsFullscreen();
                      } else {
                        Navigator.of(context).pop();
                      }
                    },
                    icon: Icon(
                      Icons.arrow_back,
                      color: Color(0xFFF0F0F5),
                    ),
                  ),
                ),
                SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _currentVideoDetail.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFF0F0F5),
                        ),
                      ),
                      Text(
                        _episodeTitle,
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 14,
                          color: Color(0xFF9CA3AF),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Positioned.fill(
              child: Center(
                child: Text(
                  _formatClock(_currentTime),
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 18,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFFF0F0F5),
                    shadows: [
                      Shadow(
                        color: Colors.black54,
                        blurRadius: 4,
                        offset: Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMiniPlayerControls() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        // 消费掉小窗控制栏背景点击，避免触发下层屏幕单击事件。
      },
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [
              Color(0xD90A0A0F).withValues(alpha: 0.9),
              Colors.transparent,
            ],
          ),
        ),
        child: SafeArea(
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              _buildMiniControlIconButton(
                onTap: _togglePlay,
                icon: _playing ? Icons.pause : Icons.play_arrow,
                tooltip: _playing ? '暂停' : '播放',
              ),
              _buildMiniControlIconButton(
                onTap: _nextEpisode,
                icon: Icons.skip_next,
                tooltip: '下一集',
              ),
              _buildMiniControlIconButton(
                onTap: _toggleMiniPlayer,
                icon: Icons.open_in_full,
                tooltip: '恢复窗口',
              ),
              _buildMiniControlIconButton(
                onTap: _toggleAlwaysOnTop,
                icon: _isAlwaysOnTop ? Icons.push_pin : Icons.push_pin_outlined,
                tooltip: _isAlwaysOnTop ? '取消置顶' : '窗口置顶',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMiniControlIconButton({
    required VoidCallback onTap,
    required IconData icon,
    required String tooltip,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: Container(
          padding: EdgeInsets.all(AppSpacing.sm),
          decoration: BoxDecoration(
            color: Color(0xFF1C1C2E).withValues(alpha: 0.8),
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          child: Icon(icon, color: Color(0xFFF0F0F5), size: 22),
        ),
      ),
    );
  }

  Widget _buildBottomControls() {
    if (_isMiniPlayer) {
      return _buildMiniPlayerControls();
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        // 消费掉底部控制栏背景点击，避免触发下层屏幕单击事件。
      },
      child: Container(
        padding: EdgeInsets.all(AppSpacing.lg),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Color(0xD90A0A0F), Colors.transparent],
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onTapUp: (details) {
                final box = context.findRenderObject() as RenderBox?;
                if (box == null) return;
                final width = box.size.width;
                final percent = details.localPosition.dx / width;
                _seekToPercent(percent.clamp(0.0, 1.0));
              },
              child: Container(
                height: 12,
                color: Colors.transparent,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      LinearProgressIndicator(
                        value: _duration.inMilliseconds > 0
                            ? _buffered.inMilliseconds /
                                  _duration.inMilliseconds
                            : 0.0,
                        backgroundColor: Color(0x14FFFFFF),
                        valueColor: AlwaysStoppedAnimation<Color>(
                          Colors.white24,
                        ),
                      ),
                      LinearProgressIndicator(
                        value: _duration.inMilliseconds > 0
                            ? _position.inMilliseconds /
                                  _duration.inMilliseconds
                            : 0.0,
                        backgroundColor: Colors.transparent,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          AppColors.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            SizedBox(height: AppSpacing.md),
            Wrap(
                alignment: WrapAlignment.start,
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                _buildControlIconButton(
                  onTap: _togglePlay,
                  icon: _playing ? Icons.pause : Icons.play_arrow,
                  tooltip: _playing ? '暂停' : '播放',
                  index: 0,
                  focused: _controlFocusVisible && _controlFocusIndex == 0,
                ),
                SizedBox(width: AppSpacing.sm),
                _buildControlIconButton(
                  onTap: _previousEpisode,
                  icon: Icons.skip_previous,
                  tooltip: '上一集',
                  index: 1,
                  focused: _controlFocusVisible && _controlFocusIndex == 1,
                ),
                SizedBox(width: AppSpacing.sm),
                _buildControlIconButton(
                  onTap: _nextEpisode,
                  icon: Icons.skip_next,
                  tooltip: '下一集',
                  index: 2,
                  focused: _controlFocusVisible && _controlFocusIndex == 2,
                ),
                SizedBox(width: AppSpacing.md),
                Text(
                  '${_formatDuration(_position)} / ${_formatDuration(_duration)}',
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 14,
                    color: Color(0xFFF0F0F5),
                  ),
                ),
                SizedBox(width: AppSpacing.md),
                if (DeviceUtils.isDesktop)
                  _buildControlTextButton(
                    onTap: toggleWindowsFullscreen,
                    icon: isWindowsFullScreen
                        ? Icons.fullscreen_exit
                        : Icons.fullscreen,
                    label: isWindowsFullScreen ? '退出全屏' : '全屏',
                    tooltip: isWindowsFullScreen ? '退出全屏' : '全屏',
                    index: 3,
                    focused: _controlFocusVisible && _controlFocusIndex == 3,
                  ),
                if (DeviceUtils.isDesktop) SizedBox(width: AppSpacing.md),
                if (DeviceUtils.isDesktop)
                  _buildControlTextButton(
                    onTap: _toggleMiniPlayer,
                    icon: _isMiniPlayer
                        ? Icons.picture_in_picture_alt
                        : Icons.picture_in_picture_alt_outlined,
                    label: _isMiniPlayer ? '恢复窗口' : '小窗播放',
                    tooltip: _isMiniPlayer ? '恢复窗口' : '小窗播放',
                    index: 4,
                    focused: _controlFocusVisible && _controlFocusIndex == 4,
                  ),
                if (DeviceUtils.isDesktop) SizedBox(width: AppSpacing.md),
                if (DeviceUtils.isDesktop)
                  _buildControlTextButton(
                    onTap: _toggleAlwaysOnTop,
                    icon: _isAlwaysOnTop
                        ? Icons.push_pin
                        : Icons.push_pin_outlined,
                    label: _isAlwaysOnTop ? '取消置顶' : '置顶',
                    tooltip: _isAlwaysOnTop ? '取消置顶' : '窗口置顶',
                    index: 5,
                    focused: _controlFocusVisible && _controlFocusIndex == 5,
                  ),
                if (DeviceUtils.isDesktop) SizedBox(width: AppSpacing.md),
                if (_currentVideoDetail.source.isNotEmpty &&
                    _currentVideoDetail.id.isNotEmpty)
                  _buildControlTextButton(
                    onTap: _showSkipConfigDialog,
                    icon: _skipConfigLoading ? null : Icons.skip_next,
                    label: '跳过',
                    tooltip: '跳过片头片尾',
                    foregroundColor:
                        _skipConfig != null && _skipConfig!.segments.isNotEmpty
                        ? AppColors.primary
                        : Color(0xFFF0F0F5),
                    backgroundColor:
                        _skipConfig != null && _skipConfig!.segments.isNotEmpty
                        ? AppColors.primaryTint
                        : Color(0xFF1C1C2E),
                    isLoading: _skipConfigLoading,
                    index: 6,
                    focused: _controlFocusVisible && _controlFocusIndex == 6,
                  ),
                SizedBox(width: AppSpacing.md),
                _buildControlTextButton(
                  onTap: _cycleVideoFit,
                  icon: Icons.aspect_ratio,
                  label: _videoFitLabel(_videoFit),
                  tooltip: '切换画面比例',
                  index: 7,
                  focused: _controlFocusVisible && _controlFocusIndex == 7,
                ),
                SizedBox(width: AppSpacing.md),
                _buildControlTextButton(
                  onTap: _showPlayerBackendSelectorDialog,
                  icon: Icons.settings_applications,
                  label: _playerBackendLabel(_currentPlayerBackend),
                  tooltip: '切换播放器',
                  index: 8,
                  focused: _controlFocusVisible && _controlFocusIndex == 8,
                ),
                SizedBox(width: AppSpacing.md),
                _buildControlTextButton(
                  onTap: _cyclePlaybackSpeed,
                  icon: Icons.speed,
                  label: _playbackSpeedLabel(_playbackSpeed),
                  tooltip: '切换倍速',
                  index: 9,
                  focused: _controlFocusVisible && _controlFocusIndex == 9,
                ),
                SizedBox(width: AppSpacing.md),
                if (_canSwitchSource)
                  _buildControlTextButton(
                    onTap: _showSourceSelectorDialog,
                    icon: Icons.swap_horiz,
                    label: '换源',
                    tooltip: '切换播放源',
                    index: 10,
                    focused: _controlFocusVisible && _controlFocusIndex == 10,
                  ),
                if (_canSwitchSource) SizedBox(width: AppSpacing.md),
                if (_currentVideoDetail.episodes.length > 1)
                  _buildControlTextButton(
                    onTap: _showEpisodeSelectorDialog,
                    icon: Icons.list,
                    label: '选集',
                    tooltip: '选集',
                    index: 11,
                    focused: _controlFocusVisible && _controlFocusIndex == 11,
                  ),
                if (_currentVideoDetail.episodes.length > 1)
                  SizedBox(width: AppSpacing.md),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 构建控制栏图标按钮。
  ///
  /// [index] 为该按钮在控制栏中的键盘焦点序号。鼠标悬停时同样聚焦到该序号，
  /// 实现“鼠标 / 键盘共用同一焦点”——单一高亮，不再出现鼠标焦点 + 键盘焦点两套。
  Widget _buildControlIconButton({
    required VoidCallback onTap,
    required IconData icon,
    required int index,
    String? tooltip,
    bool focused = false,
  }) {
    final child = IconButton(
      onPressed: onTap,
      icon: Icon(icon, color: Color(0xFFF0F0F5)),
      iconSize: 28,
      tooltip: tooltip,
      padding: EdgeInsets.all(AppSpacing.sm),
      constraints: BoxConstraints(),
      hoverColor: Colors.transparent,
      focusColor: Colors.transparent,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
    );
    // descendantsAreFocusable:false —— 禁止内部 IconButton 抢占真实焦点，
    // 杜绝原生 Material 焦点环与下方键盘焦点高亮并存（两重视觉焦点）。
    // 鼠标悬停由 onHover 统一设置 _controlFocusIndex，使鼠标与键盘共用同一焦点。
    return Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      child: MouseRegion(
        onEnter: (_) => _setControlFocus(index),
        onHover: (_) => _setControlFocus(index),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: focused ? AppColors.primary : Colors.transparent,
              width: 2,
            ),
          ),
          child: child,
        ),
      ),
    );
  }

  /// 构建控制栏文字图标按钮。
  Widget _buildControlTextButton({
    required VoidCallback onTap,
    required IconData? icon,
    required String label,
    required String tooltip,
    required int index,
    Color? foregroundColor,
    Color? backgroundColor,
    bool isLoading = false,
    bool focused = false,
  }) {
    final color = foregroundColor ?? Color(0xFFF0F0F5);
    final bgColor = backgroundColor ?? Color(0xFF1C1C2E);
    final tooltipWidget = Tooltip(
      message: tooltip,
      child: TextButton.icon(
        onPressed: isLoading ? null : onTap,
        icon: isLoading
            ? SizedBox(
                width: 16,
                height: 16,
                child: TechLoadingIndicator(
                  size: 16,
                  strokeWidth: 2,
                ),
              )
            : Icon(icon, color: color, size: 18),
        label: Text(
          label,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 13,
            color: color,
          ),
        ),
        style: TextButton.styleFrom(
          backgroundColor: bgColor,
          padding: EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.xs,
          ),
          overlayColor: Colors.transparent,
          splashFactory: NoSplash.splashFactory,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
            side: BorderSide(
              color: focused ? AppColors.primary : Color(0x14FFFFFF),
              width: focused ? 2 : 1,
            ),
          ),
        ),
      ),
    );
    // descendantsAreFocusable:false —— 禁止内部 TextButton 抢占真实焦点，
    // 单一焦点高亮；鼠标悬停由 onHover 设置 _controlFocusIndex，与键盘共用同一焦点。
    return Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      child: MouseRegion(
        onEnter: (_) => _setControlFocus(index),
        onHover: (_) => _setControlFocus(index),
        child: tooltipWidget,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 关键修复：把「回车 / 小键盘回车 / ESC」从 Flutter 默认的
    // ActivateIntent / DismissIntent 中摘出来，改绑为本页自己的 Intent。
    //
    // 原因：Flutter 默认把回车映射成 ActivateIntent，作用是「激活当前拥有焦点的
    // 那个按钮」。用户只要用鼠标点过顶栏返回按钮 / 其它按钮，焦点就会停在该按钮
    // 上；此后按回车会同时（1）走本页的确认逻辑、（2）又被焦点树激活该按钮——
    // 后者正是「回车生效的同时又退出播放」的根因（日志实证：`[回车确认] index=7`
    // 之后紧跟 `PopScope 被触发 didPop=true`，播放页被 pop）。
    //
    // 覆盖之后，焦点树里不再会因回车产生 ActivateIntent，任何按钮都不会被回车
    // 误激活。弹窗是独立路由、不继承本页的 Shortcuts，弹窗内回车不受影响。
    return Shortcuts(
      shortcuts: _playerKeyShortcuts,
      child: Actions(
        actions: _playerKeyActions,
        child: PopScope(
      // 全屏或控制栏显示时禁止直接 pop：
      // - 全屏时先退出全屏；
      // - 控制栏显示时先隐藏控制栏；
      // - 两者都满足时优先退出全屏。
      // 全屏切换过程中禁止 pop，避免销毁与窗口操作并发导致卡死。
      canPop: !isWindowsFullScreen && !_controlsVisible && !isTogglingWindowsFullscreen,
      onPopInvokedWithResult: (didPop, result) {
        // 用 AppLogger（写文件、不节流）记录，而不是 debugPrint：debugPrint 在高频
        // 日志下会被节流丢弃，此前正是它让“谁触发了返回”始终查不出来。
        AppLogger.log(
          'WindowsPlayer',
          'PopScope 被触发 didPop=$didPop 全屏=$isWindowsFullScreen '
              '控制栏=$_controlsVisible 切换中=$isTogglingWindowsFullscreen',
        );
        if (didPop) return;
        if (isWindowsFullScreen) {
          toggleWindowsFullscreen();
        } else if (_controlsVisible) {
          _hideControls();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 最底层：纯黑背景，确保黑边区域由 Flutter 绘制，
            // 避免 PlatformView 在隐藏控制栏后仍残留影像。
            Positioned.fill(child: ColoredBox(color: Colors.black)),
            // 视频层：只覆盖实际画面区域，黑边留给我 Flutter 背景。
            // IgnorePointer 避免 PlatformView 拦截触摸事件，确保手势层能正常工作。
            // RepaintBoundary：把视频（PlatformView）单独分层。控制栏、弹窗等
            // 上层 UI 做焦点动画时只重绘自己那一层，不必连带重绘视频层，
            // 避免「弹窗内移动焦点、背景视频一卡一卡」。
            Positioned.fill(
              child: RepaintBoundary(
                child: IgnorePointer(child: _buildVideo()),
              ),
            ),
            // 错误提示
            Center(child: _buildError()),
            // 切换源遮罩
            Positioned.fill(child: _buildSwitchingOverlay()),
            // 鼠标/触摸手势层：Windows 桌面端保留点击、拖动窗口。
            _buildGestureOverlay(),
            // 顶层双击覆盖层：全屏/小窗/普通模式下双击均切换全屏状态。
            _buildDoubleTapOverlay(),
            // 快进/快退手势标识浮层（居中显示）。
            _buildGestureIndicator(),
            // 控制栏覆盖层：提到双击/手势层之上，确保控制栏按钮优先响应鼠标点击。
            // 点击控制栏背景区域仍会通过下层的 gesture overlay 隐藏控制栏。
            Visibility(
              visible: _controlsVisible,
              maintainState: false,
              maintainAnimation: false,
              maintainSize: false,
              maintainInteractivity: false,
              child: Positioned.fill(
                child: Stack(
                  children: [
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: _buildTopBar(),
                    ),
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      child: _buildBottomControls(),
                    ),
                  ],
                ),
              ),
            ),
            // 小窗模式下的自定义窗口调整热区，位于控制栏之上，
            // 确保边缘拖拽事件优先被热区接收；中间区域不影响控制栏按钮。
            if (_isMiniPlayer) Positioned.fill(child: _buildResizeEdges()),
          ],
        ),
      ),
        ),
      ),
    );
  }
}

/// 播放页「确认键」Intent（回车 / 小键盘回车）。
///
/// 存在的唯一目的：把回车从 Flutter 默认的 `ActivateIntent` 上摘下来，
/// 使其不会去激活「当前拥有焦点的按钮」（顶栏返回、退出播放等）。
class _PlayerConfirmIntent extends Intent {
  const _PlayerConfirmIntent();
}

/// 播放页「返回键」Intent（ESC）。同理摘掉默认 `DismissIntent`。
class _PlayerBackIntent extends Intent {
  const _PlayerBackIntent();
}
