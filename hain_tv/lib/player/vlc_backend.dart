import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:vlc_player/vlc_player.dart';

import '../services/ad_filter_service.dart';
import '../services/local_m3u8_proxy.dart';
import '../services/user_data_service.dart';
import '../utils/windows_logger.dart';
import 'buffer_profile_config.dart';
import 'video_player_backend.dart';
import 'video_player_backend_impl.dart' show stripInternalRequestHeaders;

const _defaultUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36'
    ' (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36';

/// 直播固定使用的 libvlc 缓存毫秒数（不读用户「缓冲模式」档位）。
///
/// 直播不需要点播那套缓冲策略：缓存越大起播/换台越慢。这里取 libvlc 的最小
/// 合理值 1000ms（其自身默认值），既能吸收轻微网络抖动又不拖慢起播。
const _kLiveCachingMs = 1000;

/// 🔴🔴 2026-11-14：走本地代理时固定使用的 libvlc 缓冲档位（ms）。
///
/// 【为什么固定，而不用用户的「缓冲模式」档位】
///   · 用户档位默认 1500ms（标准）/ 3000（增强）/ 6000（强力）。
///   · 走本地代理后分片由代理并发预取并缓存 ⇒ 播放器请求命中本地（毫秒级），
///     此时加深缓冲**不会**拖慢起播，却能让 libvlc 真正维持住缓冲。
///
///   直连（不走代理）时**不用**这个值：那里瓶颈是 CDN 单连接带宽，
///   缓冲越大起播越慢（历史实测 8000ms ⇒ 起播 19 秒）。
///
/// 🔴🔴🔴 2026-11-16：**3000ms → 1000ms**（VLC 起播慢修复）。
///
///   【为什么 3000ms 是起播慢的直接原因】
///     libvlc 的 `--network-caching` 语义是「**起播前必须缓冲到的媒体时长**」，
///     不是「维持多深的缓冲」。也就是说缓冲档位直接等于**起播硬延迟**：
///     走本地代理时数据早就在本地，3000ms 档位却硬性要求 VLC 先攒满
///     3 秒媒体才肯出画面 —— 这 3 秒是**纯等待**（白等）。
///
///   【实测代价（Windows 真机日志 2026-11-16）】
///     20:57:58 open（network-caching=3000ms）
///     20:58:13 首个 proxySegment request ← **open 后 15 秒**才拿到第一段
///     其中至少 3 秒是这档缓冲自己加的。
///
///   【为什么取 1000ms 而不是更小】
///     1000ms 正是 libvlc 自己的默认档位（`network-caching` 默认 1000），
///     且仍大于「一个分片」的到达间隔所需的最小缓冲；再小会让 libvlc 在
///     分片边界频繁回到等待态（缓冲条抖动、画面顿挫），得不偿失。
const _kProxyCachingMs = 1000;


Map<String, String> _refererFor(String url) {
  try {
    final uri = Uri.parse(url);
    if (uri.scheme.startsWith('http')) {
      final referer = '${uri.scheme}://${uri.host}/';
      return {'Referer': referer, 'Origin': '${uri.scheme}://${uri.host}'};
    }
  } catch (_) {
    // 忽略无效 URL
  }
  return {};
}

bool _isLocalProxyUrl(String url) {
  try {
    final uri = Uri.parse(url);
    return uri.scheme.startsWith('http') &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost');
  } catch (_) {
    return false;
  }
}

/// 基于 vlc_player 的 VLC 播放器后端（仅 Windows 可用）。
class VlcBackend implements VideoPlayerBackend {
  VlcPlayerController? _controller;
  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _bufferedController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _completedController = StreamController<void>.broadcast();
  VoidCallback? _valueListener;
  bool _completedReported = false;

  /// 🔴 2026-11-21：画面比例的通知器。
  ///
  /// 【为什么需要它】旧实现里 `fit` setter 只改了字段，而 `buildVideoWidget()`
  /// 的结果由**父组件**决定何时重建 ⇒ 切换比例后画面不会立刻变（要等下一次
  /// 父级 setState）。改用 [ValueNotifier] 后，比例变化由 [ValueListenableBuilder]
  /// 自行重建，比例切换**立即生效**。
  final ValueNotifier<BoxFit> _fitNotifier = ValueNotifier<BoxFit>(BoxFit.contain);
  BoxFit _fit = BoxFit.contain;

  /// 🔴 2026-11-21：本次播放是否走本地代理（缓存条右端从代理取，见
  /// [_onProxyDeliveredEnd]）。
  bool _viaLocalProxy = false;

  /// 🔴 2026-11-21：最近一次已知总时长（ms）—— 用于与代理的名义轴总时长
  /// 做**轴一致性校验**（见 [_onProxyDeliveredEnd]）。
  int? _lastKnownDurationMs;

  /// 🔴 2026-11-21：代理「缓冲右端变更」的订阅（缓存条数据源）。
  StreamSubscription<int>? _deliveredEndSubscription;

  /// 🔴 2026-11-21：起播打点 —— 记录 open 时刻，用于计算「open → 首帧」。
  DateTime? _openedAt;

  /// 🔴 2026-11-21：是否已上报过首帧（避免重复打点）。
  bool _firstFrameReported = false;

  /// 🔴🔴🔴 2026-11-21：**视频尺寸**最近一次上报值（用于去重 + 黑边诊断）。
  Size? _lastLoggedVideoSize;


  /// VLC 仅 Windows 可用（走原生子窗口），不依赖 PlatformView 创建时序。
  @override
  bool get requiresEagerMount => false;

  /// 🔍 调试浮层的播放参数：MPV 侧走 `getProperties` 批量属性，
  ///   此处**不重复提供**（浮层采样时按后端类型分流）。
  @override
  Map<String, String>? get debugPlaybackInfo => null;

  @override
  BoxFit get fit => _fit;

  @override
  void set onUnrecoverableStall(VoidCallback? cb) {
    // VLC 后端不触发续播卡死回退（其无 fvp 续播竞态），空实现满足接口契约。
  }

  @override
  set fit(BoxFit value) {
    if (_fit != value) {
      debugPrint('[VlcBackend] fit 变更: ${_fit.name} → ${value.name}');
    }
    _fit = value;
    // 🔴 通知持有 VlcPlayer 部件的 ValueListenableBuilder 立即重建。
    _fitNotifier.value = value;
  }

  /// 将 [BoxFit] 映射到 vlc_player 的 [VlcVideoFit]。
  VlcVideoFit _mapFit(BoxFit fit) {
    switch (fit) {
      case BoxFit.fill:
        return VlcVideoFit.fill;
      case BoxFit.cover:
        return VlcVideoFit.cover;
      case BoxFit.none:
        return VlcVideoFit.none;
      case BoxFit.contain:
      default:
        return VlcVideoFit.contain;
    }
  }

  @override
  Widget buildVideoWidget() {
    final controller = _controller;
    if (controller == null) return const SizedBox.shrink();
    // 🔴 2026-11-21：用 ValueListenableBuilder 包住，比例变化立即重建。
    return ValueListenableBuilder<BoxFit>(
      valueListenable: _fitNotifier,
      builder: (context, fit, _) => VlcPlayer(
        controller: controller,
        fit: _mapFit(fit),
        backgroundColor: Colors.black,
      ),
    );
  }

  @override
  Future<void> open(
    String url, {
    Duration? startAt,
    Map<String, String>? headers,
    bool proxyMode = false,
    BufferProfileConfig? bufferConfig,
    bool isLive = false,
    VideoFormat? formatHint,
    bool preferTextureView = false,
  }) async {
    _completedReported = false;

    debugPrint('VlcBackend open: $url isLive=$isLive');
    WindowsLogger.log('VlcBackend', 'open url=$url proxyMode=$proxyMode isLive=$isLive');

    // 点播：保持原逻辑（去广告/全局代理），不受本地代理总开关影响（点播本次未改动）。
    // 直播：仅在「本地代理」开关打开时，才把直播 M3U8 经本地代理转发，
    // 用于排查/兼容个别直播源（如神盾TV）。
    final lowerUrl = url.toLowerCase();
    String finalUrl = url;
    final proxyUrl = await UserDataService.getM3u8ProxyUrl();
    final adFilterEnabled = await AdFilterService.isEnabled();
    final localProxyEnabled = await UserDataService.getLocalProxyEnabled();
    final isLocalProxy = _isLocalProxyUrl(url);
    final isM3u8 = lowerUrl.contains('.m3u8') || lowerUrl.contains('/hls/');
    final vodNeedsProxy = !isLocalProxy &&
        (proxyMode || (adFilterEnabled && proxyUrl.isNotEmpty && isM3u8));
    final liveNeedsProxy = isLive &&
        !isLocalProxy &&
        localProxyEnabled &&
        proxyUrl.isNotEmpty &&
        isM3u8;
    final needsProxy = vodNeedsProxy || liveNeedsProxy;
    if (needsProxy) {
      finalUrl = '$proxyUrl${Uri.encodeComponent(url)}';
      debugPrint('VlcBackend 使用全局代理: $finalUrl');
      WindowsLogger.log('VlcBackend', '全局代理: $finalUrl');
    }

    // vlc_player 通过 httpHeaders 传递请求头，补齐与 FVP 一致的默认值。
    final httpHeaders = <String, String>{
      'User-Agent': _defaultUserAgent,
      'Accept': '*/*',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      // 🔴 2026-11-14：Referer/Origin 必须按**原始源地址**推导，
      //   不能按最终地址。
      //   走本地代理时 finalUrl 是 `http://127.0.0.1:<port>/playlist.m3u8`，
      //   按它推导会得到 `Referer: http://127.0.0.1/` —— 源站看到的是
      //   本机代理地址而不是真实站点，部分源会因此拒绝播放。
      //   故这里用传入的原始 url（代理前的地址）推导。
      ..._refererFor(url),
      ...?stripInternalRequestHeaders(headers),
    };

    // 点播/回放才跟随「点播设置 → 缓冲模式」（与 fvp / ExoPlayer 同一套档位）：
    // 标准 3s / 增强 8s / 强力 15s。
    // 直播不应用任何缓冲档位（全平台一致），固定用 libvlc 的最小合理值，
    // 保证起播/换台速度不受用户把点播缓冲调大影响。
    final effectiveConfig =
        isLive ? null : (bufferConfig ?? await BufferProfileConfig.current());
    // 🔴🔴 2026-11-14：**走本地代理时**用 3000ms 缓冲档位。
    //
    //   libvlc 的 `--network-caching` 是「起播前必须缓冲到的媒体时长」，
    //   同时也是它维持的缓冲深度。1500ms 时：
    //   · 该源分片约 1.7~3.3 秒 ⇒ 缓冲里只装得下 1 段 ⇒ 缓冲条几乎不动；
    //   · 播放器每要一段就发一次请求，代理每次都要回源（2~5 秒）⇒ 反复断流。
    //
    //   走本地代理后分片由代理**并发预取**并缓存 ⇒ 播放器请求基本命中本地
    //   （毫秒级），此时把缓冲深度放到 3000ms 不会拖慢起播（数据已在本地），
    //   却能让 libvlc 真正维持住一段可见的缓冲 ⇒ 缓冲条不再恒为 0。
    //
    //   直连（不走代理）时维持用户档位不变：那里的瓶颈是 CDN 单连接带宽，
    //   加大缓冲只会让起播更慢（历史实测 8000ms ⇒ 起播 19 秒）。
    final viaLocalProxy = _isLocalProxyUrl(finalUrl);
    // 🔴 2026-11-21：记住「本次是否走本地代理」⇒ 缓存条右端从代理取。
    _viaLocalProxy = viaLocalProxy;
    final caching = isLive
        ? _kLiveCachingMs
        : (viaLocalProxy
            ? _kProxyCachingMs
            : effectiveConfig!.vlcCachingMs);
    final networkCaching = caching;
    final fileCaching = caching;
    WindowsLogger.log(
      'VlcBackend',
      '缓存配置已下发: network-caching=${networkCaching}ms '
          'file-caching=${fileCaching}ms'
          '${isLive ? ' [直播，不应用缓冲档位]' : ' [点播/回放]'}'
          '${viaLocalProxy ? ' [走本地代理，固定 1000ms 缓冲深度]' : ''}',
    );

    final mediaOptions = [
      ':network-caching=$networkCaching',
      ':file-caching=$fileCaching',
    ];

    final vlcOptions = <String>[
      '--network-caching=$networkCaching',
      '--file-caching=$fileCaching',
      '--http-user-agent=${httpHeaders['User-Agent']}',
      if (httpHeaders.containsKey('Referer'))
        '--http-referrer=${httpHeaders['Referer']}',
      // 🔴🔴🔴 2026-11-16：**修复「VLC 播放左右各一条黑边、画面没占满窗口」**。
      //
      //   【根因】libvlc 在 **Windows / macOS 上 `--monitor-par` 的默认值是
      //   `4:3`**（VLC 几十年的经典默认；Linux 上才是「跟随内容」）。
      //   它表示「假设显示器是 4:3」，于是 libvlc 把 16:9 的片源**按 4:3 的
      //   显示区**输出 ⇒ 画面左右各留一条黑边、内容没有铺满窗口。
      //   mpv 没有这个默认（`keepaspect=yes,panscan=0` 由本工程显式下发），
      //   所以**只有 VLC 会出现**——与用户实测完全吻合。
      //
      //   【修法】`--monitor-par=auto` = 跟随片源自身的像素比例。
      //   这只影响「显示器像素比」这一层，与 `keepaspect`/裁剪无关，
      //   不会破坏用户手动切换的画面比例（contain/cover/fill）。
      '--monitor-par=auto',
    ];

    // 🔴🔴 2026-11-14：**落点预载（详情预载）**。
    //
    //   【为什么 VLC 需要、mpv 早就有】
    //     mpv（安卓 + 桌面）在 open 前后都会调
    //     `LocalM3u8Proxy.currentInstance?.primePrefetchAt(position)`，
    //     把「落点段 + 落点窗口 12 段 + 头部 4 段」**并发**预热好，
    //     播放器首次请求直接命中本地字节（毫秒级）。
    //     而 `vlc_backend.dart` 里**从来没有**这个调用 ⇒
    //     VLC 的落点段永远靠回源现下（该 CDN 单连接 164~240 KB/s
    //     ⇒ 一段 400KB 要 2~3 秒）⇒ 起播慢且播放中反复断流。
    //
    //   【实测证据（Windows 真机日志 2026-11-14，VLC 后端，续播 750 秒处）】
    //     20:39:22 [VlcBackend] open url=http://127.0.0.1:6655/playlist.m3u8
    //     20:39:32 proxySegment request: .../YjBimTGI.ts   ← 头部段
    //     20:39:34 proxySegment request: .../2GMrA3Vn.ts   ← 真正的落点段
    //     （全程**没有一条 `Prime:` 日志** ⇒ 落点预热从未发生）
    //
    //   注：此刻代理的分片表可能还没收集好（master 展开尚未完成），
    //   `primePrefetchAt` 会把落点**挂起**，等分片表就绪后自动补做
    //   （见 `primePrefetchAt` 里 `_pendingPrefetchTargetMs` 的处理）。
    if (viaLocalProxy) {
      LocalM3u8Proxy.currentInstance
          ?.primePrefetchAt(startAt ?? Duration.zero);
    }

    try {
      // 🔴🔴 桌面端换源：**原地换源**，不销毁重建 controller。
      //
      //   重建的代价（Windows server 实测）：
      //   ① libvlc 线程退出阻塞 UI 线程 → **「软件未响应」卡死**；
      //   ② VlcPlayer 的 PlatformView 绑定了 controller 对象，controller 换了
      //      就必须重建 PlatformView → 中间黑帧 → **闪屏**。
      //
      //   原地换源用 setMedia 换 media：请求头（httpHeaders）与
      //   mediaOptions（缓存）都能随 media 一起下发，只有**构造期**的
      //   vlcOptions（--network-caching 等档位）无法中途更改 —— 点播档位在
      //   一次播放期间本就不变，可接受。
      //   失败（controller 尚未 attach / 已被释放）时回退到重建路径。
      final existing = _controller;
      if (existing != null) {
        try {
          final source = VlcMediaSource(
            uri: Uri.parse(finalUrl),
            httpHeaders: httpHeaders,
            mediaOptions: mediaOptions,
            startPosition: startAt ?? Duration.zero,
          );
          await existing.setMedia(source, autoPlay: true);
          WindowsLogger.log('VlcBackend', '原地换源成功（不重建 controller/PlatformView）');
          return;
        } catch (e) {
          WindowsLogger.log('VlcBackend', '原地换源失败，回退重建: $e');
          await dispose();
        }
      } else {
        await dispose();
      }

      final controller = VlcPlayerController(
        options: vlcOptions,
      );
      _controller = controller;

      // 🔴 2026-11-21：订阅代理的「缓冲右端变更」推送（缓存条数据源）。
      //   事件驱动 ⇒ 播放热路径（原生位置回调）零额外开销。
      if (_viaLocalProxy) {
        final proxy = LocalM3u8Proxy.currentInstance;
        if (proxy != null) {
          await _deliveredEndSubscription?.cancel();
          _deliveredEndSubscription =
              proxy.deliveredEndStream.listen(_onProxyDeliveredEnd);
        }
      }

      _openedAt = DateTime.now();
      _firstFrameReported = false;

      _valueListener = () {
        final value = controller.value;
        _positionController.add(value.position);
        _durationController.add(value.duration);
        if (value.duration > Duration.zero) {
          _lastKnownDurationMs = value.duration.inMilliseconds;
        }
        _lastKnownPositionMs = value.position.inMilliseconds;
        _checkSeekLatency(value.position.inMilliseconds);

        // 🔴 2026-11-21：代理可能晚于 VLC open 启动（起播极快时代理还没建好）
        //   ⇒ 在首次位置回调时补订阅一次（只补一次，之后交给 dispose 取消）。
        if (_viaLocalProxy && _deliveredEndSubscription == null) {
          final proxy = LocalM3u8Proxy.currentInstance;
          if (proxy != null) {
            _deliveredEndSubscription =
                proxy.deliveredEndStream.listen(_onProxyDeliveredEnd);
          }
        }
        // 🔴🔴🔴 2026-11-21：**缓存条右端**（修复「VLC 没有缓存条」）。
        //
        //   【旧实现的错在哪】
        //   旧代码用 `bufferingProgress`（libvlc 的**本次缓冲动作百分比**，
        //   0~100，且只在缓冲瞬间有值，其余时间为 null）乘以 duration 当成
        //   「缓冲到的位置」⇒ 绝大多数时候取到 null ⇒ 回落到 `value.position`
        //   ⇒ 缓冲条与播放条**完全重合** ⇒ 视觉上「没有缓存条」。
        //   （mpv 侧有 `demuxer-cache-end` 这类真实的缓冲右端，所以 mpv 有。）
        //
        //   【现在的口径：事件驱动，不在热路径上查询】
        //   libvlc 没有缓冲右端 API ⇒ 由**本地代理**统计「已就绪的最大分片
        //   下标」换算成时间轴右端（与 mpv 的 demuxer-cache-end 同义），
        //   并在**右端变化时主动推送**给本后端（见 [_onProxyDeliveredEnd]）。
        //
        //   ⚠️ 关键：**value 回调（原生 → Dart 的位置回调，Windows 上约
        //   200ms 一跳）不在这里查代理**。此前版本每次回调都去读代理状态 +
        //   做轴一致性校验，把查询放进了播放热路径——起播阶段回调最密集，
        //   风险最高。现在改为事件驱动 ⇒ 播放热路径零额外开销。
        //
        //   ⚠️ 直连源（不走代理）没有缓冲右端数据 ⇒ 回落 `value.position`，
        //   与旧行为一致。
        //
        // 🔴🔴🔴 2026-11-21 **第三次修正（缓冲条闪烁）**：
        //   **这里绝对不能**再写 `_bufferedController.add(value.position)`。
        //   原因（用户真机反馈：「VLC 的缓冲条一闪一闪的，一会消失一会显示」）：
        //   value 回调约 200ms 一跳，每次都把「缓冲右端」重置成「当前播放位置」
        //   ⇒ 缓存条被压回播放条（视觉上消失）；而代理的右端推送是低频的
        //   （分片就绪才推）⇒ 两次推送之间缓存条又突然长出来 ⇒ **闪烁**。
        //
        //   正确做法：**只在代理推来新的右端时**才发 buffered 事件
        //   （见 [_onProxyDeliveredEnd]），value 回调**不再触碰** buffered。
        //   直连源（不走代理）没有缓冲右端 ⇒ 此时才回落到 position。
        if (!_viaLocalProxy) {
          _bufferedController.add(value.position);
        }
        _playingController.add(value.isPlaying);

        // 🔴 2026-11-21：**起播打点**（open → 首个有效位置回调）。
        //   用于量化「起播慢 / 起播期假死」，下次真机日志可直接读出耗时。
        if (!_firstFrameReported &&
            value.position > Duration.zero &&
            _openedAt != null) {
          _firstFrameReported = true;
          final ms = DateTime.now().difference(_openedAt!).inMilliseconds;
          WindowsLogger.log('VlcBackend', '首帧位置回报耗时=${ms}ms');
        }

        // 🔴🔴🔴 2026-11-16：**上报视频尺寸与宽高比**（黑边问题的诊断依据）。
        //
        //   【为什么必须看它】libvlc 上报的 videoSize 是**显示尺寸**
        //   （已按「显示器像素比 monitor-par」修正过）。Windows 上 libvlc 的
        //   `monitor-par` 默认是 **4:3** ⇒ 16:9 的片源会被放进一个 4:3 的
        //   显示区 ⇒ 画面左右各留一条黑边、内容没有铺满窗口。
        //   （mpv 没有这个默认，所以只有 VLC 会出现。）
        //
        //   这里把尺寸与宽高比打出来：若宽高比明显不是片源比例（例如 1.333），
        //   就是 monitor-par 造成的；修好后应回到片源自身的比例。
        final vSize = value.videoSize;
        if (vSize != null && vSize != _lastLoggedVideoSize) {
          _lastLoggedVideoSize = vSize;
          final ratio = vSize.height > 0 ? vSize.width / vSize.height : 0.0;
          WindowsLogger.log(
            'VlcBackend',
            '视频尺寸=${vSize.width.toInt()}x${vSize.height.toInt()} '
            '宽高比=${ratio.toStringAsFixed(3)}',
          );
        }

        // VLC 没有原生完成回调，通过位置到达片尾且停止播放来模拟完成事件。
        if (!_completedReported &&
            value.duration > const Duration(seconds: 10) &&
            !value.isPlaying &&
            value.position > Duration.zero &&
            value.duration - value.position <= const Duration(seconds: 1)) {
          _completedReported = true;
          debugPrint('VlcBackend 播放完成');
          _completedController.add(null);
        }
      };
      controller.addListener(_valueListener!);

      final source = VlcMediaSource(
        uri: Uri.parse(finalUrl),
        httpHeaders: httpHeaders,
        mediaOptions: mediaOptions,
        startPosition: startAt ?? Duration.zero,
      );
      await controller.setMedia(source, autoPlay: true);
      WindowsLogger.log('VlcBackend', 'open 成功: $finalUrl');
    } catch (e, stack) {
      debugPrint('VlcBackend open error: $e');
      debugPrint('$stack');
      WindowsLogger.log('VlcBackend', 'open 失败: $e');
      WindowsLogger.log('VlcBackend', 'stack: $stack');
      rethrow;
    }
  }

  /// 安全调用 VLC controller 方法。
  ///
  /// open() 后立即调用 play/pause 时，VlcPlayer widget 可能尚未 attach，
  /// controller 会抛出 StateError('The controller is not attached to a VlcPlayer.')。
  /// 该状态是 transient 的：setMedia(autoPlay: true) 已让底层 VLC 开始工作，
  /// 等 widget attach 后画面会自动同步，因此忽略该错误，避免上层把正常播放误判为失败。
  Future<void> _safeVlcCall(Future<void> Function(VlcPlayerController c) call) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await call(controller);
    } on StateError catch (e) {
      if (e.message.contains('not attached to a VlcPlayer')) {
        WindowsLogger.log('VlcBackend', '忽略 controller 未 attach 的 transient 调用');
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> play() async {
    await _safeVlcCall((c) => c.play());
    _playingController.add(true);
  }

  @override
  Future<void> pause() async {
    await _safeVlcCall((c) => c.pause());
    _playingController.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    // 🔴🔴 2026-11-14：seek **之前**把预热窗口推到新落点。
    //   与 mpv（mpv_backend.dart 的 seek）同一机制：seek 落点的分片此刻还躺在
    //   CDN 上，不预热就得干等一个 RTT（该 CDN 单连接 164~240 KB/s
    //   ⇒ 一段 400KB 要 2~3 秒）。
    //   VLC 此前完全没有这一步 ⇒ 每次快进/快退都要等 2~3 秒才生效。
    try {
      LocalM3u8Proxy.currentInstance?.primePrefetchAt(position);
    } catch (e) {
      debugPrint('VlcBackend: seek 预热失败（不影响播放）: $e');
    }
    // 🔴🔴🔴 2026-11-21：**seek 响应耗时打点**（与 mpv 后端同口径，便于对比）。
    _pendingSeekTargetMs = position.inMilliseconds;
    _pendingSeekAt = DateTime.now();
    WindowsLogger.log('VlcBackend',
        'seek 请求 target=${position.inMilliseconds}ms');
    await _safeVlcCall((c) => c.seekTo(position));
    _positionController.add(position);
  }

  @override
  Future<void> setSpeed(double speed) async {
    await _safeVlcCall((c) => c.setPlaybackSpeed(speed));
  }

  @override
  Future<void> setVolume(double volume) async {
    // VLC 音量范围 0..200，100 为正常音量。
    await _safeVlcCall((c) => c.setVolume((volume * 100).round().clamp(0, 200)));
  }

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration> get durationStream => _durationController.stream;

  @override
  Stream<Duration> get bufferedStream => _bufferedController.stream;

  /// 🔴 2026-11-21：最近一次已知播放位置（ms）—— 供缓冲右端夹逼使用。
  int? _lastKnownPositionMs;

  /// 🔴🔴🔴 2026-11-21：**处理代理推送的「缓冲右端变更」**（缓存条数据源）。
  ///
  /// 代理侧统计「本地已就绪的最大分片下标」，在右端变化时（250ms 节流）
  /// 主动推送名义轴右端；本方法负责：
  ///   ① **轴一致性校验**（代理名义轴 vs VLC 真实 PTS 轴）；
  ///   ② **夹逼**（position ≤ 右端 ≤ duration），避免缓冲条倒挂。
  ///
  /// ⚠️ **轴一致性校验（关键防线）**：代理的分片表是**名义轴**（EXTINF
  ///   累加），而 VLC 的 position 走**真实 PTS 轴** —— 本工程只对 mpv 开启
  ///   PTS 归一化（AdFilterEngine.effectivePtsNormalize），VLC 侧**没开**
  ///   ⇒ 两轴可能不同源 ⇒ 直接把名义轴的右端当播放轴用会错位（缓冲条画到
  ///   别处）。⇒ 用「名义轴总时长 vs VLC 上报 duration」做校验：两者接近才
  ///   认为同轴；差距过大则**不用该值**（宁可没有缓存条，也不能画错位置）。
  void _onProxyDeliveredEnd(int endMs) {
    if (!_viaLocalProxy) return;
    try {
      final proxy = LocalM3u8Proxy.currentInstance;
      if (proxy == null) return;

      // 轴一致性校验：名义轴总时长与 VLC 上报的总时长接近 ⇒ 同轴可用。
      final nominalTotal = proxy.nominalDurationMs;
      final vlcTotal = _lastKnownDurationMs;
      if (nominalTotal != null && vlcTotal != null && vlcTotal > 0) {
        final diff = (nominalTotal - vlcTotal).abs();
        // 允许 3% 或 5 秒的误差（末段时长是估算值，必有零头）。
        final tolerance = (vlcTotal * 0.03).clamp(5000, 60000);
        if (diff > tolerance) {
          // 两轴不一致 ⇒ 不可用（宁可没有缓存条，也不能画错位置）。
          return;
        }
      }

      // 夹逼：缓冲右端必须 ≥ 播放位置、≤ 总时长。
      final posMs = _lastKnownPositionMs;
      final durMs = _lastKnownDurationMs;
      var clamped = endMs;
      if (posMs != null && clamped < posMs) clamped = posMs;
      if (durMs != null && durMs > 0 && clamped > durMs) clamped = durMs;

      // 🔴 2026-11-21：**只在右端真的变化时**才发事件。
      //   否则同一个值反复推送 ⇒ UI 反复 setState ⇒ 缓存条看起来在抖。
      if (clamped == _bufferedEndMs) return;
      _bufferedEndMs = clamped;
      _bufferedController.add(Duration(milliseconds: clamped));
    } catch (e) {
      debugPrint('VlcBackend: 处理代理缓冲右端失败（不影响播放）: $e');
    }
  }

  /// 🔴 2026-11-21：已下发给 UI 的缓冲右端（ms），用于去重。
  int? _bufferedEndMs;

  /// 🔴 2026-11-21：待落地的 seek 目标（ms）与下达时刻。
  int? _pendingSeekTargetMs;
  DateTime? _pendingSeekAt;

  /// 到达检查：位置首次越过目标 ⇒ 打出实际耗时。
  void _checkSeekLatency(int posMs) {
    final target = _pendingSeekTargetMs;
    final at = _pendingSeekAt;
    if (target == null || at == null) return;
    if (posMs < target - 1500) return;
    _pendingSeekTargetMs = null;
    _pendingSeekAt = null;
    final ms = DateTime.now().difference(at).inMilliseconds;
    WindowsLogger.log('VlcBackend',
        'seek 落地耗时=${ms}ms target=${target}ms now=${posMs}ms');
  }

  @override
  Stream<bool> get playingStream => _playingController.stream;

  @override
  Stream<void> get completedStream => _completedController.stream;

  @override
  Future<void> dispose() async {
    // 🔴 2026-11-21：取消代理缓冲右端订阅（避免换源后旧订阅残留）。
    try {
      await _deliveredEndSubscription?.cancel();
    } catch (_) {
      // 忽略取消异常。
    }
    _deliveredEndSubscription = null;
    final listener = _valueListener;
    _valueListener = null;
    if (listener != null) {
      _controller?.removeListener(listener);
    }
    // 先暂停，停止原生网络/解码线程，再 release 媒体播放器，
    // 避免播放中直接 dispose 时 libvlc 等待线程退出阻塞原生/UI 线程，造成“软件未响应”卡死。
    try {
      await _controller?.pause().timeout(const Duration(seconds: 2));
    } catch (_) {
      // 忽略暂停异常（如控制器尚未 attach 到 VlcPlayer widget）。
    }
    _controller?.dispose();
    _controller = null;
    _completedReported = false;
  }
}
