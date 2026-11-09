import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

import 'user_data_service.dart';

class PlayRecord {
  final String source;
  final String id;
  final String title;
  final String? posterUrl;
  final String? episodeName;
  final int episodeIndex;
  final Duration position;
  final Duration duration;
  final DateTime updatedAt;
  final String? doubanId;
  final String? year;

  /// 🔴 2026-11-04（1.4.2）本条记录当时使用的**播放器后端**名（本地专用字段，
  ///   不上传 LunaTV）。详情页首段预取按它解析，保证预取与起播同一后端。
  final String? playerBackend;

  const PlayRecord({
    required this.source,
    required this.id,
    required this.title,
    this.posterUrl,
    this.episodeName,
    this.episodeIndex = 0,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    required this.updatedAt,
    this.doubanId,
    this.year,
    this.playerBackend,
  });

  factory PlayRecord.fromJson(Map<String, dynamic> json) {
    return PlayRecord(
      source: json['source']?.toString() ?? '',
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      posterUrl: json['posterUrl']?.toString(),
      episodeName: json['episodeName']?.toString(),
      episodeIndex: json['episodeIndex'] ?? 0,
      position: Duration(milliseconds: json['position'] ?? 0),
      duration: Duration(milliseconds: json['duration'] ?? 0),
      updatedAt: DateTime.tryParse(json['updatedAt'] ?? '') ?? DateTime.now(),
      doubanId: json['doubanId']?.toString(),
      year: json['year']?.toString(),
      playerBackend: json['playerBackend']?.toString(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'source': source,
      'id': id,
      'title': title,
      if (posterUrl != null) 'posterUrl': posterUrl,
      if (episodeName != null) 'episodeName': episodeName,
      'episodeIndex': episodeIndex,
      'position': position.inMilliseconds,
      'duration': duration.inMilliseconds,
      'updatedAt': updatedAt.toIso8601String(),
      if (doubanId != null) 'doubanId': doubanId,
      if (year != null) 'year': year,
      if (playerBackend != null) 'playerBackend': playerBackend,
    };
  }
}

class FavoriteRecord {
  final String source;
  final String id;
  final String title;
  final String? posterUrl;
  final String? year;
  final String? doubanId;
  final DateTime createdAt;

  const FavoriteRecord({
    required this.source,
    required this.id,
    required this.title,
    this.posterUrl,
    this.year,
    this.doubanId,
    required this.createdAt,
  });

  factory FavoriteRecord.fromJson(Map<String, dynamic> json) {
    return FavoriteRecord(
      source: json['source']?.toString() ?? '',
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      posterUrl: json['posterUrl']?.toString(),
      year: json['year']?.toString(),
      doubanId: json['doubanId']?.toString(),
      createdAt: DateTime.tryParse(json['createdAt'] ?? '') ?? DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'source': source,
      'id': id,
      'title': title,
      if (posterUrl != null) 'posterUrl': posterUrl,
      if (year != null) 'year': year,
      if (doubanId != null) 'doubanId': doubanId,
      'createdAt': createdAt.toIso8601String(),
    };
  }
}

class LocalStorageService {
  static const String _playHistoryKey = 'play_history';
  static const String _favoritesKey = 'favorites';
  static const String _searchHistoryKey = 'search_history';
  static const String _sourceResolutionCacheKey = 'source_resolution_cache';

  /// 根据当前登录账号生成搜索历史存储键，实现主/副账号搜索历史隔离。
  /// 未登录或无法获取 username 时回退到默认 key，保持与旧数据兼容。
  static Future<String> _searchHistoryKeyForCurrentAccount() async {
    final username = await UserDataService.getUsername();
    if (username != null && username.trim().isNotEmpty) {
      return '${_searchHistoryKey}_$username';
    }
    return _searchHistoryKey;
  }

  static Future<SharedPreferences> _prefs() async {
    return SharedPreferences.getInstance();
  }

  static Future<List<PlayRecord>> getPlayHistory() async {
    final prefs = await _prefs();
    final raw = prefs.getString(_playHistoryKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = json.decode(raw) as List<dynamic>;
      return list
          .map((e) => PlayRecord.fromJson(e as Map<String, dynamic>))
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    } catch (_) {
      return [];
    }
  }

  static Future<void> savePlayRecord(PlayRecord record) async {
    final history = await getPlayHistory();
    final index = history.indexWhere(
      (r) => r.source == record.source && r.id == record.id,
    );
    if (index >= 0) {
      history[index] = record;
    } else {
      history.add(record);
    }
    final limited = history.take(200).toList();
    await setPlayHistory(limited);
  }

  static Future<void> setPlayHistory(List<PlayRecord> records) async {
    final prefs = await _prefs();
    await prefs.setString(
      _playHistoryKey,
      json.encode(records.map((e) => e.toJson()).toList()),
    );
  }

  static Future<void> clearPlayHistory() async {
    final prefs = await _prefs();
    await prefs.remove(_playHistoryKey);
  }

  static Future<void> clearFavorites() async {
    final prefs = await _prefs();
    await prefs.remove(_favoritesKey);
  }

  static Future<void> setFavorites(List<FavoriteRecord> records) async {
    final prefs = await _prefs();
    await prefs.setString(
      _favoritesKey,
      json.encode(records.map((e) => e.toJson()).toList()),
    );
  }

  static Future<List<FavoriteRecord>> getFavorites() async {
    final prefs = await _prefs();
    final raw = prefs.getString(_favoritesKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = json.decode(raw) as List<dynamic>;
      return list
          .map((e) => FavoriteRecord.fromJson(e as Map<String, dynamic>))
          .toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    } catch (_) {
      return [];
    }
  }

  static Future<bool> isFavorite(String source, String id) async {
    final favorites = await getFavorites();
    return favorites.any((f) => f.source == source && f.id == id);
  }

  static Future<void> addFavorite(FavoriteRecord record) async {
    final prefs = await _prefs();
    final favorites = await getFavorites();
    if (favorites.any((f) => f.source == record.source && f.id == record.id)) {
      return;
    }
    favorites.add(record);
    await prefs.setString(
      _favoritesKey,
      json.encode(favorites.map((e) => e.toJson()).toList()),
    );
  }

  static Future<void> removeFavorite(String source, String id) async {
    final prefs = await _prefs();
    final favorites = await getFavorites()
      ..removeWhere((f) => f.source == source && f.id == id);
    await prefs.setString(
      _favoritesKey,
      json.encode(favorites.map((e) => e.toJson()).toList()),
    );
  }

  static Future<void> toggleFavorite(FavoriteRecord record) async {
    if (await isFavorite(record.source, record.id)) {
      await removeFavorite(record.source, record.id);
    } else {
      await addFavorite(record);
    }
  }

  static Future<List<String>> getSearchHistory() async {
    final prefs = await _prefs();
    final key = await _searchHistoryKeyForCurrentAccount();
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = json.decode(raw) as List<dynamic>;
      return list.map((e) => e.toString()).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> addSearchHistory(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    final prefs = await _prefs();
    final key = await _searchHistoryKeyForCurrentAccount();
    final history = await getSearchHistory()
      ..remove(trimmed)
      ..insert(0, trimmed);
    final limited = history.take(50).toList();
    await prefs.setString(key, json.encode(limited));
  }

  static Future<void> clearSearchHistory() async {
    final prefs = await _prefs();
    final key = await _searchHistoryKeyForCurrentAccount();
    await prefs.remove(key);
  }

  static Future<Map<String, String>> getSourceResolutionCache() async {
    final prefs = await _prefs();
    final raw = prefs.getString(_sourceResolutionCacheKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final map = json.decode(raw) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(k, v.toString()));
    } catch (_) {
      return {};
    }
  }

  static Future<void> setSourceResolutionCache(
    String source,
    String id,
    String resolution,
  ) async {
    if (source.isEmpty || id.isEmpty || resolution.isEmpty) return;
    final prefs = await _prefs();
    final cache = await getSourceResolutionCache();
    cache['$source+$id'] = resolution;
    // 限制缓存条目数，避免无限增长。
    const maxEntries = 2000;
    if (cache.length > maxEntries) {
      final keys = cache.keys.toList()..sort();
      final toRemove = keys.take(cache.length - maxEntries);
      for (final k in toRemove) {
        cache.remove(k);
      }
    }
    await prefs.setString(_sourceResolutionCacheKey, json.encode(cache));
  }

  static Future<void> clearSourceResolutionCache() async {
    final prefs = await _prefs();
    await prefs.remove(_sourceResolutionCacheKey);
  }

  static Future<void> clearAllCache() async {
    await clearPlayHistory();
    await clearSearchHistory();
    await clearSourceResolutionCache();
    // 收藏不被清除，如需清除可单独调用
  }
}
