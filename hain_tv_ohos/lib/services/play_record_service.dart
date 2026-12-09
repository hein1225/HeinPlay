import 'dart:async';
import 'package:flutter/material.dart';
import '../models/douban_movie.dart';
import '../models/play_record.dart' as models;
import 'douban_service.dart';
import 'local_storage_service.dart' as local;
import 'lunatv_service.dart';
import 'play_record_refresh_notifier.dart';

/// 播放记录统一管理服务。
///
/// 保存时先写入本地 SharedPreferences，确保首页/我的页面能立即看到；
/// 然后再异步上传到 LunaTV 后端，失败不影响本地记录。
/// 读取时合并本地与远程记录，以更新时间最晚者为准。
class PlayRecordService {
  // ═══════════════════════════════════════════════════════════════════
  // 🔴🔴🔴 2026-11-04：**本地视频**播放记录（华为应用商店审核意见 2026-11-04：
  //   「播放本地视频也应该有播放记录」）。
  //
  // 【为什么需要独立分支】本地视频**没有服务器剧集**：
  //   · 没有 source/id/title/year/doubanId 等服务器侧字段；
  //   · `PlayRecordService.save` 会把记录**上传到 LunaTV 后端**
  //     ⇒ 本地视频绝不能走那条路（会把本机文件路径泄露到服务器，
  //       且后端也认不出这条记录）；
  //   · `_mergeByTitle` 按「标题相似度」合并 ⇒ 两个同名本地视频会被误合并
  //     ⇒ 本地视频必须按**路径**区分。
  //
  // 【统一约定】用特殊 source 标记本地视频：
  //   · `source = kLocalVideoSource`（`'__local_video__'`）
  //   · `id` = 本地文件绝对路径（天然唯一，按路径区分，不按标题）
  //   · 完整《隐私政策》里已声明「播放记录仅保存在本机」⇒ 符合承诺。
  // ═══════════════════════════════════════════════════════════════════

  /// 本地视频记录的 source 标记（与服务器源区分）。
  static const String kLocalVideoSource = '__local_video__';

  /// 判断一条记录是否为**本地视频**记录。
  static bool isLocalVideoRecord(models.PlayRecord r) =>
      r.source == kLocalVideoSource;

  /// 判断一条记录是否为**本地视频**记录（本地存储模型）。
  static bool isLocalVideoLocalRecord(local.PlayRecord r) =>
      r.source == kLocalVideoSource;

  /// 保存**本地视频**的播放记录（只写本地，**不上传**服务器）。
  ///
  /// [path] 本地文件绝对路径（作为 id，保证同名文件不互相覆盖）。
  /// [title] 文件名（展示用）。
  /// [position] 当前播放位置，[duration] 总时长。
  static Future<void> saveLocalVideo({
    required String path,
    required String title,
    required Duration position,
    required Duration duration,
  }) async {
    if (path.trim().isEmpty || title.trim().isEmpty) {
      debugPrint('PlayRecordService: 跳过保存无效本地视频记录 path="$path"');
      return;
    }
    await local.LocalStorageService.savePlayRecord(
      local.PlayRecord(
        source: kLocalVideoSource,
        id: path,
        title: title,
        episodeName: '本地视频',
        episodeIndex: 1,
        position: position,
        duration: duration,
        updatedAt: DateTime.now(),
      ),
    );
    // 通知各页面刷新（与服务器记录同一条通路）。
    PlayRecordRefreshNotifier.instance.notify();
  }

  /// 取某个本地视频的播放记录（按路径）。
  ///
  /// 【用途】本地视频**列表页**进入播放时也要续播
  ///   （不只是从「播放记录」进入）。只查本地，不联网。
  static Future<models.PlayRecord?> getLocalVideoRecord(String path) async {
    if (path.trim().isEmpty) return null;
    final records = await local.LocalStorageService.getPlayHistory();
    for (final r in records) {
      if (isLocalVideoLocalRecord(r) && r.id == path) {
        return _localToModel(r);
      }
    }
    return null;
  }

  /// 删除某条**本地视频**的播放记录（按路径精确删除）。
  ///
  /// 【何时调用】本地视频**看完**（进度接近片尾）时，
  ///   避免「已看完」还占着一条记录（点进去总是秒到结尾，很烦）。
  static Future<void> deleteLocalVideoRecord(String path) async {
    if (path.trim().isEmpty) return;
    final localRecords = await local.LocalStorageService.getPlayHistory();
    final remaining = localRecords
        .where(
          (r) =>
              !(isLocalVideoLocalRecord(r) && r.id == path),
        )
        .toList();
    if (remaining.length != localRecords.length) {
      await local.LocalStorageService.setPlayHistory(remaining);
      PlayRecordRefreshNotifier.instance.notify();
    }
  }

  /// 保存播放记录：先本地、后异步上传。
  /// 标题、源或 ID 为空时不保存，避免产生无法删除、无法进入详情的脏记录。
  static Future<void> save(models.PlayRecord record) async {
    if (record.title.trim().isEmpty ||
        record.source.trim().isEmpty ||
        record.id.trim().isEmpty) {
      debugPrint(
        'PlayRecordService: 跳过保存无效播放记录 title="${record.title}" source="${record.source}" id="${record.id}"',
      );
      return;
    }

    await local.LocalStorageService.savePlayRecord(
      local.PlayRecord(
        source: record.source,
        id: record.id,
        title: record.title,
        posterUrl: record.cover.isNotEmpty ? record.cover : null,
        episodeName: record.index > 1 ? '第${record.index}集' : null,
        episodeIndex: record.index,
        position: Duration(seconds: record.playTime),
        duration: Duration(seconds: record.totalTime),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(record.saveTime),
        doubanId: record.doubanId,
        year: record.year.isNotEmpty ? record.year : null,
        // 🔴 2026-11-04（1.4.2）记录当时用的播放器后端，供详情页首段预取对齐后端。
        playerBackend: record.playerBackend,
      ),
    );

    // 本地保存后立即通知各页面刷新，无需等待远程上传
    PlayRecordRefreshNotifier.instance.notify();

    // 异步上传，不阻塞播放与退出
    unawaited(_uploadToLunaTV(record));
  }

  static Future<void> _uploadToLunaTV(models.PlayRecord record) async {
    final key = '${record.source}+${record.id}';
    try {
      final response = await LunaTVService.savePlayRecord(
        key: key,
        record: record,
      );
      if (!response.success) {
        debugPrint('上传播放记录到 LunaTV 失败: ${response.message}');
      }
    } catch (e) {
      debugPrint('上传播放记录到 LunaTV 异常: $e');
    }
  }

  static String _mergeKey(String title, String year) {
    return '${_normalize(title)}|${year.trim()}';
  }

  /// 判断两条记录是否属于同一部影视。
  /// 标题高度相似（如“阿甘正传”与“阿甘正传国语”），且年份相同或至少一方年份为空时视为同一部。
  static bool _isSameVideo(models.PlayRecord a, models.PlayRecord b) {
    // 🔴 2026-11-04：**本地视频记录按路径区分**，绝不按标题合并。
    //   两个同名本地视频（如两集的同名文件、不同目录的同名片）必须各自成条。
    if (isLocalVideoRecord(a) || isLocalVideoRecord(b)) {
      return isLocalVideoRecord(a) &&
          isLocalVideoRecord(b) &&
          a.id == b.id; // 同一路径 ⇒ 同一个文件
    }
    final titleSimilarity = _titleSimilarity(a.title, b.title);
    if (titleSimilarity < 0.9) return false;
    final yearA = a.year.trim();
    final yearB = b.year.trim();
    if (yearA.isEmpty || yearB.isEmpty) return true;
    return yearA == yearB;
  }

  /// 将多条记录按影视标题合并为一条，同一影视保留更新时间最晚的记录。
  /// 对年份缺失的记录会按标题兜底合并，避免同一影视因年份字段不齐而重复显示。
  static Map<String, models.PlayRecord> _mergeByTitle(
    Iterable<models.PlayRecord> records,
  ) {
    final groups = <_MergeGroup>[];

    for (final r in records) {
      _MergeGroup? matched;
      for (final group in groups) {
        if (_isSameVideo(r, group.representative)) {
          matched = group;
          break;
        }
      }
      if (matched == null) {
        groups.add(_MergeGroup(representative: r));
      } else {
        matched.add(r);
      }
    }

    final merged = <String, models.PlayRecord>{};
    for (final group in groups) {
      final rep = group.representative;
      // 🔴 2026-11-04：本地视频记录的 merge key 用**路径**，
      //   否则会与同名服务器影视撞 key（被互相覆盖）。
      final key = isLocalVideoRecord(rep)
          ? '$kLocalVideoSource|${rep.id}'
          : _mergeKey(rep.title, rep.year);
      merged[key] = rep;
    }
    return merged;
  }

  /// 清理本地播放记录中的脏数据（空标题、空源、空 ID）。
  static Future<List<local.PlayRecord>> _cleanInvalidLocalRecords(
    List<local.PlayRecord> records,
  ) async {
    final cleaned = records.where((r) {
      return r.title.trim().isNotEmpty &&
          r.source.trim().isNotEmpty &&
          r.id.trim().isNotEmpty;
    }).toList();
    if (cleaned.length != records.length) {
      await local.LocalStorageService.setPlayHistory(cleaned);
      debugPrint(
        'PlayRecordService: 已清理 ${records.length - cleaned.length} 条无效本地播放记录',
      );
    }
    return cleaned;
  }

  /// 仅获取本地播放记录列表，按保存时间降序。
  /// 不请求远程服务器，不 enrich 豆瓣海报，用于快速刷新 UI。
  /// 会自动清理无效记录。
  static Future<List<models.PlayRecord>> getAllLocal() async {
    final localRecords = await local.LocalStorageService.getPlayHistory();
    final cleaned = await _cleanInvalidLocalRecords(localRecords);
    final merged = _mergeByTitle(cleaned.map(_localToModel));
    return merged.values.toList()
      ..sort((a, b) => b.saveTime.compareTo(a.saveTime));
  }

  /// 获取合并后的播放记录列表（本地 + 远程），按保存时间降序。
  /// 同一影视的不同播放源记录会合并为一条，保留最近一次的播放源。
  /// 会自动清理本地无效记录。
  /// [forceRefresh] 为 true 时跳过远程缓存直接请求服务器，并将合并结果写回本地缓存。
  static Future<List<models.PlayRecord>> getAll({bool forceRefresh = false}) async {
    final localRecords = await local.LocalStorageService.getPlayHistory();
    final cleaned = await _cleanInvalidLocalRecords(localRecords);
    final merged = _mergeByTitle(cleaned.map(_localToModel));

    try {
      final response = await LunaTVService.getPlayRecords(forceRefresh: forceRefresh);
      if (response.success && response.data != null) {
        final remoteMerged = _mergeByTitle(response.data!.values);
        for (final entry in remoteMerged.entries) {
          final existing = merged[entry.key];
          // 同一影片以更新时间更晚的为准
          if (existing == null || entry.value.saveTime > existing.saveTime) {
            merged[entry.key] = entry.value;
          }
        }
      }
    } catch (e) {
      debugPrint('获取远程播放记录失败: $e');
    }

    final result = merged.values.toList()
      ..sort((a, b) => b.saveTime.compareTo(a.saveTime));

    // 并发匹配豆瓣海报，原播放源海报失效时仍可使用豆瓣海报
    final enriched = await _enrichAllWithDoubanPosters(result);

    // 强制刷新时把合并后的结果（含豆瓣海报）写回本地缓存，供首页/我的离线读取。
    if (forceRefresh) {
      await _persistModelRecords(enriched);
    }

    return enriched;
  }

  /// 将统一模型列表持久化到本地 SharedPreferences。
  static Future<void> _persistModelRecords(List<models.PlayRecord> records) async {
    final localRecords = records.map(_modelToLocal).toList();
    await local.LocalStorageService.setPlayHistory(localRecords);
  }

  /// 获取指定标题的最新播放记录。
  ///
  /// 当 [localOnly] 为 true 时只读取本地记录，不请求远程服务器，
  /// 用于播放退出后快速刷新详情页继续播放按钮。
  /// 使用 [_isSameVideo] 进行语义匹配，避免 Bangumi/动漫条目因年份为空
  /// 或标题带后缀而无法命中已保存的播放记录。
  static Future<models.PlayRecord?> getByTitle(
    String title, {
    String year = '',
    bool localOnly = false,
  }) async {
    final all = localOnly ? await getAllLocal() : await getAll();
    final reference = models.PlayRecord(
      id: '',
      source: '',
      title: title,
      sourceName: '',
      cover: '',
      year: year,
      index: 0,
      totalEpisodes: 0,
      playTime: 0,
      totalTime: 0,
      saveTime: 0,
      searchTitle: title,
    );
    models.PlayRecord? best;
    for (final r in all) {
      if (_isSameVideo(r, reference)) {
        if (best == null || r.saveTime > best.saveTime) {
          best = r;
        }
      }
    }
    return best;
  }

  /// 根据多个候选标题查找最新播放记录。
  /// 返回与任一候选标题匹配且时间最近的一条记录。
  static Future<models.PlayRecord?> findByTitles(
    List<String> titles, {
    String year = '',
    bool localOnly = false,
  }) async {
    if (titles.isEmpty) return null;
    final all = localOnly ? await getAllLocal() : await getAll();
    models.PlayRecord? best;
    for (final r in all) {
      for (final title in titles) {
        final reference = models.PlayRecord(
          id: '',
          source: '',
          title: title,
          sourceName: '',
          cover: '',
          year: year,
          index: 0,
          totalEpisodes: 0,
          playTime: 0,
          totalTime: 0,
          saveTime: 0,
          searchTitle: title,
        );
        if (_isSameVideo(r, reference)) {
          if (best == null || r.saveTime > best.saveTime) {
            best = r;
          }
          break;
        }
      }
    }
    return best;
  }

  /// 仅读取本地指定标题的最新播放记录，不请求远程服务器。
  static Future<models.PlayRecord?> getLatestLocalByTitle(
    String title, {
    String year = '',
  }) async {
    return getByTitle(title, year: year, localOnly: true);
  }

  /// 将本地记录模型转换为统一模型。
  static models.PlayRecord _localToModel(local.PlayRecord r) {
    return models.PlayRecord(
      id: r.id,
      source: r.source,
      title: r.title,
      sourceName: r.source,
      cover: r.posterUrl ?? '',
      year: r.year ?? '',
      index: r.episodeIndex,
      totalEpisodes: 0,
      playTime: r.position.inSeconds,
      totalTime: r.duration.inSeconds,
      saveTime: r.updatedAt.millisecondsSinceEpoch,
      searchTitle: r.title,
      doubanId: r.doubanId,
      playerBackend: r.playerBackend,
    );
  }

  /// 将统一模型转换为本地记录模型。
  static local.PlayRecord _modelToLocal(models.PlayRecord r) {
    return local.PlayRecord(
      source: r.source,
      id: r.id,
      title: r.title,
      posterUrl: r.cover.isNotEmpty ? r.cover : null,
      episodeName: r.index > 1 ? '第${r.index}集' : null,
      episodeIndex: r.index,
      position: Duration(seconds: r.playTime),
      duration: Duration(seconds: r.totalTime),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(r.saveTime),
      doubanId: r.doubanId,
      year: r.year.isNotEmpty ? r.year : null,
      playerBackend: r.playerBackend,
    );
  }

  /// 强制从服务器全量同步播放记录并覆盖本地缓存。
  /// 返回是否成功完成同步。
  static Future<bool> syncFromRemote() async {
    try {
      // 先清空本地旧数据，确保用云端数据完整覆盖，避免软件更新后旧缓存残留。
      await local.LocalStorageService.clearPlayHistory();
      await getAll(forceRefresh: true);
      // getAll(forceRefresh: true) 内部已将远程结果写回本地缓存。
      PlayRecordRefreshNotifier.instance.notify();
      return true;
    } catch (e) {
      debugPrint('PlayRecordService.syncFromRemote 失败: $e');
      return false;
    }
  }

  static bool _isDoubanUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('douban') || lower.contains('doubanio');
  }

  static String _normalize(String text) {
    return text
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s\u4e00-\u9fff]+'), '')
        .replaceAll(RegExp(r'\s+'), '')
        .trim();
  }

  static double _titleSimilarity(String a, String b) {
    String normalize(String s) {
      var result = s
          .toLowerCase()
          .replaceAll(RegExp(r'[^\w\s\u4e00-\u9fff]+'), '')
          .replaceAll(RegExp(r'\s+'), '')
          .trim();
      // 将罗马数字/圈数字归一为阿拉伯数字，提升含“Ⅲ”“①”等标题的匹配率
      const digitMap = {
        'ⅰ': '1', 'ⅱ': '2', 'ⅲ': '3', 'ⅳ': '4', 'ⅴ': '5',
        'ⅵ': '6', 'ⅶ': '7', 'ⅷ': '8', 'ⅸ': '9', 'ⅹ': '10',
        '①': '1', '②': '2', '③': '3', '④': '4', '⑤': '5',
        '⑥': '6', '⑦': '7', '⑧': '8', '⑨': '9', '⑩': '10',
        'Ⅰ': '1', 'Ⅱ': '2', 'Ⅲ': '3', 'Ⅳ': '4', 'Ⅴ': '5',
        'Ⅵ': '6', 'Ⅶ': '7', 'Ⅷ': '8', 'Ⅸ': '9', 'Ⅹ': '10',
      };
      digitMap.forEach((k, v) {
        result = result.replaceAll(k, v);
      });
      return result;
    }

    final na = normalize(a);
    final nb = normalize(b);
    if (na.isEmpty || nb.isEmpty) return 0.0;
    if (na == nb) return 1.0;
    if (na.contains(nb) || nb.contains(na)) return 0.9;

    final matchedChars = na.split('').where(nb.contains).length;
    return matchedChars / na.length;
  }

  /// 尝试为播放记录匹配豆瓣海报。
  static Future<models.PlayRecord> _enrichWithDoubanPoster(
    models.PlayRecord record,
  ) async {
    // 已有豆瓣海报则跳过
    if (_isDoubanUrl(record.cover)) return record;

    // 优先通过豆瓣 ID 获取
    final doubanId = record.doubanId;
    if (doubanId != null && doubanId.isNotEmpty) {
      try {
        final response = await DoubanService.getDetails(
          doubanId: doubanId,
        ).timeout(const Duration(seconds: 5));
        if (response.success &&
            response.data != null &&
            response.data!.poster.isNotEmpty) {
          return record.copyWith(cover: response.data!.poster);
        }
      } catch (e) {
        debugPrint('通过豆瓣ID获取海报失败: $e');
      }
    }

    // 无豆瓣 ID 时通过标题搜索匹配
    if (record.title.isNotEmpty) {
      try {
        final response = await DoubanService.search(
          keyword: record.title,
          limit: 5,
        ).timeout(const Duration(seconds: 5));
        if (response.success && response.data != null) {
          DoubanMovie? bestMatch;
          var bestScore = 0.0;
          for (final candidate in response.data!) {
            var score = _titleSimilarity(record.title, candidate.title);
            if (record.year.isNotEmpty &&
                candidate.year.isNotEmpty &&
                record.year == candidate.year) {
              score += 0.2;
            }
            if (score > bestScore) {
              bestScore = score;
              bestMatch = candidate;
            }
          }
          if (bestMatch != null &&
              bestScore >= 0.6 &&
              bestMatch.poster.isNotEmpty) {
            return record.copyWith(
              cover: bestMatch.poster,
              doubanId: bestMatch.id,
            );
          }
        }
      } catch (e) {
        debugPrint('通过标题搜索豆瓣海报失败: $e');
      }
    }

    return record;
  }

  /// 并发为所有记录匹配豆瓣海报，单条超时 6 秒，避免阻塞 UI。
  ///
  /// 🔴🔴 2026-12-01：**整体预算封顶**（3 秒），避免拖慢启动。
  ///
  /// 【真机实锤：hilog 2026-12-01 12:34（真机 20:32~20:34）】
  ///   日志出现两次 `通过标题搜索豆瓣海报失败: TimeoutException after 0:00:05`。
  ///   该调用位于**播放记录加载链路**上（[_loadMergedRecords] → 本方法），
  ///   而播放记录是启动后第一批要显示的数据 ⇒ 豆瓣海报一慢，启动就跟着慢。
  ///
  /// 【为什么原来会慢到 5 秒】
  ///   两条路径都可能慢：
  ///   ① 走 `doubanId` 查详情 —— 5s 超时；
  ///   ② 无 doubanId 时**按标题搜索** —— 又一次 5s 超时。
  ///   而 `_enrichAllWithDoubanPosters` 里每条记录各自 6s，
  ///   记录多时整体等待随之放大（`Future.wait` 等的是**最慢**那条）。
  ///
  /// 【修法】
  ///   · 单条超时从 6s 降到 4s；
  ///   · 整批再套一个 **3 秒**的总预算 ⇒ 无论多少条记录，
  ///     播放记录最多等 3 秒，绝不会因为豆瓣而卡住启动；
  ///   · 预算耗尽时**返回原记录**（保留原海报），
  ///     豆瓣匹配退化为「锦上添花」而不是「必须等」。
  static Future<List<models.PlayRecord>> _enrichAllWithDoubanPosters(
    List<models.PlayRecord> records,
  ) async {
    final futures = records.map((record) async {
      // 🔴 2026-11-04：**本地视频记录不走豆瓣**。
      //   本地视频没有豆瓣条目，查询既无意义又会让「我的 → 播放记录」
      //   多等最多 6 秒（每条一个 6s timeout）。
      if (isLocalVideoRecord(record)) return record;
      try {
        return await _enrichWithDoubanPoster(
          record,
        ).timeout(const Duration(seconds: 4));
      } catch (e) {
        return record;
      }
    }).toList();
    try {
      return await Future.wait(futures).timeout(const Duration(seconds: 3));
    } catch (e) {
      // 整体预算耗尽 ⇒ 直接返回**原始记录**（原海报已在 record.cover 里）。
      debugPrint('豆瓣海报批量匹配超时（3s 预算），返回原始记录: $e');
      return records;
    }
  }

  /// 删除多条播放记录（本地 + 远程）。
  /// [keys] 为影视标题（与 UI 中 [PlayRecord.title] 一致）。
  /// 空标题 key 会匹配并删除本地所有无效（空标题/空源/空 ID）记录。
  ///
  /// 🔴 2026-11-04：**本地视频记录按路径删除**。
  ///   两条本地视频可能同名（如不同目录下的同名片），
  ///   按标题删会把它们一起删掉 ⇒ 本地视频的 key 走 `__local_video__|路径`。
  static Future<void> deleteByKeys(List<String> keys) async {
    final localRecords = await local.LocalStorageService.getPlayHistory();
    // 使用标题相似度匹配，确保删除合并记录时能清除所有来源的原始记录。
    // 如果 key 为空，则删除本地无效记录。
    final remaining = localRecords
        .where(
          (r) => !keys.any((key) {
            if (key.trim().isEmpty) {
              return r.title.trim().isEmpty ||
                  r.source.trim().isEmpty ||
                  r.id.trim().isEmpty;
            }
            // 🔴 本地视频记录：key 就是 `__local_video__|<路径>` ⇒ 精确匹配路径。
            if (key.startsWith('$kLocalVideoSource|')) {
              return isLocalVideoLocalRecord(r) &&
                  r.id == key.substring(kLocalVideoSource.length + 1);
            }
            // 🔴 服务器记录：本地视频记录**不参与**标题相似度删除
            //   （本地视频标题恰好与某部影视同名时，删影视不该连带删本地视频）。
            if (isLocalVideoLocalRecord(r)) return false;
            return _titleSimilarity(r.title, key) >= 0.9;
          }),
        )
        .toList();
    await local.LocalStorageService.setPlayHistory(remaining);

    try {
      final response = await LunaTVService.getPlayRecords(forceRefresh: true);
      if (response.success && response.data != null) {
        for (final entry in response.data!.entries) {
          final record = entry.value;
          // 🔴 只删服务器侧的同名记录，不碰本地视频记录。
          if (isLocalVideoRecord(record)) continue;
          if (keys.any(
            (key) =>
                !key.startsWith('$kLocalVideoSource|') &&
                _titleSimilarity(record.title, key) >= 0.9,
          )) {
            unawaited(_deleteRemote(entry.key));
          }
        }
      }
    } catch (e) {
      debugPrint('删除远程播放记录时获取列表失败: $e');
    }
  }

  /// 清空所有播放记录（本地 + 远程）。
  static Future<void> clear() async {
    await local.LocalStorageService.clearPlayHistory();

    try {
      final response = await LunaTVService.getPlayRecords(forceRefresh: true);
      if (response.success && response.data != null) {
        for (final key in response.data!.keys) {
          unawaited(_deleteRemote(key));
        }
      }
    } catch (e) {
      debugPrint('清空远程播放记录失败: $e');
    }
  }

  static Future<void> _deleteRemote(String key) async {
    try {
      final response = await LunaTVService.deletePlayRecord(key);
      if (!response.success) {
        debugPrint('删除远程播放记录失败: ${response.message}');
      }
    } catch (e) {
      debugPrint('删除远程播放记录异常: $e');
    }
  }
}

/// 合并组：保留更新时间最晚的代表记录，并在有非空年份时优先采用该年份。
/// 展示标题优先使用组内最短的相似标题（如“阿甘正传”而非“阿甘正传国语”）。
class _MergeGroup {
  models.PlayRecord representative;

  _MergeGroup({required this.representative});

  void add(models.PlayRecord record) {
    models.PlayRecord newRep = record.saveTime > representative.saveTime
        ? record
        : representative;

    // 若新记录标题更短且与代表标题高度相似，采用更短的标题用于展示和搜索
    if (record.title.isNotEmpty &&
        record.title.length < newRep.title.length &&
        PlayRecordService._titleSimilarity(record.title, newRep.title) >= 0.9) {
      newRep = newRep.copyWith(title: record.title);
    }

    // 若代表记录年份为空而新记录有年份，则补全年份
    if (newRep.year.trim().isEmpty && record.year.trim().isNotEmpty) {
      newRep = newRep.copyWith(year: record.year.trim());
    }

    representative = newRep;
  }
}
