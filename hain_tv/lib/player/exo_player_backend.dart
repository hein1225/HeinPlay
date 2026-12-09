import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../services/user_data_service.dart';
import 'buffer_profile_config.dart';
import 'exo_player_buffer_config.dart';
import 'video_player_backend.dart';
import 'video_player_backend_impl.dart';

/// ExoPlayer backend.
///
/// On Android, [video_player] uses ExoPlayer under the hood, so this
/// backend delegates to [VideoPlayerBackendImpl] while exposing a
/// dedicated option label for users who prefer the Android native player.
class ExoPlayerBackend implements VideoPlayerBackend {
  final VideoPlayerBackendImpl _impl = VideoPlayerBackendImpl();

  /// ExoPlayer 走 Flutter 纹理，不依赖 PlatformView 创建时序，无需提前挂载。
  @override
  bool get requiresEagerMount => false;

  /// 🔍 调试浮层播放参数（转发到 video_player 的 VideoPlayerValue）。
  @override
  Map<String, String>? get debugPlaybackInfo => _impl.debugPlaybackInfo;

  @override
  BoxFit get fit => _impl.fit;
  @override
  set fit(BoxFit value) => _impl.fit = value;

  @override
  void set onUnrecoverableStall(VoidCallback? cb) =>
      _impl.onUnrecoverableStall = cb;

  @override
  Widget buildVideoWidget() => _impl.buildVideoWidget();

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
    final effectiveConfig = isLive
        ? BufferProfileConfig.forProfile(BufferProfile.lowLatency)
        : (bufferConfig ?? await BufferProfileConfig.current());
    try {
      await ExoPlayerBufferConfig.apply(effectiveConfig);
    } catch (e) {
      debugPrint('ExoPlayerBackend 缓冲配置下发失败（可能尚未实现原生端）: $e');
    }
    return _impl.open(
      url,
      startAt: startAt,
      headers: headers,
      proxyMode: proxyMode,
      // 不把 exo 参数透传给 impl：impl 里的缓冲应用走的是 fvp 专有的
      // setBufferRange（fvp 后端才需要），ExoPlayer 的缓冲已在上面经 MethodChannel
      // 下发到原生，重复透传只会在 Android 上误用 fvp API。
      // 该「谁传谁负责」的约定同时保证了 Android 选 fvp 后端时缓冲设置照常生效。
      isLive: isLive,
      formatHint: formatHint,
    );
  }

  @override
  Future<void> play() => _impl.play();

  @override
  Future<void> pause() => _impl.pause();

  @override
  Future<void> seek(Duration position) => _impl.seek(position);

  @override
  Future<void> setSpeed(double speed) => _impl.setSpeed(speed);

  @override
  Future<void> setVolume(double volume) => _impl.setVolume(volume);

  @override
  Stream<Duration> get positionStream => _impl.positionStream;

  @override
  Stream<Duration> get durationStream => _impl.durationStream;

  @override
  Stream<Duration> get bufferedStream => _impl.bufferedStream;

  @override
  Stream<bool> get playingStream => _impl.playingStream;

  @override
  Stream<void> get completedStream => _impl.completedStream;

  @override
  Future<void> dispose() => _impl.dispose();
}
