class PlayRecord {
  final String id;
  final String source;
  final String title;
  final String sourceName;
  final String cover;
  final String year;
  final int index;
  final int totalEpisodes;
  final int playTime;
  final int totalTime;
  final int saveTime;
  final String searchTitle;
  final String? remarks;
  final String? doubanId;
  final String? type;

  /// 🔴 2026-11-04（1.4.2）该条记录**当时实际使用的播放器后端**名
  /// （如 `mpv` / `avplayer` / `exo`）。
  ///
  /// 【为什么必须记】详情页首段预取要按**与起播完全相同的后端**解析播放列表：
  ///   · mpv ⇒ 代理解密 + PTS 归一化 + 分段重编号；
  ///   · avplayer ⇒ 纯流式透传（既不解密也不归一化）。
  ///   后端不同 ⇒ 代理产出的播放列表与字节**逐字节不同** ⇒ 用错后端预取，
  ///   起播时缓存命中不了，等于白预取（甚至拿到不匹配的字节）。
  ///   因此记录里固化「上次用的后端」，详情页预取与起播都按它来。
  final String? playerBackend;

  PlayRecord({
    required this.id,
    required this.source,
    required this.title,
    required this.sourceName,
    required this.cover,
    required this.year,
    required this.index,
    required this.totalEpisodes,
    required this.playTime,
    required this.totalTime,
    required this.saveTime,
    required this.searchTitle,
    this.remarks,
    this.doubanId,
    this.type,
    this.playerBackend,
  });

  /// 从后端返回的 key-value 格式创建，key 格式为 "source+id"
  factory PlayRecord.fromJson(String key, Map<String, dynamic> json) {
    final parts = key.split('+');
    final source = parts.length > 1 ? parts[0] : '';
    final id = parts.length > 1 ? parts[1] : key;

    return PlayRecord(
      id: id,
      source: source,
      title: json['title']?.toString() ?? '',
      sourceName:
          json['source_name']?.toString() ?? json['source']?.toString() ?? '',
      cover: json['cover']?.toString() ?? json['posterUrl']?.toString() ?? '',
      year: json['year']?.toString() ?? '',
      index: json['index'] is int
          ? json['index']
          : int.tryParse(
                  json['index']?.toString() ??
                      json['episodeIndex']?.toString() ??
                      '1',
                ) ??
                1,
      totalEpisodes: json['total_episodes'] is int
          ? json['total_episodes']
          : int.tryParse(json['total_episodes']?.toString() ?? '1') ?? 1,
      playTime: json['play_time'] is int
          ? json['play_time']
          : int.tryParse(
                  json['play_time']?.toString() ??
                      json['progress']?.toString() ??
                      '0',
                ) ??
                0,
      totalTime: json['total_time'] is int
          ? json['total_time']
          : int.tryParse(json['total_time']?.toString() ?? '0') ?? 0,
      saveTime: json['save_time'] is int
          ? json['save_time']
          : int.tryParse(json['save_time']?.toString() ?? '0') ?? 0,
      searchTitle:
          json['search_title']?.toString() ?? json['title']?.toString() ?? '',
      remarks: json['remarks']?.toString(),
      doubanId: json['douban_id']?.toString(),
      type: json['type']?.toString(),
      playerBackend: json['player_backend']?.toString(),
    );
  }

  /// 本地存储格式
  Map<String, dynamic> toJson() {
    return {
      'title': title,
      'source_name': sourceName,
      'cover': cover,
      'year': year,
      'index': index,
      'total_episodes': totalEpisodes,
      'play_time': playTime,
      'total_time': totalTime,
      'save_time': saveTime,
      'search_title': searchTitle,
      'remarks': remarks,
      'douban_id': doubanId,
      'type': type,
      // ⚠️ **不上传** player_backend：LunaTV 播放记录接口对 record 字段可能做
      //   白名单校验，多传未知键有 400 风险 ⇒ 宁可只保存在本地。
      //   （fromJson 仍会读，兼容后端若已存了该字段。）
    };
  }

  /// LunaTV 后端需要的格式
  Map<String, dynamic> toLunaTvJson() {
    return {
      'title': title,
      'posterUrl': cover,
      'episodeIndex': index,
      'progress': playTime,
      'saveTime': saveTime,
      if (doubanId != null) 'douban_id': doubanId,
      if (year.isNotEmpty) 'year': year,
    };
  }

  PlayRecord copyWith({
    String? id,
    String? source,
    String? title,
    String? sourceName,
    String? cover,
    String? year,
    int? index,
    int? totalEpisodes,
    int? playTime,
    int? totalTime,
    int? saveTime,
    String? searchTitle,
    String? remarks,
    String? doubanId,
    String? type,
    String? playerBackend,
  }) {
    return PlayRecord(
      id: id ?? this.id,
      source: source ?? this.source,
      title: title ?? this.title,
      sourceName: sourceName ?? this.sourceName,
      cover: cover ?? this.cover,
      year: year ?? this.year,
      index: index ?? this.index,
      totalEpisodes: totalEpisodes ?? this.totalEpisodes,
      playTime: playTime ?? this.playTime,
      totalTime: totalTime ?? this.totalTime,
      saveTime: saveTime ?? this.saveTime,
      searchTitle: searchTitle ?? this.searchTitle,
      remarks: remarks ?? this.remarks,
      doubanId: doubanId ?? this.doubanId,
      type: type ?? this.type,
      playerBackend: playerBackend ?? this.playerBackend,
    );
  }
}
