import '../player/player_backend_factory.dart';
import '../services/user_data_service.dart';

/// 🔴 2026-11-04（1.4.2）**播放器后端统一解析器**。
///
/// 【为什么需要】
/// 详情页首段预取要按**与起播完全相同的后端**解析播放列表：
///   · mpv ⇒ 代理解密 + PTS 归一化 + 分段重编号；
///   · avplayer ⇒ 纯流式透传（既不解密也不归一化）；
///   · exo/vlc ⇒ 各自的 discontinuity / 缓存语义。
/// 后端不同 ⇒ 代理产出的播放列表与分片字节**逐字节不同**，
/// 用 A 后端预取、用 B 后端起播 ⇒ 缓存根本命中不了，等于白预取。
///
/// 【原来为什么对不上】
/// 详情页起播读的是 `getPlayerBackendForVideo(source, id)`，
/// 它在「用户没为该视频手动选过播放器」时回落到**平台默认**，
/// 而不是**这条播放记录当时实际用的后端** ⇒ 用户上次用 mpv 看的剧，
/// 这次预取按 avplayer 解析、起播也按 avplayer，两边一致但**不是用户上次那个**；
/// 更糟的是有些路径（播放页手动切换后端）只更新了「按视频后端」，
/// 而预取用的是全局默认 ⇒ 预取与起播**互相错开**，缓存永远不命中。
///
/// 【统一优先级（本类唯一定义处）】
///   ① 用户为该视频**手动选过**的后端（`getStoredPlayerBackendForVideo`）——
///      显式意图，最高优先；
///   ② **播放记录里上次实际用的后端**（`record.playerBackend`）——
///      「继续播放」应当沿用上次那个播放器；
///   ③ 全局默认后端；
///   ④ 平台默认后端。
///
/// 预取（[PrecacheService]）与详情页起播（各 detail_screen）**都调用本类**，
/// 保证两条链路的后端判定完全一致。
class PlayBackendResolver {
  PlayBackendResolver._();

  /// 解析「本次播放/预取实际生效的后端」。
  ///
  /// [recordBackendName] 为播放记录里记录的**上次使用的后端名**
  /// （见 `PlayRecord.playerBackend`），可为空。
  static Future<PlayerBackendType> resolve(
    String source,
    String id, {
    String? recordBackendName,
  }) async {
    // ① 显式意图：用户为该视频手动选过的后端。
    final stored = await UserDataService.getStoredPlayerBackendForVideo(
      source,
      id,
    );
    if (stored != null && PlayerBackendFactory.availableBackends.contains(stored)) {
      return stored;
    }

    // ② 播放记录里上次用的后端。
    if (recordBackendName != null && recordBackendName.isNotEmpty) {
      for (final e in PlayerBackendType.values) {
        if (e.name == recordBackendName) {
          if (PlayerBackendFactory.availableBackends.contains(e)) return e;
          break;
        }
      }
    }

    // ③ 全局默认 → ④ 平台默认。
    final global = await UserDataService.getPlayerBackend();
    if (PlayerBackendFactory.availableBackends.contains(global)) return global;
    return PlayerBackendFactory.platformDefault;
  }
}
