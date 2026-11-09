import 'dart:async';

import '../models/play_record.dart';
import '../utils/app_logger.dart';
import 'ad_filter_engine.dart';
import 'ad_filter_service.dart';
import 'local_trimmed_m3u8.dart';
import 'play_backend_resolver.dart';
import 'lunatv_service.dart';
import 'playback_activity.dart';
import 'user_data_service.dart';

/// 🔴 2026-11-04（1.4.2 · F1）播放详情页**首段预取**服务。
///
/// 【目标】用户从「继续播放」进入详情页时，立即对**将要起播的那一集**
///   做一次**首段预取**（解析播放列表 + 预热落点段与建索引头部段），
///   等用户真正点下播放时，分片字节已在本地代理缓存里 ⇒ 起播更快。
///
/// 【范围（1.4.2 定稿）】
///   · 只做**首段预取**（复用 [AdFilterEngine] → [LocalM3u8Proxy] 的既有能力）；
///   · **不做**多段并行预取（那仍只由点播设置里的「HLS 并发分片预取」开关决定）；
///   · **不做**落点窗口预热（`primePrefetchAt` 仍只在真正起播时由播放器后端调用）；
///   · 无播放记录的影视**一律不预取**（不浪费流量）。
///
/// 【去重】同一 `(source + id + 集数 + 后端)` 30 秒内只跑一次；
///   连续快速进出详情页不会产生重复预取风暴。
class PrecacheService {
  PrecacheService._();

  /// 同一目标 30 秒内不重复预取。
  static const Duration _kDedupWindow = Duration(seconds: 30);

  /// 已完成预取的目标 → 完成时刻。
  static final Map<String, DateTime> _recent = {};

  /// 正在预取中的目标（防止并发重复发起）。
  static final Set<String> _inflight = {};

  /// 🔴🔴 2026-11-04（1.4.2 F1 修正）：按「**实际会起播的那个源 + 那一集 + 那个后端**」
  /// 做首段预取。
  ///
  /// 【为什么必须这样做 —— 真机 hilog 2026-11-04 17:43~17:45 实锤】
  ///   17:43:04 详情页预取：source=jszyapi.com id=66457，后端=**mpv**
  ///            ⇒ 代理 39827，预热分片 plist23..39
  ///   17:44:21 用户起播：source=**bfzy.tv** id=**161262**，后端=**avplayer**
  ///            （SharedPreferences：per_video_player_backend_bfzy.tv_161262=avplayer）
  ///            ⇒ 缓存 key（sourceType|url|backend|enabled）**完全不同**
  ///            ⇒ 短期解析缓存不命中 ⇒ setPlaylist 走「内容变了」分支
  ///            ⇒ [_clearPrefetchCache] 把预热的分片字节**全部清掉**
  ///            ⇒ 预取彻底白做（用户实报「预取仍然没有生效」）。
  ///
  ///   即：**预取对象与起播对象必须逐项相同**（源 / ID / 集数 / 后端），
  ///   否则预取既不命中、还会反过来清掉已有缓存。
  ///
  /// 【positionSeconds】续播落点（**秒**），与起播下发的 initialPositionMs 同源。
  static Future<void> precacheForEpisode({
    required String source,
    required String id,
    required String title,
    required int episodeIndex,
    required int positionSeconds,
    required PlayerBackendType backend,
  }) async {
    try {
      if (!await UserDataService.getPrecacheOnDetail()) return;
      if (source.isEmpty || id.isEmpty) return;
      // 🔴 正在播放时**不预取**：本地代理是全局单例，预取会改写代理的播放列表，
      //   可能打断正在进行的取流（换源/换集语义）。
      if (PlaybackActivity.instance.isActive) return;
      if (episodeIndex < 0) return;

      // 去重键含后端 ⇒ 换后端时会重新预取（否则旧后端的预热对不上）。
      final key = '$source|$id|$episodeIndex|${backend.name}';

      final now = DateTime.now();
      final last = _recent[key];
      if (last != null && now.difference(last) < _kDedupWindow) return;
      if (_inflight.contains(key)) return;
      _inflight.add(key);

      try {
        final response = await LunaTVService.getDetail(
          source: source,
          id: id,
          title: title.isEmpty ? null : title,
        );
        if (!response.success || response.data == null) return;
        final episodes = response.data!.episodes;
        if (episodeIndex >= episodes.length) return;
        final url = episodes[episodeIndex].trim();
        if (url.isEmpty) return;

        // 走**与真正播放完全相同**的过滤/代理链路：
        // 这样详情页预取的播放列表内容与起播时逐字节相同 ⇒ 代理可复用缓存
        // （见 LocalM3u8Proxy.setPlaylist 的「同源内容复用」分支）。
        // 🔴🔴 2026-11-04（1.4.2 F1 修正）：sourceType 用**详情接口返回的** source，
        //   而不是我们请求时传的 source ——
        //   起播时播放页用的是 `_currentVideoDetail.source`（同一个详情接口返回的），
        //   两者必须逐字节相同，否则 AdFilterEngine 的短期解析缓存 key 不同 ⇒ 不命中。
        final effectiveSource =
            (response.data!.source.isNotEmpty) ? response.data!.source : source;
        // 🔴🔴🔴 2026-11-06（**方案 A**）：去广告关闭 + avplayer 时，
        //   详情页预载要**提前生成裁剪后的本地列表**，起播时才能零下载直取。
        //
        //   【为什么必须在这里做】方案 A 的裁剪需要「下载 master → 展开 media
        //   → 定位落点片」，真机实测 master 下载约 3 秒。若留到起播时做，
        //   用户会白等这 3 秒 ⇒ 预载的意义全失。
        //   ⇒ 这里预热，起播时 `LocalTrimmedM3u8Builder.build` 直接命中缓存。
        final adFilterOn = await AdFilterService.isEnabled();
        if (!adFilterOn && backend == PlayerBackendType.avplayer) {
          await LocalTrimmedM3u8Builder.prime(
            playlistUrl: url,
            headers: const {},
            startAtMs: positionSeconds > 0 ? (positionSeconds * 1000).round() : 0,
          );
          AppLogger.log(
            'PrecacheService',
            '详情页已预生成本地裁剪列表（方案 A）：$title 第 ${episodeIndex + 1} 集',
          );
        }
        final playlistUrl = await AdFilterEngine.filterM3u8(
          sourceType: effectiveSource,
          originalUrl: url,
          playerBackend: backend,
          // 🔴 2026-11-06（方案 A）：预载时也带落点 ⇒ 与起播时同一份裁剪结果。
          startAtMs: positionSeconds > 0 ? (positionSeconds * 1000).round() : 0,
        );
        // 🔴🔴 2026-11-04（1.4.2 F1 补强）：把「起播关键段」也预热掉。
        //   详情页预取此前只解析了**播放列表**，分片字节还没下载 ⇒
        //   起播时播放器仍要现拉头部段（4 段串行 ≈ 2.7s），
        //   用户实报「起播速度没变快」。
        //   这里提前预热「落点段 + 建索引头部段」⇒ 起播首次请求直接命中缓存。
        //   （playTime 单位是**秒**。）
        if (positionSeconds > 0) {
          AdFilterEngine.primeStartSegments(
            position: Duration(seconds: positionSeconds),
          );
        } else {
          AdFilterEngine.primeStartSegments();
        }
        _recent[key] = DateTime.now();
        AppLogger.log(
          'PrecacheService',
          '详情页首段预取完成：$title 第 ${episodeIndex + 1} 集'
          '（source=$source id=$id 后端=${backend.name}）',
        );
        // 🔴 预取后若用户一直没播放，代理端口与内存会白白常驻 ⇒ 安排回收。
        //   真正的起播流程命中缓存时会把该缓存标记为「已消费」，
        //   [AdFilterEngine.disposeIfUnchanged] 见到已消费就不回收。
        if (playlistUrl != null && playlistUrl.isNotEmpty) {
          Timer(const Duration(seconds: 120), () async {
            try {
              await AdFilterEngine.disposeIfUnchanged(playlistUrl);
            } catch (e) {
              AppLogger.log('PrecacheService', '预取代理回收失败（忽略）: $e');
            }
          });
        }
      } finally {
        _inflight.remove(key);
      }
    } catch (e) {
      // 预取失败静默降级（详情页照常打开）。
      AppLogger.log('PrecacheService', '详情页首段预取失败（忽略）: $e');
    }
  }

  /// 对**播放记录对应的原始源**做首段预取（旧入口，保留兼容）。
  ///
  /// ⚠️ 注意：调用方**必须**确认「起播用的源」就是记录里的源，
  ///   否则应改用 [precacheForEpisode] 显式指定实际起播源/集数/后端。
  static Future<void> precacheFromPlayRecord(PlayRecord record) async {
    final episodeIndex = record.index > 0 ? record.index - 1 : 0;
    final backend = await PlayBackendResolver.resolve(
      record.source,
      record.id,
      recordBackendName: record.playerBackend,
    );
    await precacheForEpisode(
      source: record.source,
      id: record.id,
      title: record.title,
      episodeIndex: episodeIndex,
      positionSeconds: record.playTime,
      backend: backend,
    );
  }
}
