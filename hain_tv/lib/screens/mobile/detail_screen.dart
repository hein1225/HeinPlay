import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:hain_tv/models/bangumi_calendar_item.dart';
import 'package:hain_tv/models/douban_movie.dart';
import 'package:hain_tv/models/favorite.dart';
import 'package:hain_tv/models/play_record.dart' as models;
import 'package:hain_tv/models/search_result.dart';
import 'package:hain_tv/models/source_option.dart';
import 'package:hain_tv/models/video_detail.dart';
import 'package:hain_tv/player/player_backend_factory.dart';
import 'package:hain_tv/player/video_player_backend.dart';
import 'package:hain_tv/services/bangumi_service.dart';
import 'package:hain_tv/services/douban_service.dart';
import 'package:hain_tv/services/favorite_refresh_notifier.dart';
import 'package:hain_tv/services/hain_tv_cache_manager.dart';
import 'package:hain_tv/services/local_storage_service.dart' as local;
import 'package:hain_tv/services/lunatv_service.dart';
import 'package:hain_tv/services/play_record_service.dart';
import '../../services/play_backend_resolver.dart';
import 'package:hain_tv/services/search_service.dart';
import 'package:hain_tv/services/user_data_service.dart';
import 'package:hain_tv/services/video_refresh_rate.dart';
import 'package:hain_tv/theme.dart';
import 'package:hain_tv/screens/mobile/player_screen.dart';
import 'package:hain_tv/screens/mobile/poster_detail_sheet.dart';
import 'package:hain_tv/screens/mobile/episode_locate.dart';
import 'package:hain_tv/widgets/common/tech_loading_indicator.dart';

class MobileDetailScreen extends StatefulWidget {
  final List<SourceOption> sources;
  final int initialSourceIndex;
  final String title;
  final String? poster;
  final String year;
  final int? doubanId;
  final int? bangumiId;
  final String? bangumiRate;
  final int initialEpisodeIndex;
  final int initialPlayTime;
  final bool searchOnLoad;
  final models.PlayRecord? playRecord;

  const MobileDetailScreen({
    super.key,
    required this.sources,
    this.initialSourceIndex = 0,
    required this.title,
    this.poster,
    this.year = '',
    this.doubanId,
    this.bangumiId,
    this.bangumiRate,
    this.initialEpisodeIndex = 0,
    this.initialPlayTime = 0,
    this.searchOnLoad = false,
    this.playRecord,
  });

  factory MobileDetailScreen.fromSearchResult(
    SearchResult result, {
    int initialEpisodeIndex = 0,
    int initialPlayTime = 0,
  }) {
    return MobileDetailScreen(
      sources: [SourceOption.fromSearchResult(result)],
      title: result.title,
      poster: result.poster.isNotEmpty ? result.poster : null,
      year: result.year,
      doubanId: result.doubanId,
      initialEpisodeIndex: initialEpisodeIndex,
      initialPlayTime: initialPlayTime,
      // 搜索页点选后进入详情页，默认选中该源并同时搜索其他源进行测速排序。
      searchOnLoad: true,
    );
  }

  factory MobileDetailScreen.fromSearchResults(
    List<SearchResult> results, {
    int initialSourceIndex = 0,
    int initialEpisodeIndex = 0,
    int initialPlayTime = 0,
    /// 聚合搜索进入详情页时置 true：复用详情页既有的「后台搜源 + 测速排序」，
    /// 让聚合出来的多个源能按速度排好序。
    bool searchOnLoad = false,
  }) {
    final sources = SearchService.groupBySource(results);
    return MobileDetailScreen(
      sources: sources,
      initialSourceIndex: initialSourceIndex,
      title: sources.isNotEmpty ? sources.first.title : '',
      poster: sources.isNotEmpty && sources.first.poster != null
          ? sources.first.poster
          : null,
      year: sources.isNotEmpty ? sources.first.year : '',
      doubanId: sources.isNotEmpty ? sources.first.doubanId : null,
      initialEpisodeIndex: initialEpisodeIndex,
      initialPlayTime: initialPlayTime,
      searchOnLoad: searchOnLoad,
    );
  }

  factory MobileDetailScreen.fromDoubanMovie(DoubanMovie movie) {
    return MobileDetailScreen(
      sources: const [],
      title: movie.title,
      poster: movie.poster.isNotEmpty ? movie.poster : null,
      year: movie.year,
      doubanId: int.tryParse(movie.id),
    );
  }

  factory MobileDetailScreen.fromBangumiCalendarItem(BangumiCalendarItem item) {
    return MobileDetailScreen(
      sources: const [],
      title: item.title,
      poster: item.poster,
      year: item.year ?? '',
      bangumiId: item.id,
      bangumiRate: item.rate,
      searchOnLoad: true,
    );
  }

  factory MobileDetailScreen.fromFavorite(Favorite favorite) {
    return MobileDetailScreen(
      sources: [
        SourceOption(
          source: favorite.source,
          sourceName: favorite.sourceName.isNotEmpty
              ? favorite.sourceName
              : favorite.source,
          id: favorite.id,
          title: favorite.title,
          poster: favorite.cover.isNotEmpty ? favorite.cover : null,
          year: '',
          doubanId: favorite.doubanId != null
              ? int.tryParse(favorite.doubanId!)
              : null,
        ),
      ],
      title: favorite.title,
      poster: favorite.cover.isNotEmpty ? favorite.cover : null,
      year: '',
      doubanId: favorite.doubanId != null
          ? int.tryParse(favorite.doubanId!)
          : null,
      searchOnLoad: true,
    );
  }

  factory MobileDetailScreen.fromPlayRecord(models.PlayRecord record) {
    // 🔴🔴🔴 2026-11-04（1.4.2 四轮修正）：**本地视频记录不能走详情页**。
    //
    // 【真机实锤：hilog 2026-11-04 22:48:02】
    //   本地视频记录点「继续播放」后，日志出现：
    //     GET .../api/favorites?key=__local_video__%2B%2Fdata%2Fstorage%2F...
    //     GET .../api/search?q=VID_20261103_202715.mp4
    //     [SourceSearch] 开始搜索: title=VID_20261103_202715.mp4, exactMatch=true
    //   ⇒ 详情页拿本地视频的**文件名**去搜站源
    //   （`searchOnLoad: true` ⇒ 进页面自动搜）
    //   ⇒ 必然搜不到 ⇒ 用户看到「错误的详情页」（空白/无播放源）。
    //
    // 【本工厂的兜底】即便某个入口漏判、本地视频记录仍误入详情页，
    //   也**绝不自动搜站源**（`searchOnLoad: false`）——
    //   否则会对着服务器狂刷无意义的搜索请求
    //   （真机日志里同一个 key 的 `/api/favorites` 被重复请求了 6+ 次）。
    //   正确路径是**直接进本地视频播放页**（见
    //   `LocalVideoPlayerScreen.fromPlayRecord`）。
    final isLocalVideo = PlayRecordService.isLocalVideoRecord(record);
    return MobileDetailScreen(
      sources: [
        SourceOption(
          source: record.source,
          sourceName: record.sourceName.isNotEmpty
              ? record.sourceName
              : record.source,
          id: record.id,
          title: record.title,
          poster: record.cover.isNotEmpty ? record.cover : null,
          year: record.year,
          doubanId: record.doubanId != null
              ? int.tryParse(record.doubanId!)
              : null,
        ),
      ],
      title: record.title,
      poster: record.cover.isNotEmpty ? record.cover : null,
      year: record.year,
      doubanId: record.doubanId != null ? int.tryParse(record.doubanId!) : null,
      initialEpisodeIndex: record.index > 0 ? record.index - 1 : 0,
      initialPlayTime: record.playTime,
      playRecord: record,
      // 🔴 本地视频：**不自动搜站源**（文件名搜不到任何站源）。
      searchOnLoad: !isLocalVideo,
    );
  }

  /// 通过标题和年份搜索并进入详情页
  factory MobileDetailScreen.fromTitle({
    required String title,
    String year = '',
    int initialEpisodeIndex = 0,
    int initialPlayTime = 0,
  }) {
    return MobileDetailScreen(
      sources: const [],
      title: title,
      year: year,
      initialEpisodeIndex: initialEpisodeIndex,
      initialPlayTime: initialPlayTime,
      searchOnLoad: true,
    );
  }

  @override
  State<MobileDetailScreen> createState() => _MobileDetailScreenState();
}

class _MobileDetailScreenState extends State<MobileDetailScreen> {
  /// 🔴🔴🔴 2026-12-02：预览区**一页**的集数（2 行 × 5 列 = 10 集）与列数。
  ///   页与页横向滑动 ⇒ 用户不点弹窗也能一路滑到最后一集。
  ///   （定义在 [episode_locate.dart]，与测试共用同一份，避免两处漂移。）
  static const int _kEpisodePreviewPageSize = kEpisodePreviewPageSize;

  /// 预览区/弹窗网格的列数（5 列）。
  static const int _kEpisodePreviewColumns = kEpisodePreviewColumns;

  /// 预览区单行集数格的高度（与格宽同尺寸，圆角方块）。
  static const double _kEpisodePreviewRowHeight = 52;

  /// 「查看更多」弹窗里每**书签分组**的集数（100 集 ⇒ 标签 1-100 / 100-200）。
  static const int _kEpisodeGroupSize = 100;

  /// 🔴🔴🔴 2026-12-02：详情页下半区的**书签页签**。
  ///
  /// 【用户要求（2026-12-02）】
  ///   「播放按钮与选集之间的视频简介等信息采用与选集**并列的书签**显示选择
  ///   （简介），**点击才会显示**。」
  ///   ⇒ 原来「播放按钮 ↔ 选集」之间那一大块（简介、导演、编剧、主演、
  ///     首播、制片国家/语言、类型）不再直接铺在页面上，
  ///     而是收进「简介」页签，与「选集」并列。
  ///
  /// 【默认页签】选集（0）—— 详情页的主要动作是选集看剧。
  /// 【为什么不做成自动切换】用户明确说「点击才会显示」。
  int _detailTabIndex = 0;

  /// 页签标题（与 [_buildDetailTabs] 的顺序严格一致）。
  static const List<String> _kDetailTabs = ['选集', '简介'];

  bool _detailLoading = true;
  bool _doubanLoading = true;
  bool _speedTesting = false;
  bool _hasSpeedTested = false;
  String _speedTestProgress = '';
  bool _searchingSources = false;
  bool _pendingSpeedTestRestart = false;
  bool _isBangumiFallback = false;
  String? _error;
  VideoDetail? _videoDetail;
  DoubanMovieDetails? _doubanDetails;
  String? _doubanSearchRate;

  /// 视频详情请求序号，用于在用户手动切换源后丢弃旧源的异步响应，
  /// 避免界面仍显示已放弃源的数据。
  int _videoDetailRequestId = 0;

  int _selectedEpisodeIndex = 0;
  bool _episodeSortAscending = true;
  int _selectedSourceIndex = 0;

  // 仅当用户主动手动切换源时为 true，用于区分“自动选中记录源”和“用户手动切源”。
  bool _sourceSwitchedByUser = false;

  /// 从搜索页点进来时，记录用户点击的源 key，确保搜索/合并其他源后仍优先选中该源。
  String? _initialSelectedSourceKey;

  bool _isFavorite = false;
  bool _fuzzySearchEnabled = false;
  PlayerBackendType _playerBackend = PlayerBackendFactory.platformDefault;
  bool _autoSpeedTestEnabled = true;
  late List<SourceOption> _sources;
  models.PlayRecord? _playRecord;

  bool _summaryExpanded = false;

  VideoPlayerBackend? _previewBackend;
  final List<StreamSubscription> _previewSubscriptions = [];
  final ScrollController _scrollController = ScrollController();
  // 🔴 2026-12-02：删除 `_episodeKeys`（GlobalKey 复用导致 Duplicate GlobalKey，
  //   打开「查看更多」弹窗时页面集数区会重建刷新）。改用带作用域的 ValueKey。

  /// 🔴🔴🔴 2026-12-02：详情页预览区（横向集数列表）的滚动控制器。
  ///
  /// 【为什么需要】有播放记录时，详情页打开就应该**自动定位到续播的那一集**，
  ///   否则用户看到的是「第 1 集」，得自己横向滑几百格才能找到上次看的位置。
  ///   横向列表要定位到第 N 集，必须靠控制器 `jumpTo`（不能用 GlobalKey，
  ///   那正是上一轮 Duplicate GlobalKey 的来源）。
  final ScrollController _episodePreviewScrollController =
      ScrollController();

  /// 预览区每格的**逻辑宽度**（格宽 + 间距），用于把集号换算成滚动偏移。
  /// 由 [LayoutBuilder] 在布局时写入。
  double _episodePreviewStride = 0;

  /// 🔴🔴🔴 2026-12-02：选集弹窗内网格的滚动控制器（用于定位到续播集）。
  final ScrollController _episodeSheetScrollController = ScrollController();

  /// 选集弹窗内网格每格的**逻辑宽度**（格宽 + 间距），用于换算滚动偏移。
  double _episodeSheetStride = 0;

  /// 🔴🔴🔴 2026-12-02：**待定位的集号**（预览区）。
  ///
  /// 【为什么需要】播放记录是**异步**加载的 ⇒ 详情页首次 build 时
  ///   `_selectedEpisodeIndex` 还是 0 ⇒ 那一次定位的目标是错的（第 1 集）。
  /// ⇒ 播放记录到位后（`_applyPlayRecordSelection`）用它重新定位。
  int? _pendingPreviewLocateEpisode;

  /// 预览区定位的**重试计数**（防止无限重试）。
  int _previewLocateRetry = 0;

  /// 🔴🔴🔴 2026-12-02：预览区是否**已经完成过一次自动定位**。
  ///
  /// 【为什么需要】`_buildEpisodes` 每次 build 都会触发一次定位回调。
  ///   若定位已经成功过，之后用户手动横向滑动（页面状态变化 → 重建）时，
  ///   又会被拉回续播集 ⇒ 「与用户手动滑动打架」。
  /// ⇒ 定位成功后置位；播放记录到位后（`_relocatePreviewToResumeEpisode`）
  ///   才复位并允许重新定位一次。
  bool _previewLocateDone = false;

  /// 🔴🔴🔴 2026-12-02：预览区定位的**重试上限**。
  ///
  /// 【为什么是 5 帧】ListView 的 `maxScrollExtent` 在首次布局后即可用
  ///   （实测 1~2 帧）；给 5 帧余量足够覆盖「异步播放记录 + 布局」两个因素。
  static const int _kPreviewLocateMaxRetry = 5;

  // 🔴🔴🔴 2026-12-02：**横屏布局**（两栏）的选集网格。

  /// 🔴🔴🔴 2026-12-02：横屏右栏「选集」的**竖向多行网格**滚动控制器。
  ///
  /// 【与竖屏预览区的区别】
  ///   · 竖屏预览区 = 横向分页（一页 5 集，横向滑动）；
  ///   · 横屏右栏   = 竖向网格（多行，**纵向滑动**）——
  ///     用户 2026-12-02 明确要求「选集采用多行显示，竖向滑动」。
  final ScrollController _landscapeGridScrollController = ScrollController();

  /// 🔴🔴🔴 2026-12-02：横屏**左栏**的纵向滚动控制器。
  ///
  /// 【为什么要独立的】竖屏整页用的是 [_scrollController]；
  ///   同一个 ScrollController 挂到两个不同滚动视图上会抛
  ///   "ScrollController attached to multiple scroll views"，
  ///   且旋转屏幕时残留的滚动位置也不对 ⇒ 独立一个。
  final ScrollController _landscapeScrollController = ScrollController();

  /// 横屏网格每格的**逻辑高度**（格高 + 行间距），用于把集号换算成纵向偏移。
  /// 由 [LayoutBuilder] 在布局时写入。
  double _landscapeGridStride = 0;

  /// 横屏网格的**列数**（由右栏宽度自适应算出）。
  /// 用于把集号换算成行号。
  int _landscapeGridColumns = 3;

  /// 🔴🔴🔴 2026-12-02：横屏网格是否**已经完成过一次自动定位**。
  ///
  /// 【为什么独立于 [_previewLocateDone]]】横屏与竖屏是**两套布局**，
  ///   各自的滚动容器独立 ⇒ 定位状态也必须独立；
  ///   且旋转屏幕会重建布局 ⇒ 需要能重新定位一次。
  bool _landscapeLocateDone = false;

  /// 🔴🔴🔴 2026-12-02：把预览区（横向两行集数）**定位到指定集**。
  ///
  /// 【为什么按页定位】预览区是「一页 10 集（2 行 × 5 列）」的横向分页列表，
  ///   续播集可能落在任意一页 ⇒ 目标偏移 = 该集所在页的页号 × 页宽。
  ///
  /// 【为什么用 displayIndices 反查】列表按 [_episodeSortAscending] 排序，
  ///   屏幕上第 N 格未必是第 N 集（倒序时完全相反）⇒ 必须先在**显示序**里
  ///   找到该集的位置，再换算成页号。
  ///
  /// 【幂等】已定位到同一页则直接返回，避免用户手动滑动后被反复拉回。
  void _scrollPreviewToEpisode(int originalIndex, List<int> displayIndices) {
    if (!mounted) return;
    // 🔴🔴🔴 2026-12-02：**诊断日志**（定位失败时能一眼看出卡在哪一步）。
    if (!_episodePreviewScrollController.hasClients) {
      debugPrint(
        '[预览定位] ✗ 控制器未挂载 ⇒ 定位无法执行（集=$originalIndex）',
      );
      return;
    }
    final target = episodePreviewScrollOffset(
      displayIndices: displayIndices,
      originalIndex: originalIndex,
      stride: _episodePreviewStride,
    );
    if (target == null) {
      debugPrint(
        '[预览定位] ✗ 换算不出目标（集=$originalIndex，'
        'stride=$_episodePreviewStride，显示位置='
        '${episodeDisplayPosition(displayIndices, originalIndex)}）',
      );
      return;
    }
    final max = _episodePreviewScrollController.position.maxScrollExtent;
    // 🔴🔴🔴 2026-12-02：**滚动范围还没算出来时不能跳**。
    //
    //   真机反馈「预览集数未定位到续播集」——根因有二：
    //   ① post-frame 回调执行时，`maxScrollExtent` 仍可能是 **0**
    //      （ListView 的 itemExtent 布局尚未完成）⇒ `clamp(0, 0)` = 0
    //      ⇒ `jumpTo(0)` ⇒ **看起来完全没定位**；
    //   ② 播放记录是**异步**加载的 ⇒ 首次 build 时 `_selectedEpisodeIndex`
    //      还是 0 ⇒ 那一次定位的目标就是第 1 集（错的）。
    //
    //   ⇒ ① 用「滚动范围为 0 ⇒ 放弃本次，下一帧重试」；
    //     ② 由 [_pendingPreviewLocateEpisode] 记住「要定位哪一集」，
    //        等播放记录到位（`_applyPlayRecordSelection`）后再触发。
    if (max <= 0) {
      debugPrint('[预览定位] … 滚动范围未就绪（max=$max），第 $_previewLocateRetry 次重试');
      _pendingPreviewLocateEpisode = originalIndex;
      _schedulePreviewLocateRetry(displayIndices);
      return;
    }
    final clamped = target.clamp(0.0, max);
    // 已在目标页的**可视范围内** ⇒ 不动（避免与用户手动滑动打架）。
    //
    // 🔴🔴🔴 2026-12-02：判据从「目标点落在 [offset, offset+viewport-stride]」
    //   改为「目标点落在视口内」。
    //
    // 【为什么必须改】原判据的区间长度 = viewport − stride，而
    //   stride = pageWidth = **恰好等于 maxWidth**（5 格 + 4 间距正好铺满），
    //   viewport = maxWidth − 2×AppSpacing.lg ⇒ 区间长度 = **负数**
    //   ⇒ 判定恒为「不可见」⇒ 每次 build 都会 jumpTo 把用户拉回。
    //   改成「目标起点在视口内」后：跳到目标页后 offset == clamped
    //   ⇒ 判定为可见 ⇒ 幂等，不会与用户手动滑动打架。
    final viewport = _episodePreviewScrollController.position.viewportDimension;
    final visible = clamped >= _episodePreviewScrollController.offset &&
        clamped < _episodePreviewScrollController.offset + viewport;
    if (visible) {
      _previewLocateDone = true;
      debugPrint(
        '[预览定位] ✓ 目标已可视（集=$originalIndex，页='
        '${episodePreviewPageOf(displayIndices, originalIndex)}，offset='
        '${_episodePreviewScrollController.offset.toStringAsFixed(1)}）',
      );
      _pendingPreviewLocateEpisode = null;
      return;
    }
    _episodePreviewScrollController.jumpTo(clamped);
    _previewLocateDone = true;
    debugPrint(
      '[预览定位] ✓ 已跳转（集=$originalIndex，页='
      '${episodePreviewPageOf(displayIndices, originalIndex)}，'
      '${_episodePreviewScrollController.offset.toStringAsFixed(1)} → '
      '${clamped.toStringAsFixed(1)}）',
    );
    _pendingPreviewLocateEpisode = null;
  }

  /// 🔴🔴🔴 2026-12-02：预览区定位**重试**（滚动范围还没算出来时）。
  void _schedulePreviewLocateRetry(List<int> displayIndices) {
    if (_previewLocateRetry >= _kPreviewLocateMaxRetry) return;
    _previewLocateRetry++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _pendingPreviewLocateEpisode;
      if (!mounted || target == null) return;
      _scrollPreviewToEpisode(target, displayIndices);
    });
  }

  /// 🔴🔴🔴 2026-12-02：播放记录到位后**重新触发**预览区定位。
  ///
  /// 【为什么】见 [_pendingPreviewLocateEpisode] 的说明 ——
  ///   播放记录异步到达时，首次 build 的定位目标是错的（第 1 集）。
  void _relocatePreviewToResumeEpisode() {
    if (_videoDetail == null) return;
    final detail = _videoDetail!;
    if (detail.episodes.isEmpty) return;
    final titles = detail.episodesTitles.isNotEmpty
        ? detail.episodesTitles
        : List.generate(detail.episodes.length, (i) => '第${i + 1}集');
    final displayIndices = _episodeSortAscending
        ? List<int>.generate(detail.episodes.length, (i) => i)
        : List<int>.generate(detail.episodes.length, (i) => i).reversed.toList();
    // 重置重试计数（新一轮定位）。
    _previewLocateRetry = 0;
    // 🔴🔴🔴 2026-12-02：允许本轮重新定位
    //   （首次 build 那次定位的目标是「第 1 集」，错的）。
    _previewLocateDone = false;
    _pendingPreviewLocateEpisode = _selectedEpisodeIndex;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollPreviewToEpisode(_selectedEpisodeIndex, displayIndices);
    });
    // 抑制未使用变量告警（titles 仅用于保证签名一致，实际由 _buildEpisodes 负责）。
    assert(titles.length == detail.episodes.length);
  }

  /// 🔴🔴🔴 2026-12-02：把选集**弹窗**的网格定位到指定集。
  ///
  /// 【偏移换算】弹窗网格固定 5 列 ⇒ 该集所在行 = 它在组内的位置 ~/ 5；
  ///   纵向偏移 = 行号 × (格高 + 行间距)。格高 = 格宽（正方形）。
  void _scrollSheetToEpisode(int originalIndex, List<int> groupIndices) {
    if (!mounted) return;
    if (!_episodeSheetScrollController.hasClients) return;
    final target = episodeSheetScrollOffset(
      groupIndices: groupIndices,
      originalIndex: originalIndex,
      stride: _episodeSheetStride,
    );
    if (target == null) return;
    final max = _episodeSheetScrollController.position.maxScrollExtent;
    final clamped = target.clamp(0.0, max);
    if ((_episodeSheetScrollController.offset - clamped).abs() <
        _episodeSheetStride / 2) {
      return;
    }
    _episodeSheetScrollController.jumpTo(clamped);
  }

  /// 🔴🔴🔴 2026-12-02：把**横屏右栏**的竖向选集网格定位到指定集。
  ///
  /// 【与竖屏预览区的差别】
  ///   · 竖屏：横向分页，偏移 = 页号 × 页宽（横向滑动）；
  ///   · 横屏：竖向多行网格，偏移 = 行号 × (格高 + 行距)（**纵向滑动**）。
  ///
  /// 【幂等】已在可视范围内则不动，避免与用户手动滑动打架。
  void _scrollLandscapeGridToEpisode(
    int originalIndex,
    List<int> displayIndices, {
    required int columns,
  }) {
    if (!mounted) return;
    if (!_landscapeGridScrollController.hasClients) {
      debugPrint('[横屏选集定位] ✗ 控制器未挂载（集=$originalIndex）');
      return;
    }
    final target = episodeGridScrollOffset(
      displayIndices: displayIndices,
      originalIndex: originalIndex,
      columns: columns,
      stride: _landscapeGridStride,
    );
    if (target == null) {
      debugPrint(
        '[横屏选集定位] ✗ 换算不出目标（集=$originalIndex，'
        '列数=$columns，stride=$_landscapeGridStride）',
      );
      return;
    }
    final max = _landscapeGridScrollController.position.maxScrollExtent;
    if (max <= 0) {
      debugPrint('[横屏选集定位] … 滚动范围未就绪（max=$max）');
      return;
    }
    final clamped = target.clamp(0.0, max);
    final viewport = _landscapeGridScrollController.position.viewportDimension;
    final visible = clamped >= _landscapeGridScrollController.offset &&
        clamped < _landscapeGridScrollController.offset + viewport;
    if (visible) {
      _landscapeLocateDone = true;
      debugPrint(
        '[横屏选集定位] ✓ 目标已可视（集=$originalIndex，'
        'offset=${_landscapeGridScrollController.offset.toStringAsFixed(1)}）',
      );
      return;
    }
    _landscapeGridScrollController.jumpTo(clamped);
    _landscapeLocateDone = true;
    debugPrint(
      '[横屏选集定位] ✓ 已跳转（集=$originalIndex，'
      '${_landscapeGridScrollController.offset.toStringAsFixed(1)} → '
      '${clamped.toStringAsFixed(1)}）',
    );
  }

  /// 与播放页共享源列表，进入全屏播放后搜索/测速仍会继续，
  /// 新源可实时同步到播放页的换源列表。
  final ValueNotifier<List<SourceOption>> _sourcesNotifier = ValueNotifier([]);

  SourceOption get _currentSource {
    if (_sources.isEmpty) {
      return const SourceOption(source: '', sourceName: '', id: '', title: '');
    }
    return _sources[_selectedSourceIndex];
  }

  /// 无播放记录时，播放按钮是否可点击。
  /// 搜索源中不可点击；自动测速开启时，测速中或多源未完成测速也不可点击。
  /// 自动测速关闭后，即使手动测速中也可进入播放，测速在后台继续。
  bool get _canPlayWithoutRecord {
    if (_searchingSources) return false;
    if (_autoSpeedTestEnabled && _speedTesting) return false;
    if (_autoSpeedTestEnabled && _sources.length >= 2 && !_hasSpeedTested) {
      return false;
    }
    return true;
  }

  /// 无播放记录时，播放按钮显示的文案。
  String get _playButtonTextWithoutRecord {
    if (_searchingSources) return '搜索源中';
    if (_autoSpeedTestEnabled && _speedTesting) return _speedTestProgress;
    if (_autoSpeedTestEnabled && _sources.length >= 2 && !_hasSpeedTested) {
      return '测速中';
    }
    return '播放';
  }

  @override
  void initState() {
    super.initState();
    // 先直接展示传入的源，避免在路由转场期间做繁重的同步过滤导致灰屏/卡顿。
    _sources = widget.sources;
    _sourcesNotifier.value = List.unmodifiable(_sources);
    _selectedEpisodeIndex = widget.initialEpisodeIndex;
    _selectedSourceIndex = widget.initialSourceIndex.clamp(
      0,
      _sources.isEmpty ? 0 : _sources.length - 1,
    );
    if (_sources.isNotEmpty &&
        _selectedSourceIndex < _sources.length) {
      final s = _sources[_selectedSourceIndex];
      _initialSelectedSourceKey = '${s.source}+${s.id}';
    }
    _playRecord = widget.playRecord;

    // 🔴🔴 2026-11-04（1.4.2 F1 修正）：详情页首段预取**延后**到「选源确定」之后。
    //
    // 【为什么延后】预取的**对象必须与起播的对象逐项相同**
    //   （源 / ID / 集数 / 后端），否则：
    //   ① AdFilterEngine 的短期解析缓存 key 不同 ⇒ 不命中；
    //   ② setPlaylist 走「内容变了」分支 ⇒ [_clearPrefetchCache]
    //      把预热的分片字节**全清掉** ⇒ 预取不仅白做，还额外浪费一份流量。
    //
    //   真机 hilog 2026-11-04 17:43~17:45 实锤：预取用的是**播放记录里的源**
    //   （jszyapi.com/66457 + mpv），而用户实际起播的是**详情页选中的源**
    //   （bfzy.tv/161262 + avplayer）⇒ 预取彻底白做（用户实报「预取没生效」）。
    //
    //   initState 这一刻源列表还没定（要等搜索 + 测速），
    //   所以改为在**选源确定后**调 [_precacheForActualStart]。
    //
    //   搜索/收藏/推荐等入口没有播放记录 ⇒ 不发起任何预取请求。
    // 首帧渲染后再过滤源并加载数据，让详情页先显示出来。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _filterSources();
      if (!mounted) return;
      if (_playRecord != null) {
        setState(() => _applyPlayRecordSelection());
      }
      _loadData();
    });
  }

  /// 过滤掉与影片标题不精确匹配的源，避免传入的模糊结果污染列表。
  /// 从搜索页点选的源始终保留，避免被精确匹配过滤掉导致无法选中。
  void _filterSources() {
    if (widget.sources.isEmpty || widget.title.isEmpty) return;
    final variants = SearchService.generateSearchVariants(widget.title);
    final filtered = widget.sources
        .where(
          (s) => SearchService.isExactTitleMatch(
            s.title,
            widget.title,
            variants: variants,
          ),
        )
        .toList();
    // 保留搜索页点选的初始源
    if (_initialSelectedSourceKey != null &&
        !filtered.any(
          (s) => '${s.source}+${s.id}' == _initialSelectedSourceKey,
        )) {
      final initialSource = widget.sources.firstWhere(
        (s) => '${s.source}+${s.id}' == _initialSelectedSourceKey,
      );
      filtered.insert(0, initialSource);
    }
    if (!mounted) return;
    setState(() {
      _sources = filtered;
      _sourcesNotifier.value = List.unmodifiable(_sources);
      _selectedSourceIndex = _selectedSourceIndex.clamp(
        0,
        _sources.isEmpty ? 0 : _sources.length - 1,
      );
    });
  }

  /// 按标题查询是否有播放记录。
  /// [force] 为 true 时，即使已有记录也会重新查询，用于从播放页返回后刷新。
  /// [applySelection] 为 true 时，查询到记录后自动选中记录中的源。
  /// [localOnly] 为 true 时只读本地，避免远程请求阻塞 UI。
  Future<void> _loadPlayRecord({
    bool force = false,
    bool applySelection = false,
    bool localOnly = false,
  }) async {
    if (_playRecord != null && !force) return;
    // 收集可能的标题：Bangumi 标题、源标题、视频详情标题可能不一致，
    // 播放记录保存的是视频源标题，所以要用多个候选标题去匹配。
    final candidateTitles = <String>{widget.title};
    if (_videoDetail != null && _videoDetail!.title.isNotEmpty) {
      candidateTitles.add(_videoDetail!.title);
    }
    if (_currentSource.title.isNotEmpty) {
      candidateTitles.add(_currentSource.title);
    }
    if (_doubanDetails != null && _doubanDetails!.title.isNotEmpty) {
      candidateTitles.add(_doubanDetails!.title);
    }
    try {
      final record = await PlayRecordService.findByTitles(
        candidateTitles.toList(),
        year: widget.year,
        localOnly: localOnly,
      );
      if (mounted) {
        setState(() {
          _playRecord = record;
          if (applySelection && record != null) {
            _applyPlayRecordSelection();
          }
        });
        // 播放记录加载完成后，若尚未开始测速则触发一次，确保原始源被优先测速。
        if (record != null && _sources.length >= 2) {
          _maybeStartSpeedTest();
        }
      }
    } catch (e) {
      debugPrint('查询播放记录失败: $e');
    }
  }

  /// 根据当前 [_playRecord] 选中对应源与集数。
  /// 若用户已手动切换源，则不再覆盖当前源，仅同步集数。
  void _applyPlayRecordSelection() {
    final record = _playRecord;
    if (record == null || _sources.isEmpty) return;
    if (!_sourceSwitchedByUser) {
      final index = _sources.indexWhere(
        (s) => s.source == record.source && s.id == record.id,
      );
      if (index >= 0) {
        _selectedSourceIndex = index;
      }
    }
    // 同步播放记录中的集数（转换为 0-based 索引）
    final episodeIndex = record.index > 0 ? record.index - 1 : 0;
    final detail = _videoDetail;
    if (detail != null && episodeIndex < detail.episodes.length) {
      _selectedEpisodeIndex = episodeIndex;
    } else if (detail == null) {
      // 详情尚未加载完成时先暂存，后续加载后再应用
      _selectedEpisodeIndex = episodeIndex;
    }
    // 🔴🔴🔴 2026-12-02：选集**定位到续播集**。
    //
    // 【为什么必须在这里触发】播放记录是异步加载的 ⇒ 详情页首次 build 时
    //   `_selectedEpisodeIndex` 还是 0 ⇒ 预览区的首次定位目标是「第 1 集」
    //   （错的）⇒ 用户看到的就是「没定位到续播集」。
    // ⇒ 播放记录一到位就重新定位一次。
    _relocatePreviewToResumeEpisode();
  }

  @override
  void dispose() {
    _disposePreviewPlayer();
    _scrollController.dispose();
    _episodePreviewScrollController.dispose();
    _episodeSheetScrollController.dispose();
    _landscapeGridScrollController.dispose();
    _landscapeScrollController.dispose();
    _sourcesNotifier.dispose();
    super.dispose();
  }

  /// 从年份字符串中提取 4 位数字年份。
  String? _extractYear(String year) {
    final match = RegExp(r'\d{4}').firstMatch(year);
    return match?.group(0);
  }

  /// 判断结果年份是否与请求年份匹配；请求年份为空或无法解析时视为匹配。
  bool _yearMatches(String resultYear, String requestedYear) {
    if (requestedYear.isEmpty) return true;
    final requested = _extractYear(requestedYear);
    if (requested == null || requested.isEmpty) return true;
    final result = _extractYear(resultYear);
    return result == requested;
  }

  Future<void> _loadFavoriteStatus({bool localOnly = false}) async {
    final source = _currentSource.source;
    final id = _currentSource.id;
    if (source.isEmpty || id.isEmpty) return;

    bool isFavorite;
    if (localOnly) {
      isFavorite = await local.LocalStorageService.isFavorite(source, id);
    } else {
      final key = '$source+$id';
      isFavorite = await LunaTVService.isFavorite(key);
      // 同步远程状态到本地
      if (isFavorite) {
        final record = local.FavoriteRecord(
          source: source,
          id: id,
          title: widget.title,
          posterUrl: _doubanDetails?.poster ?? widget.poster,
          year: widget.year,
          doubanId: widget.doubanId?.toString() ?? _doubanDetails?.id,
          createdAt: DateTime.now(),
        );
        await local.LocalStorageService.addFavorite(record);
      } else {
        await local.LocalStorageService.removeFavorite(source, id);
      }
    }

    if (mounted) {
      setState(() => _isFavorite = isFavorite);
    }
  }

  Future<void> _loadPlayerBackend() async {
    final source = _currentSource.source;
    final id = _currentSource.id;
    // ⚠️ 必须做可用性校验：用户从安卓版恢复的历史设置里可能存着 `exo`，
    // 而鸿蒙只有 avplayer/mpv 两个后端。此前直接 setState 原始值，导致详情页把 exo
    // 传给播放页 → 设置页/切换弹窗错误显示「ExoPlayer」且点选无效
    // （PlayerBackendFactory.create 实际仍回落 avplayer，UI 与实际不一致）。
    // 与 PlayerBackendFactory.createDefault/createForVideo 的纠正逻辑保持一致。
    if (source.isEmpty || id.isEmpty) {
      final defaultBackend = await UserDataService.getPlayerBackend();
      final effective = PlayerBackendFactory.availableBackends
              .contains(defaultBackend)
          ? defaultBackend
          : PlayerBackendFactory.platformDefault;
      if (mounted) {
        setState(() => _playerBackend = effective);
      }
      return;
    }
    // 🔴 2026-11-04（1.4.2）起播后端必须与「详情页首段预取」用**同一个**后端，
    //   否则预取出来的播放列表/分片字节与起播要的逐字节不同 ⇒ 缓存命中不了。
    //   统一走 [PlayBackendResolver]：显式按视频设置 > 播放记录里上次用的后端
    //   > 全局默认 > 平台默认。
    final type = await PlayBackendResolver.resolve(
      source,
      id,
      recordBackendName: _recordBackendNameFor(source, id),
    );
    final effective = PlayerBackendFactory.availableBackends.contains(type)
        ? type
        : PlayerBackendFactory.platformDefault;
    if (mounted) {
      setState(() => _playerBackend = effective);
    }
  }

  /// 取「播放记录里该源该集上次实际使用的后端名」。
  ///
  /// 只有当本页的播放记录与当前 source+id **完全对应**时才采用 ——
  /// 否则可能把别的源的后端套到当前源上。
  String? _recordBackendNameFor(String source, String id) {
    final record = _playRecord;
    if (record == null) return null;
    if (record.source != source || record.id != id) return null;
    return record.playerBackend;
  }

  Future<void> _loadData() async {
    // 读取自动测速开关，用于控制播放按钮是否等待测速完成。
    _autoSpeedTestEnabled = await UserDataService.getAutoSpeedTest();

    if (mounted) {
      setState(() {
        _doubanLoading = true;
        _error = null;
      });
    }

    // 如果没有源或明确要求搜索，提前进入搜索状态，避免先显示"精确匹配无结果"
    final needsSourceSearch =
        widget.title.isNotEmpty && (_sources.isEmpty || widget.searchOnLoad);
    if (needsSourceSearch && mounted) {
      setState(() => _searchingSources = true);
    }

    // 进入详情页立即在后台搜索更多源并触发测速，搜索与下面的播放记录/收藏/详情加载并发执行。
    if (needsSourceSearch) {
      unawaited(_searchSourcesInBackground());
    }

    // 先查询本地播放记录；若存在记录则优先使用记录中的源。
    await _loadPlayRecord(applySelection: true, localOnly: true);
    // 后台同步远程记录与豆瓣海报
    unawaited(_loadPlayRecord(applySelection: true, localOnly: false));

    // 源确定后再加载收藏状态与播放器后端。
    await _loadFavoriteStatus(localOnly: true);
    unawaited(_loadFavoriteStatus(localOnly: false));
    await _loadPlayerBackend();
    // 🔴🔴 2026-11-04（1.4.2 F1 修正）：用户手动切源后，预取要跟着换源。
    unawaited(_precacheForActualStart());

    // 源数量>=2 时立即后台测速，不等详情加载完成。
    _maybeStartSpeedTest();

    final futures = <Future<void>>[];

    if (_currentSource.source.isNotEmpty && _currentSource.id.isNotEmpty) {
      futures.add(_loadVideoDetail());
    } else {
      if (mounted) setState(() => _detailLoading = false);
    }

    // 如果有豆瓣ID、Bangumi ID或需要搜索，加载详情
    if (widget.doubanId != null ||
        widget.bangumiId != null ||
        widget.searchOnLoad ||
        widget.title.isNotEmpty) {
      futures.add(_loadDoubanDetails());
    } else {
      if (mounted) setState(() => _doubanLoading = false);
    }

    if (futures.isEmpty) {
      if (mounted) {
        setState(() {
          _detailLoading = false;
          _doubanLoading = false;
          _error = '缺少视频源信息';
        });
      }
      return;
    }

    await Future.wait(futures);

    // 详情加载完成后再次尝试测速（若源在详情加载期间才达到 2 个且尚未测速）。
    _maybeStartSpeedTest();
  }

  /// 满足条件时在后台启动测速，避免重复启动。
  /// 尊重设置中的“自动测速”开关；手动点击测速按钮不受此开关限制。
  Future<void> _maybeStartSpeedTest({
    bool force = false,
    bool onlyUntested = false,
  }) async {
    if (_sources.length < 2 || _speedTesting) return;
    if (!force && !onlyUntested && _hasSpeedTested) return;
    final enabled = await UserDataService.getAutoSpeedTest();
    if (!enabled) return;
    unawaited(_runSpeedTest(force: force, onlyUntested: onlyUntested));
  }

  /// 提取用于模糊/简化搜索的基准名称：
  /// 1. 去掉括号及其中内容（年份、版本等）。
  /// 2. 去掉常见的语言/版本/质量后缀（如“国语”“HD”“4K”等）。
  /// 3. 取第一个空格或标点（:：-–—）之前的部分。
  String _extractSearchBaseName(String title) {
    var base = title.trim();

    // 去掉括号及其中内容（年份、版本等）
    base = base.replaceAll(RegExp(r'[（(].*?[）)]'), '').trim();

    // 去掉常见的语言/版本/质量后缀
    const suffixes = [
      '国语', '粤语', '日语', '英语', '韩语', '中字', '双语',
      '高清', '超清', '蓝光', 'DVD', 'TV版', '剧场版', 'OVA', 'OAD',
      'HD', 'BD', '4K', '1080P', '720P', '480P', '2160P',
    ];
    var lower = base.toLowerCase();
    for (final suffix in suffixes) {
      if (lower.endsWith(suffix.toLowerCase())) {
        base = base.substring(0, base.length - suffix.length).trim();
        lower = base.toLowerCase();
        break;
      }
    }

    // 按首个空格/标点截取，进一步去掉副标题
    final splitIndex = base.indexOf(RegExp(r'[\s:：\-–—]'));
    if (splitIndex > 0) {
      base = base.substring(0, splitIndex).trim();
    }

    return base;
  }

  /// 后台搜索播放源，搜索到一个即刷新界面，全部完成后加载当前选中源详情。
  /// 海报墙进入默认使用精确匹配；若 [fuzzy] 为 true 则启用模糊匹配。
  Future<void> _searchSourcesInBackground({bool fuzzy = false}) async {
    if (!mounted) return;
    setState(() {
      _searchingSources = true;
      _fuzzySearchEnabled = fuzzy;
    });

    // 使用快速搜索（含变体），不走豆瓣 enrich，避免详情页等待过久。
    // Bangumi 每日放送条目直接使用严格模糊匹配，避免精确模式把带后缀
    // 的源标题（如"名侦探柯南（1996）"）过滤掉。
    final initialExactMatch = widget.bangumiId != null ? false : !fuzzy;
    // 手动模糊搜索时使用影视名基准名（首个空格/标点前），提升命中率
    final searchKeyword = fuzzy
        ? _extractSearchBaseName(widget.title)
        : widget.title;
    debugPrint(
      '[SourceSearch] 开始搜索: title=${widget.title}, keyword=$searchKeyword, year=${widget.year}, '
      'bangumiId=${widget.bangumiId}, exactMatch=$initialExactMatch, fuzzy=$fuzzy',
    );
    final onProgress = (List<SourceOption> sources) {
      _mergeAndUpdateSources(sources, fuzzy: fuzzy, isFinal: false);
    };
    var response = await SearchService.searchSourcesFastWithVariants(
      keyword: searchKeyword,
      exactMatch: initialExactMatch,
      fuzzy: fuzzy,
      onProgress: onProgress,
    );
    debugPrint(
      '[SourceSearch] 首轮结果: success=${response.success}, '
      'count=${response.data?.length ?? 0}, message=${response.message}',
    );

    // 精确模式无结果时，先用原始标题尝试非精确的高相关匹配（包含/开头/高相似），
    // 比直接截断基准名更可能命中带季/篇后缀的具体条目。
    if ((!response.success ||
            response.data == null ||
            response.data!.isEmpty) &&
        !fuzzy &&
        initialExactMatch) {
      debugPrint('[SourceSearch] 精确模式无结果，尝试高相关匹配: $searchKeyword');
      response = await SearchService.searchSourcesFastWithVariants(
        keyword: searchKeyword,
        exactMatch: false,
        fuzzy: false,
        onProgress: onProgress,
      );
      debugPrint(
        '[SourceSearch] 高相关匹配结果: count=${response.data?.length ?? 0}',
      );
    }

    // 若原始标题无结果，尝试用基准名（首个空格/标点前）重试
    if ((!response.success ||
            response.data == null ||
            response.data!.isEmpty) &&
        !fuzzy) {
      final simplified = _extractSearchBaseName(widget.title);
      if (simplified.isNotEmpty && simplified != widget.title) {
        debugPrint('[SourceSearch] 尝试基准名重试: $simplified');
        response = await SearchService.searchSourcesFastWithVariants(
          keyword: simplified,
          exactMatch: true,
          fuzzy: false,
          onProgress: onProgress,
        );
        debugPrint(
          '[SourceSearch] 基准名重试结果: count=${response.data?.length ?? 0}',
        );
      }
    }

    // Bangumi 每日放送条目：精确匹配无结果时自动降级到严格模糊匹配
    //（仅保留包含/高相似结果），避免引入大量不相关源。
    // 若仍无结果，用户可手动点击“尝试模糊搜索”使用更宽松的阈值。
    if ((!response.success ||
            response.data == null ||
            response.data!.isEmpty) &&
        !fuzzy &&
        widget.bangumiId != null) {
      debugPrint('[SourceSearch] Bangumi 首轮无结果，降级严格模糊匹配');
      response = await SearchService.searchSourcesFastWithVariants(
        keyword: widget.title,
        exactMatch: false,
        fuzzy: false,
        onProgress: onProgress,
      );
      debugPrint(
        '[SourceSearch] Bangumi 降级结果: count=${response.data?.length ?? 0}',
      );
    }

    if (response.success &&
        response.data != null &&
        response.data!.isNotEmpty) {
      _mergeAndUpdateSources(response.data!, fuzzy: fuzzy, isFinal: true);
    } else if (mounted) {
      setState(() => _searchingSources = false);
    }
  }

  /// 将搜索到的源与当前 [_sources] 合并并刷新界面。
  /// [isFinal] 为 true 时，会重置搜索状态并尝试加载当前选中源的视频详情。
  void _mergeAndUpdateSources(
    List<SourceOption> searchedSources, {
    required bool fuzzy,
    required bool isFinal,
  }) {
    if (!mounted || searchedSources.isEmpty) {
      if (isFinal && mounted) setState(() => _searchingSources = false);
      return;
    }

    final exactYear = widget.year.isNotEmpty
        ? searchedSources
              .where((s) => _yearMatches(s.year, widget.year))
              .toList()
        : <SourceOption>[];
    final sourcesToUse = exactYear.isNotEmpty ? exactYear : searchedSources;

    // 合并已有源与搜索结果，去重；播放记录对应的原始源优先排在最前
    final originalSource = widget.playRecord != null
        ? '${widget.playRecord!.source}+${widget.playRecord!.id}'
        : null;
    final seen = <String>{};
    final mergedSources = <SourceOption>[];

    // 1. 优先保留原始源或搜索页点选的初始源
    for (final s in _sources) {
      final key = '${s.source}+${s.id}';
      if (key == originalSource || key == _initialSelectedSourceKey) {
        seen.add(key);
        mergedSources.add(s);
        break;
      }
    }

    // 2. 加入搜索结果
    for (final s in sourcesToUse) {
      final key = '${s.source}+${s.id}';
      if (!seen.contains(key)) {
        seen.add(key);
        mergedSources.add(s);
      }
    }

    // 3. 模糊模式下保留其余已有源；精确模式下丢弃不匹配的已有源
    if (fuzzy) {
      for (final s in _sources) {
        final key = '${s.source}+${s.id}';
        if (!seen.contains(key)) {
          seen.add(key);
          mergedSources.add(s);
        }
      }
    }

    // 若用户已手动选源，尽量保留当前选中的源；否则优先使用播放记录源。
    final currentSourceKey =
        _sources.isNotEmpty && _selectedSourceIndex < _sources.length
        ? '${_sources[_selectedSourceIndex].source}+${_sources[_selectedSourceIndex].id}'
        : null;
    var preservedIndex = currentSourceKey != null
        ? mergedSources.indexWhere(
            (s) => '${s.source}+${s.id}' == currentSourceKey,
          )
        : -1;

    // 用户手动选择的源若不在搜索结果中，仍予以保留，避免自动切回记录源。
    if (_sourceSwitchedByUser &&
        currentSourceKey != null &&
        preservedIndex < 0) {
      mergedSources.add(_sources[_selectedSourceIndex]);
      preservedIndex = mergedSources.length - 1;
    }

    setState(() {
      _sources = mergedSources;
      _sourcesNotifier.value = List.unmodifiable(_sources);
      if (_sourceSwitchedByUser && preservedIndex >= 0) {
        _selectedSourceIndex = preservedIndex;
      } else if (originalSource != null) {
        final originalIndex = mergedSources.indexWhere(
          (s) => '${s.source}+${s.id}' == originalSource,
        );
        if (originalIndex >= 0) {
          _selectedSourceIndex = originalIndex;
        } else {
          _selectedSourceIndex = 0;
        }
      } else if (_initialSelectedSourceKey != null) {
        final initialIndex = mergedSources.indexWhere(
          (s) => '${s.source}+${s.id}' == _initialSelectedSourceKey,
        );
        _selectedSourceIndex = initialIndex >= 0 ? initialIndex : 0;
      } else {
        _selectedSourceIndex = 0;
      }
      if (isFinal) _searchingSources = false;
      if (isFinal && _playRecord != null) {
        _applyPlayRecordSelection();
      }
    });
    // 视频详情尚未加载时，自动加载当前选中源
    if (isFinal && _videoDetail == null && _currentSource.source.isNotEmpty) {
      unawaited(_loadVideoDetail());
    }

    // 搜索到源后，用源标题再次尝试匹配播放记录（Bangumi 标题与源标题可能不同）。
    if (isFinal && _playRecord == null) {
      unawaited(_loadPlayRecord(force: true, applySelection: true));
    }

    // 搜索全部完成后，若存在多个源且未测速，执行一次自动测速择优。
    // 有播放记录时也会测速，但不会改变当前选中的源。
    if (isFinal && _sources.length >= 2) {
      unawaited(_maybeStartSpeedTest(force: true));
    }
  }

  /// 手动触发模糊搜索，用于精确匹配无结果时。
  /// 使用与“搜索”分类页一致的 [SearchService.search]（fuzzy: true）逻辑，
  /// 结果经 groupBySource 后合并到当前源列表。
  Future<void> _runFuzzySearch() async {
    if (!mounted) return;
    setState(() {
      _searchingSources = true;
      _fuzzySearchEnabled = true;
    });
    try {
      final response = await SearchService.search(
        keyword: widget.title,
        fuzzy: true,
      );
      if (!mounted) return;
      if (response.success && response.data != null) {
        final sources = SearchService.groupBySource(response.data!);
        _mergeAndUpdateSources(sources, fuzzy: true, isFinal: true);
      } else {
        setState(() => _searchingSources = false);
      }
    } catch (e) {
      debugPrint('手动模糊搜索失败: $e');
      if (mounted) setState(() => _searchingSources = false);
    }
  }

  Future<void> _loadVideoDetail() async {
    final requestId = ++_videoDetailRequestId;
    final reqSource = _currentSource.source;
    final reqId = _currentSource.id;
    final reqTitle = _currentSource.title;

    final response = await LunaTVService.getDetail(
      source: reqSource,
      id: reqId,
      title: reqTitle,
    );

    if (!mounted) return;
    // 若切换源后已有新请求发出，或当前源已变更，则丢弃本次旧响应。
    if (requestId != _videoDetailRequestId) return;
    if (reqSource != _currentSource.source || reqId != _currentSource.id) {
      return;
    }

    if (response.success && response.data != null) {
      final detail = response.data!;
      // 播放记录进入时原始源可能缺少 episodes，这里用详情接口补全，
      // 使其能参与测速并显示速度/分辨率。
      final currentKey = '${_currentSource.source}+${_currentSource.id}';
      final sourceIdx = _sources.indexWhere(
        (s) => '${s.source}+${s.id}' == currentKey,
      );
      var shouldRetest = false;
      if (sourceIdx >= 0 && detail.episodes.isNotEmpty) {
        final old = _sources[sourceIdx];
        if (old.episodes.isEmpty) {
          _sources[sourceIdx] = old.copyWith(episodes: detail.episodes);
          _sourcesNotifier.value = List.unmodifiable(_sources);
          shouldRetest = _sources.length >= 2;
        }
      }

      setState(() {
        _videoDetail = detail;
        _detailLoading = false;
        if (_playRecord != null) {
          _applyPlayRecordSelection();
        }
      });

      if (shouldRetest) {
        // 当前源 episodes 刚补充完整，标记待补测；若正在测速中会在本轮结束后
        // 仅对未测速源补测，避免全部源重测一遍。
        _pendingSpeedTestRestart = true;
      }

      // 视频标题已确定后，用源标题/视频标题再次尝试匹配播放记录。
      if (_playRecord == null) {
        unawaited(_loadPlayRecord(force: true, applySelection: true));
      }
      // 🔴🔴 2026-11-04（1.4.2 F1 修正）：详情就绪后按「实际起播目标」预取。
      unawaited(_precacheForActualStart());
    } else {
      // 详情接口失败时，若当前源已带有搜索返回的剧集/海报，则用它兜底展示，
      // 避免源失效时直接显示错误页面；同时继续等待豆瓣详情作为更优展示。
      final fallbackDetail = _buildFallbackVideoDetail();
      setState(() {
        if (fallbackDetail != null) {
          _videoDetail = fallbackDetail;
        } else {
          _error = response.message ?? '获取视频详情失败';
        }
        _detailLoading = false;
      });
    }
  }

  /// 当 detail 接口失败时，用当前源已有的搜索信息构造一个基础 VideoDetail 用于兜底展示。
  VideoDetail? _buildFallbackVideoDetail() {
    final s = _currentSource;
    if (s.source.isEmpty || s.id.isEmpty) return null;
    final hasEpisodes = s.episodes.isNotEmpty;
    final hasPoster = s.poster != null && s.poster!.isNotEmpty;
    if (!hasEpisodes && !hasPoster) return null;
    return VideoDetail(
      source: s.source,
      sourceName: s.sourceName,
      id: s.id,
      title: s.title.isNotEmpty ? s.title : widget.title,
      poster: s.poster ?? '',
      year: s.year.isNotEmpty ? s.year : widget.year,
      doubanId: s.doubanId,
      episodes: s.episodes,
      episodesTitles: const [],
    );
  }

  Future<void> _loadDoubanDetails() async {
    // Bangumi 每日放送条目：优先用豆瓣详情，豆瓣找不到再回退到 Bangumi
    if (widget.bangumiId != null) {
      DoubanMovieDetails? doubanDetails;
      var isBangumiFallback = false;
      if (widget.title.isNotEmpty) {
        final searchResponse = await DoubanService.search(
          keyword: widget.title,
          limit: 5,
        );
        if (searchResponse.success && searchResponse.data != null) {
          DoubanMovie? bestMatch;
          var bestScore = 0.0;
          for (final candidate in searchResponse.data!) {
            var score = _titleSimilarity(widget.title, candidate.title);
            if (widget.year.isNotEmpty && candidate.year.isNotEmpty) {
              if (widget.year == candidate.year) score += 0.2;
            }
            if (score > bestScore) {
              bestScore = score;
              bestMatch = candidate;
            }
          }
          if (bestMatch != null && bestScore >= 0.6) {
            _doubanSearchRate = bestMatch.rate;
            final detailResponse = await DoubanService.getDetails(
              doubanId: bestMatch.id,
            );
            if (detailResponse.success && detailResponse.data != null) {
              doubanDetails = detailResponse.data;
            }
          }
        }
      }

      if (doubanDetails == null) {
        final response = await BangumiService.fetchSubject(widget.bangumiId!);
        if (response.success && response.data != null) {
          doubanDetails = response.data;
          isBangumiFallback = true;
        }
      }

      if (mounted) {
        setState(() {
          _doubanLoading = false;
          _doubanDetails = doubanDetails;
          _isBangumiFallback = isBangumiFallback;
        });
      }
      return;
    }

    // 普通豆瓣条目
    if (widget.doubanId != null) {
      final response = await DoubanService.getDetails(
        doubanId: widget.doubanId.toString(),
      );
      if (!mounted) return;
      setState(() {
        _doubanLoading = false;
        if (response.success && response.data != null) {
          _doubanDetails = response.data;
        }
      });
      return;
    }

    // 既无 Bangumi ID 也无豆瓣 ID：尝试用标题和年份搜索豆瓣兜底，
    // 使从播放记录/收藏夹等仅有源标题的入口也能展示豆瓣详情页。
    // 先用完整标题，再用基准名（去掉季/集后缀）重试，提高命中率。
    final fallbackTitles = [
      widget.title,
      if (widget.title.isNotEmpty) _extractSearchBaseName(widget.title),
    ].where((t) => t.isNotEmpty).toSet().toList();
    for (final keyword in fallbackTitles) {
      final searchResponse = await DoubanService.search(
        keyword: keyword,
        limit: 5,
      );
      if (searchResponse.success && searchResponse.data != null) {
        DoubanMovie? bestMatch;
        var bestScore = 0.0;
        for (final candidate in searchResponse.data!) {
          var score = _titleSimilarity(widget.title, candidate.title);
          if (widget.year.isNotEmpty && candidate.year.isNotEmpty) {
            if (widget.year == candidate.year) score += 0.2;
          }
          if (score > bestScore) {
            bestScore = score;
            bestMatch = candidate;
          }
        }
        if (bestMatch != null && bestScore >= 0.6) {
          final detailResponse = await DoubanService.getDetails(
            doubanId: bestMatch.id,
          );
          if (mounted) {
            setState(() {
              _doubanLoading = false;
              if (detailResponse.success && detailResponse.data != null) {
                _doubanDetails = detailResponse.data;
              }
            });
          }
          return;
        }
      }
    }
    if (mounted) setState(() => _doubanLoading = false);
  }

  static double _titleSimilarity(String a, String b) {
    String normalize(String s) {
      var result = s.toLowerCase();
      // 将罗马数字/圈数字等特殊数字归一为阿拉伯数字，提升含“Ⅲ”“①”等标题的匹配率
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
      return result.replaceAll(RegExp(r'\s+'), '');
    }

    final na = normalize(a);
    final nb = normalize(b);
    if (na.isEmpty || nb.isEmpty) return 0.0;
    if (na == nb) return 1.0;

    var keywordIndex = 0;
    for (var i = 0; i < nb.length && keywordIndex < na.length; i++) {
      if (nb[i] == na[keywordIndex]) keywordIndex++;
    }
    if (keywordIndex == na.length) return 0.9;

    final matchedChars = na.split('').where(nb.contains).length;
    return matchedChars / na.length;
  }

  void _disposePreviewPlayer() {
    for (final sub in _previewSubscriptions) {
      sub.cancel();
    }
    _previewSubscriptions.clear();
    _previewBackend?.dispose();
    _previewBackend = null;
  }

  Future<void> _onSourceChanged(int index) async {
    if (index < 0 || index >= _sources.length) return;
    if (index == _selectedSourceIndex) return;

    setState(() {
      _selectedSourceIndex = index;

      _sourceSwitchedByUser = true;
      _videoDetail = null;
      _error = null;
      _selectedEpisodeIndex = 0;
      _detailLoading = true;
    });
    await _loadFavoriteStatus(localOnly: true);
    unawaited(_loadFavoriteStatus(localOnly: false));
    await _loadPlayerBackend();
    // 🔴🔴 2026-11-04（1.4.2 F1 修正）：用户手动切源后，预取要跟着换源。
    unawaited(_precacheForActualStart());
    await _loadVideoDetail();
  }

  /// 按测速结果对播放源进行排序。
  /// - 无播放记录：全部按速度降序排列，最快的源放在第一位。
  /// - 有播放记录：记录原始源置顶；测速最快的源（若与记录源不同）放在第二位，
  ///   其余源按速度降序排在后面。
  List<SourceOption> _sortSourcesBySpeed(List<SourceOption> sources) {
    if (sources.length <= 1) return List<SourceOption>.from(sources);

    final record = _playRecord;
    SourceOption? recordSource;
    if (record != null) {
      recordSource = sources.firstWhere(
        (s) => s.source == record.source && s.id == record.id,
        orElse: () =>
            const SourceOption(source: '', sourceName: '', id: '', title: ''),
      );
      if (recordSource.source.isEmpty) recordSource = null;
    }

    /// 可用性：测出真实速度 > 可用但速度未知 > 不可用/未知。
    int _availabilityRank(double? speed) {
      if (speed == null || speed == 0) return 0;
      if (speed == -1.0) return 1;
      return 2;
    }

    /// 分辨率档位：用于保证 1080P 排在 720P/360P 之前。
    int _resolutionRank(String? resolution) {
      switch (resolution) {
        case '4K':
          return 5;
        case '1080P':
          return 4;
        case '720P':
          return 3;
        case '480P':
          return 2;
        case '360P':
          return 1;
        default:
          return 0;
      }
    }

    final others = sources.where((s) => s != recordSource).toList();
    others.sort((a, b) {
      // 先比可用性。
      final aAvail = _availabilityRank(a.speed);
      final bAvail = _availabilityRank(b.speed);
      if (aAvail != bAvail) return bAvail.compareTo(aAvail);

      // 可用性相同再比分辨率档位，避免低清源因速度高排在前面。
      final aRes = _resolutionRank(a.resolution);
      final bRes = _resolutionRank(b.resolution);
      if (aRes != bRes) return bRes.compareTo(aRes);

      // 同分辨率内按真实速度降序。
      final aEffective = a.speed == -1.0 ? 0.0 : (a.speed ?? 0.0);
      final bEffective = b.speed == -1.0 ? 0.0 : (b.speed ?? 0.0);
      return bEffective.compareTo(aEffective);
    });

    if (recordSource != null) {
      return [recordSource, ...others];
    }
    return others;
  }

  Future<void> _runSpeedTest({
    bool force = false,
    bool onlyUntested = false,
  }) async {
    if (_sources.length < 2 || _speedTesting) return;
    if (!force && !onlyUntested && _hasSpeedTested) return;

    setState(() {
      _speedTesting = true;
      _speedTestProgress = '测速中 0/${_sources.length}';
    });

    // 记录当前选中的源标识，测速排序后优先保持不变。
    final previousSourceIndex = _selectedSourceIndex;
    final previousSource = previousSourceIndex >= 0 &&
            previousSourceIndex < _sources.length
        ? _sources[previousSourceIndex]
        : null;
    final previousSourceKey = previousSource != null
        ? '${previousSource.source}+${previousSource.id}'
        : null;

    final tested = await SearchService.speedTestSources(
      _sources,
      playedSourceKey: _playRecord != null
          ? '${_playRecord!.source}+${_playRecord!.id}'
          : (_selectedSourceIndex >= 0 &&
                  _selectedSourceIndex < _sources.length)
              ? '${_sources[_selectedSourceIndex].source}+${_sources[_selectedSourceIndex].id}'
              : null,
      testAllSources: !onlyUntested,
      onlyUntested: onlyUntested,
      onProgressText: (completed, total) {
        if (mounted) {
          setState(() {
            _speedTestProgress = '测速中 $completed/$total';
          });
        }
      },
      onProgress: (sortedSources) {
        if (mounted) {
          setState(() {
            // 测速每完成一个源就回调一次已排序的完整列表，实时刷新 UI。
            // 先记录当前选中的源标识，避免排序后索引错位。
            final currentKey = _selectedSourceIndex >= 0 &&
                    _selectedSourceIndex < _sources.length
                ? '${_sources[_selectedSourceIndex].source}+${_sources[_selectedSourceIndex].id}'
                : null;
            _sources = sortedSources;
            if (currentKey != null &&
                currentKey.isNotEmpty &&
                currentKey != '+') {
              final newIndex = _sources.indexWhere(
                (s) => '${s.source}+${s.id}' == currentKey,
              );
              if (newIndex >= 0) {
                _selectedSourceIndex = newIndex;
              }
            }
            _sourcesNotifier.value = List.unmodifiable(sortedSources);
          });
        }
      },
    );

    if (!mounted) return;

    // 将测速结果合并到当前源列表（避免测速期间源列表被后台搜索更新后，
    // 这里用旧的 sorted 列表覆盖导致新增源丢失或用户手动选择被重置）。
    final testedMap = {
      for (final s in tested) '${s.source}+${s.id}': s,
    };

    setState(() {
      // 排序前先记录当前选中的源标识，避免排序后索引错位。
      final currentSourceKey = _selectedSourceIndex >= 0 &&
              _selectedSourceIndex < _sources.length
          ? '${_sources[_selectedSourceIndex].source}+${_sources[_selectedSourceIndex].id}'
          : previousSourceKey;

      for (var i = 0; i < _sources.length; i++) {
        final key = '${_sources[i].source}+${_sources[i].id}';
        final testedSource = testedMap[key];
        if (testedSource != null) {
          _sources[i] = _sources[i].copyWith(
            speed: testedSource.speed,
            responseTime: testedSource.responseTime,
            resolution: testedSource.resolution ?? _sources[i].resolution,
          );
        }
      }
      _sources = _sortSourcesBySpeed(_sources);
      _sourcesNotifier.value = List.unmodifiable(_sources);
      _speedTesting = false;
      _hasSpeedTested = true;
      _speedTestProgress = '';

      final record = _playRecord;
      final recordIndex = record != null
          ? _sources.indexWhere(
              (s) => s.source == record.source && s.id == record.id,
            )
          : -1;

      // 用户手动切换过源时，测速排序后仍保持用户当前选择的源。
      if (_sourceSwitchedByUser &&
          currentSourceKey != null &&
          currentSourceKey.isNotEmpty &&
          currentSourceKey != '+') {
        final manualIndex = _sources.indexWhere(
          (s) => '${s.source}+${s.id}' == currentSourceKey,
        );
        if (manualIndex >= 0) {
          _selectedSourceIndex = manualIndex;
        } else {
          // 用户手动选择的源若不在当前列表中，仍保留原选择避免被强制切走。
          // 保持当前索引并在安全范围内 clamp。
          _selectedSourceIndex = _selectedSourceIndex.clamp(
            0,
            _sources.isEmpty ? 0 : _sources.length - 1,
          );
        }
      } else if (recordIndex >= 0) {
        _selectedSourceIndex = recordIndex;
      } else {
        _selectedSourceIndex = 0;
      }

      debugPrint(
        '[SourceSelect] speedTest done: userSwitched=$_sourceSwitchedByUser, '
        'currentKey=$currentSourceKey, selectedIndex=$_selectedSourceIndex, '
        'source=${_sources.isNotEmpty ? _sources[_selectedSourceIndex].source : ""}',
      );
      // 🔴🔴 2026-11-04（1.4.2 F1 修正）：测速择优后**选中的源可能变了**
      //   ⇒ 预取必须按新选中的源重做，否则预取的仍是旧源 ⇒ 白做。
      unawaited(_precacheForActualStart());
    });

    // 选中源发生变化时，重新加载对应源的详情与播放器后端。
    final currentSource = _sources[_selectedSourceIndex];
    if (previousSource == null ||
        currentSource.source != previousSource.source ||
        currentSource.id != previousSource.id) {
      setState(() {
        _videoDetail = null;
        _error = null;
        _selectedEpisodeIndex = 0;
        _detailLoading = true;
      });
      await _loadFavoriteStatus(localOnly: true);
      unawaited(_loadFavoriteStatus(localOnly: false));
      await _loadPlayerBackend();
      await _loadVideoDetail();
    }

    // 测速期间若有新源加入或当前源刚补充 episodes，仅对未测速源补测一次，
    // 避免全部源重测一遍。
    if (_pendingSpeedTestRestart) {
      _pendingSpeedTestRestart = false;
      if (mounted && _sources.length >= 2) {
        unawaited(_maybeStartSpeedTest(onlyUntested: true));
      }
    }
  }

  void _toggleFavorite() async {
    final source = _currentSource.source;
    final id = _currentSource.id;
    if (source.isEmpty || id.isEmpty) return;
    final key = '$source+$id';

    // 1. 先按本地状态切换，立即刷新 UI
    final currentlyFavorite = await local.LocalStorageService.isFavorite(
      source,
      id,
    );
    final targetFavorite = !currentlyFavorite;
    final record = local.FavoriteRecord(
      source: source,
      id: id,
      title: widget.title,
      posterUrl: _doubanDetails?.poster ?? widget.poster,
      year: widget.year,
      doubanId: widget.doubanId?.toString() ?? _doubanDetails?.id,
      createdAt: DateTime.now(),
    );
    if (targetFavorite) {
      await local.LocalStorageService.addFavorite(record);
    } else {
      await local.LocalStorageService.removeFavorite(source, id);
    }
    if (mounted) {
      setState(() => _isFavorite = targetFavorite);
    }
    FavoriteRefreshNotifier.instance.notify();

    // 2. 后台同步到 LunaTV 服务器
    unawaited(_syncFavoriteToRemote(key: key, add: targetFavorite));
  }

  Future<void> _syncFavoriteToRemote({
    required String key,
    required bool add,
  }) async {
    try {
      final favorite = Favorite(
        source: _currentSource.source,
        id: _currentSource.id,
        title: widget.title,
        cover: _doubanDetails?.poster ?? widget.poster ?? '',
        sourceName: _currentSource.sourceName,
        doubanId: widget.doubanId?.toString() ?? _doubanDetails?.id,
      );
      if (add) {
        await LunaTVService.addFavorite(key: key, favorite: favorite);
      } else {
        await LunaTVService.deleteFavorite(key);
      }
    } catch (e) {
      debugPrint('同步远程收藏失败: $e');
    }
  }

  /// 🔴🔴 2026-11-04（1.4.2 F1 修正）：按「**实际会起播的目标**」做首段预取。
  ///
  /// 【目标口径】与 [_playEpisode] 起播时用的完全一致：
  ///   · 源  = 当前选中的源（未手动切源时优先播放记录的源）；
  ///   · 集  = 播放记录对应的集（无记录时用当前选中集）；
  ///   · 后端 = [PlayBackendResolver] 解析出来的那个（与起播同源同规则）；
  ///   · 落点 = 播放记录里的播放进度（秒）。
  ///
  /// 【调用时机】① 详情页加载完详情后；② 测速择优完成后（源可能变了）；
  ///   ③ 用户手动切源后。三处都调用一次，去重由 [PrecacheService] 负责。
  Future<void> _precacheForActualStart() async {
    // 🔴 2026-12-04：详情页**预取**（precache）是鸿蒙工程独有的能力，
    //   依赖鸿蒙代理的 `primeStartSegments` / `startAtMs` 等接口，
    //   安卓主工程的代理 API 不同 ⇒ 此处**暂时不启用**，
    //   避免为一个非界面功能引入跨工程耦合。界面本身不受影响。
    return;
    // ignore: dead_code
    final record = _playRecord;
    if (record == null) return;
    if (_sources.isEmpty) return;

    // 源：未手动切源时优先播放记录的源（与 [_playEpisode] 的 continueSourceIndex 同规则）。
    final effectiveIndex = _selectedSourceIndex.clamp(0, _sources.length - 1);
    final recordIndex = _sources.indexWhere(
      (s) => s.source == record.source && s.id == record.id,
    );
    final sourceIndex = (!_sourceSwitchedByUser && recordIndex >= 0)
        ? recordIndex
        : effectiveIndex;
    if (sourceIndex < 0 || sourceIndex >= _sources.length) return;
    final source = _sources[sourceIndex];
    if (source.source.isEmpty || source.id.isEmpty) return;

    // 集：播放记录对应的集（0-based）；无匹配时用当前选中集。
    final episodeIndex = record.index > 0 ? record.index - 1 : 0;

    // 后端：与起播完全同一套判定（见 [_playEpisode] 与 [PlayBackendResolver]）。
    final backend = await PlayBackendResolver.resolve(
      source.source,
      source.id,
      recordBackendName: _recordBackendNameFor(source.source, source.id),
    );

    // 🔴 2026-12-04：预取在安卓版未启用（见方法头注释）。
    // ignore: dead_code
    debugPrint('详情页预取未启用（安卓版暂不支持）: '
        'source=${source.source} id=${source.id} episode=$episodeIndex '
        'backend=$backend');
  }

  /// 查找指定源 ID 在当前源列表中的索引。
  int? _findSourceIndex(String source, String id) {
    final key = '$source+$id';
    final index = _sources.indexWhere((s) => '${s.source}+${s.id}' == key);
    return index >= 0 ? index : null;
  }

  Future<void> _playEpisode(
    int index, {
    int initialPlayTime = 0,
    int? preferredSourceIndex,
  }) async {
    // 若视频详情尚未加载完成，短暂等待（用户点击时详情通常已在后台加载）
    if (_videoDetail == null && _detailLoading) {
      await Future.any([
        Future.doWhile(() async {
          await Future.delayed(const Duration(milliseconds: 100));
          return mounted && _videoDetail == null && _detailLoading;
        }),
        Future.delayed(const Duration(seconds: 8)),
      ]);
    }

    final detail = _videoDetail;
    if (detail == null || detail.episodes.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('播放资源加载中，请稍后再试'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }
    if (index < 0 || index >= detail.episodes.length) return;

    // 播放时优先使用指定的源（如播放记录），否则使用用户当前选中的源。
    // 自动测速择优只在详情页初始化时执行一次，播放时不再调回优选源。
    final sourceIndex = preferredSourceIndex ?? _selectedSourceIndex;

    // 若调用方未显式指定续播位置、且存在与当前集匹配的播放记录，则自动续播。
    // 否则点「剧集列表 / 主播放按钮」入口会忽略记录、从 0 重播，进而误触发
    // 跳过片头（2026-09-24 用户复测：某源未读到续播记录 → 回退重播 → 触发跳过片头）。
    if (initialPlayTime <= 0 && _playRecord != null && (_playRecord!.index - 1) == index) {
      initialPlayTime = _playRecord!.playTime;
    }

    // 🔴 2026-09-28：播放前重新读取一次「本视频实际应使用的后端」，
    // 不要直接沿用状态变量 _playerBackend。
    //
    // 原因：_playerBackend 是异步加载的（见 _loadPlayerBackend，由 setState 更新），
    // 初值是 PlayerBackendFactory.platformDefault。若用户在加载完成前就点播放，
    // 传下去的就是平台默认后端，而**不是设置里真正选的那个**，表现为
    // 「设置里明明选了 AVPlayer，首次进播放页却用别的后端起播」。
    // 实测日志（设备 9CN0223912004329）同一秒读取与使用不一致：
    //     12:18:13 [AdFilterEngine] 去广告开关=true, 后端=PlayerBackendType.avplayer
    //     12:18:14 MobilePlayerScreen 尝试播放 [PlayerBackendType.mpv]
    // 这里按「源+视频」维度同步读一次（与 _loadPlayerBackend 完全同源同规则），
    // 读到的值同时也回写状态，保证 UI 与实际一致。
    final playSource = sourceIndex >= 0 && sourceIndex < _sources.length
        ? _sources[sourceIndex]
        : _currentSource;
    var backendForThisPlay = _playerBackend;
    try {
      // 🔴 2026-11-04（1.4.2）与详情页预取共用同一套后端判定
      //   （见 [PlayBackendResolver]），保证预取与起播是同一个后端。
      final stored = (playSource.source.isEmpty || playSource.id.isEmpty)
          ? await UserDataService.getPlayerBackend()
          : await PlayBackendResolver.resolve(
              playSource.source,
              playSource.id,
              recordBackendName: _recordBackendNameFor(
                playSource.source,
                playSource.id,
              ),
            );
      backendForThisPlay = PlayerBackendFactory.availableBackends.contains(stored)
          ? stored
          : PlayerBackendFactory.platformDefault;
      if (mounted && backendForThisPlay != _playerBackend) {
        setState(() => _playerBackend = backendForThisPlay);
      }
    } catch (_) {
      // 读取失败时沿用当前状态值，不因设置读取异常而阻断播放。
    }

    // 🔴🔴 2026-11-30：**先**请求 120Hz 合成，再进播放页。
    //   顺序很关键：mpv 视图是在播放页构建时才创建的，它的 vsync 栅格
    //   在创建那一刻就定下来（原生侧读同一个「视频刷新率开关」）。
    //   若在 mpv 视图创建之后才置位，就会出现「mpv 栅格 60Hz / 合成器 120Hz」
    //   的单边错位（2026-10-28 那次 A/V 失同步的同类问题）。
    await VideoRefreshRate.enable();

    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobilePlayerScreen(
          videoDetail: detail,
          episodeIndex: index,
          sources: _sources,
          sourcesNotifier: _sourcesNotifier,
          initialSourceIndex: sourceIndex,
          playerBackend: backendForThisPlay,
          initialPositionMs: initialPlayTime * 1000,
        ),
      ),
    );

    // 从播放页返回后异步刷新播放记录：先读本地立即更新 UI，再在后台同步远程/海报
    if (mounted) {
      unawaited(
        _loadPlayRecord(
          force: true,
          applySelection: true,
          localOnly: true,
        ).then((_) async {
          if (mounted) {
            // 后台再拉取远程记录和豆瓣海报，不阻塞当前页面
            unawaited(
              _loadPlayRecord(
                force: true,
                applySelection: true,
                localOnly: false,
              ),
            );
          }
        }),
      );
    }
  }

  /// 【2026-11-20 视觉打磨】沉浸式 Hero 海报区。
  ///
  /// 【布局】海报作为**满宽背景**（不是居中小图），底部叠加大标题与信息胶囊：
  ///   豆瓣评分（按 [AppColors.ratingColor] 四档配色）/ 年代 / 类型 / 集数。
  ///   渐变遮罩自下而上把海报融入页面背景，使下方内容看起来「浮」在海报之上。
  Widget _buildHeroSection() {
    final screenWidth = MediaQuery.of(context).size.width;
    final screenHeight = MediaQuery.of(context).size.height;
    // Hero 容器高度：视口高度的 ~62%，用于承载标题与胶囊信息层。
    final heroHeight = screenHeight * 0.62;
    // 【2026-11-20】豆瓣海报是竖版，要求**占满屏幕宽度**且**在点击前不显示完**
    //   （沉浸式背景，超出视口下沿被裁掉，滚动后才逐渐看全）。
    //   因此海报实际渲染高度远大于容器高度，用 Stack 溢出裁切实现。
    final posterHeight = screenWidth * 1.55;

    final rating = _doubanDetails?.rate ?? _doubanSearchRate;

    return SizedBox(
      height: heroHeight,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 背景海报（满宽 + 溢出视口下沿，滚动时才看全）
          // 【2026-11-20】点击可打开「完整海报 + 简介 + 选集」沉浸浮层。
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: posterHeight,
            child: GestureDetector(
              onTap: _openPosterDetailSheet,
              child: _buildPoster(),
            ),
          ),
          // 底部渐变：把海报融入页面背景（沉浸感的核心）
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0.0, 0.45, 1.0],
                colors: [
                  const Color(0x66000000),
                  Colors.transparent,
                  AppColors.bgApp,
                ],
              ),
            ),
          ),
          // 左上角悬浮返回按钮（圆形玻璃底，与原型一致）
          Positioned(
            left: AppSpacing.md,
            top: MediaQuery.paddingOf(context).top + AppSpacing.md,
            child: GestureDetector(
              onTap: () => Navigator.of(context).maybePop(),
              child: Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0x66000000),
                  border: Border.all(color: const Color(0x26FFFFFF), width: 0.8),
                ),
                child: const Icon(
                  Icons.arrow_back_ios_new,
                  size: 16,
                  color: Colors.white,
                ),
              ),
            ),
          ),
          // 底部信息层
          Positioned(
            left: AppSpacing.lg,
            right: AppSpacing.lg,
            bottom: AppSpacing.md,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 28,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    height: 1.2,
                    shadows: [
                      Shadow(color: Color(0x66000000), blurRadius: 12),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                // 「豆瓣 9.2」：分数高亮（≥9.0 金黄），「豆瓣」二字弱化。
                if (rating != null && rating.isNotEmpty)
                  _buildRatingLine(rating),
                const SizedBox(height: 4),
                // 「2026 · 剧情 · 悬疑」一行灰字（信息不丢，只是换成弱化排版）。
                if (_heroMetaLine.isNotEmpty)
                  Text(
                    _heroMetaLine,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 13,
                      color: Colors.white.withValues(alpha: 0.78),
                      shadows: const [
                        Shadow(color: Color(0x66000000), blurRadius: 8),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 打开「完整海报 + 简介 + 选集」沉浸浮层。
  ///
  /// 【2026-11-20】新增：点击详情页的沉浸式背景海报即可查看完整海报、
  ///   豆瓣简介与演职信息，并可在浮层内展开/收起选集。
  void _openPosterDetailSheet() {
    final detail = _videoDetail;
    final titles = (detail != null && detail.episodesTitles.isNotEmpty)
        ? detail.episodesTitles
        : (detail != null
              ? List.generate(
                  detail.episodes.length,
                  (i) => '第${i + 1}集',
                )
              : const <String>[]);

    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: const Color(0xB3000000),
        barrierDismissible: true,
        transitionDuration: const Duration(milliseconds: 280),
        pageBuilder: (context, animation, secondaryAnimation) {
          return PosterDetailSheet(
            title: widget.title,
            posterUrl: _doubanDetails?.poster ?? widget.poster ?? '',
            details: _doubanDetails,
            episodeTitles: titles,
            selectedEpisodeIndex: _selectedEpisodeIndex,
            onPlayEpisode: (index) {
              // 先关闭浮层，再起播，避免浮层把播放器页一起 pop 掉。
              Navigator.of(context).pop();
              _playEpisode(index);
            },
          );
        },
        transitionsBuilder: (context, animation, secondary, child) {
          final curved = CurvedAnimation(
            parent: animation,
            curve: Curves.easeOutCubic,
          );
          return FadeTransition(
            opacity: curved,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.06),
                end: Offset.zero,
              ).animate(curved),
              child: child,
            ),
          );
        },
      ),
    );
  }

  /// Hero 区的豆瓣评分行：「豆瓣」弱化 + 分数高亮。
  ///
  /// 【2026-11-30 风格美化】原来是带底色的实心胶囊（跟海报抢眼），
  ///   现在改成效果图那种「弱化标签 + 大号分数」的排版。
  ///   分数配色沿用 [AppColors.ratingColor] 的四档逻辑，≥9.0 用金黄。
  Widget _buildRatingLine(String rating) {
    // 评分颜色统一走 AppColors.ratingColor 的分区色（>=9.0 蓝 / >=8.0 绿 /
    // >=6.0 黄 / <6.0 红），与全应用其它评分徽章一致。
    final Color scoreColor = AppColors.ratingColor(rating);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          '豆瓣',
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: Colors.white.withValues(alpha: 0.85),
            shadows: const [
              Shadow(color: Color(0x66000000), blurRadius: 8),
            ],
          ),
        ),
        const SizedBox(width: 5),
        Text(
          rating,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 17,
            fontWeight: FontWeight.w800,
            color: scoreColor,
            shadows: const [
              Shadow(color: Color(0x66000000), blurRadius: 8),
            ],
          ),
        ),
      ],
    );
  }

  /// 🔴🔴🔴 2026-12-02：**横屏**用的评分行（浅色背景 ⇒ 不能用 Hero 的白字版）。
  ///
  /// 【为什么不能直接复用 [_buildRatingLine]]】那个是给 Hero 海报背景用的
  ///   （白字 + 黑色阴影）⇒ 放到横屏左栏的浅色背景上会看不清。
  Widget _buildLandscapeRatingLine(String rating) {
    final scoreColor = AppColors.ratingColor(rating);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          '豆瓣',
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: AppColors.textSecondary,
          ),
        ),
        const SizedBox(width: 5),
        Text(
          rating,
          style: TextStyle(
            fontFamily: 'NotoSansSC',
            fontSize: 17,
            fontWeight: FontWeight.w800,
            color: scoreColor,
          ),
        ),
      ],
    );
  }

  /// Hero 区标题下方的一行弱化元信息：「2026 · 剧情 · 悬疑 · 共 12 集」。
  String get _heroMetaLine {
    final parts = <String>[];
    if (widget.year.isNotEmpty) parts.add(widget.year);
    final genres = _doubanDetails?.genres ?? [];
    if (genres.isNotEmpty) parts.add(genres.take(3).join(' · '));
    final totalEpisodes = _doubanDetails?.totalEpisodes;
    if (totalEpisodes != null && totalEpisodes > 0) {
      parts.add('共 $totalEpisodes 集');
    }
    return parts.join(' · ');
  }

  // ==========================================================================
  // 🔴🔴🔴 2026-12-02：**横屏两栏布局**
  //
  // 【用户要求（2026-12-02）】
  //   「视频详情页横屏显示布局，原来仍然是竖屏布局，改为两栏布局
  //     视频简介在左边，选集、播放源在右侧，选集采用多行显示，竖向滑动。」
  //
  // 【为什么不能沿用竖屏布局】
  //   竖屏版是「Hero 海报（占屏高 62%）→ 播放按钮 → 页签 → 内容 → 播放源」
  //   的**单列纵向长页**。横屏时屏高只有屏宽的 ~0.5，
  //   Hero 就吃掉大半屏，剩下的内容被压到极窄的一条 ⇒ 实际不可用。
  //
  // 【横屏结构】
  //   Row(
  //     ├─ 左栏（flex 5，自带纵向滚动）：
  //     │    海报（限高） + 标题/评分/元信息 + 播放按钮 + **视频简介**
  //     └─ 右栏（flex 6）：
  //          **选集**（竖向多行网格，纵向滑动） + **播放源**
  //   )
  //
  // 【为什么选集用竖向网格而不是横向分页】
  //   竖屏预览区是「横向分页（一页 5 集）」，因为竖屏宽度窄。
  //   横屏右栏宽度大 ⇒ 用**固定列数的竖向网格**，多行铺开、纵向滑动，
  //   一屏能看到几十集（用户要求「多行显示，竖向滑动」）。
  // ==========================================================================

  /// 横屏左栏：海报 + 标题 + 评分 + 播放按钮 + 视频简介。
  Widget _buildLandscapeLeftColumn({
    required double maxHeight,
  }) {
    final rating = _doubanDetails?.rate ?? _doubanSearchRate;
    return SingleChildScrollView(
      controller: _landscapeScrollController,
      // 安全区已由 `_buildLandscapeLayout()` 在外层统一避让，这里只留内容内边距，
      // 否则顶部 inset 会被叠加两次（左栏内容整体下沉一整个状态栏高度）。
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.lg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 海报：横屏下限制最大高度，避免占满整栏。
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight * 0.46),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.md),
              child: AspectRatio(
                aspectRatio: 2 / 3,
                child: _buildPoster(),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            widget.title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 22,
              fontWeight: FontWeight.w800,
              color: AppColors.textPrimary,
              height: 1.25,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          if (rating != null && rating.isNotEmpty)
            _buildLandscapeRatingLine(rating),
          if (_heroMetaLine.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              _heroMetaLine,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 13,
                color: AppColors.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          _buildActionButtons(),
          const SizedBox(height: AppSpacing.lg),
          // 🔴 「视频简介」在左栏。
          Text(
            '视频简介',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          _buildInfoSection(),
        ],
      ),
    );
  }

  /// 横屏右栏上部的「选集」区块（**竖向多行网格**，纵向滑动）。
  Widget _buildLandscapeEpisodes({
    required List<String> titles,
    required List<int> displayIndices,
  }) {
    final detail = _videoDetail!;
    // 🔴 有播放记录 ⇒ 自动定位到续播的那一集（与竖屏同机制）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_landscapeLocateDone) return;
      _scrollLandscapeGridToEpisode(
        _selectedEpisodeIndex,
        displayIndices,
        columns: _landscapeGridColumns,
      );
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: Row(
            children: [
              Text(
                '选集',
                style: TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Text(
                '共 ${detail.episodes.length} 集',
                style: TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 12.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const Spacer(),
              // 正序 / 倒序
              GestureDetector(
                onTap: () =>
                    setState(() => _episodeSortAscending = !_episodeSortAscending),
                behavior: HitTestBehavior.opaque,
                child: Text(
                  _episodeSortAscending ? '正序 ▸' : '▸ 正序',
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.primary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              // 「查看更多」弹窗（>100 集按书签分组）
              if (detail.episodes.length > _kEpisodeGroupSize)
                GestureDetector(
                  onTap: () => _showEpisodePickerSheet(
                    titles: titles,
                    displayIndices: displayIndices,
                  ),
                  behavior: HitTestBehavior.opaque,
                  child: Text(
                    '查看更多 ›',
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: AppColors.primary,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        // 🔴🔴🔴 竖向多行网格 —— 纵向滑动。
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              const gap = AppSpacing.sm;
              // 列数按右栏宽度算：目标格宽 ~64px，列数自适应。
              const targetCell = 64.0;
              var columns = ((constraints.maxWidth - AppSpacing.lg * 2) ~/
                      (targetCell + gap))
                  .floor();
              if (columns < 3) columns = 3;
              if (columns > 10) columns = 10;
              _landscapeGridColumns = columns;
              final cell =
                  (constraints.maxWidth - AppSpacing.lg * 2 - gap * (columns - 1)) /
                  columns;
              _landscapeGridStride = cell + gap;
              return GridView.builder(
                // 🔴🔴🔴 2026-12-02：**必须挂 controller**（否则 jumpTo 定位
                //   的第一行就短路 ⇒ 定位永远是死代码）。
                controller: _landscapeGridScrollController,
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  0,
                  AppSpacing.lg,
                  AppSpacing.md,
                ),
                physics: const BouncingScrollPhysics(),
                gridDelegate:
                    SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: columns,
                      crossAxisSpacing: gap,
                      mainAxisSpacing: gap,
                      childAspectRatio: 1,
                    ),
                itemCount: displayIndices.length,
                itemBuilder: (_, i) {
                  final originalIndex = displayIndices[i];
                  return _buildEpisodeCell(
                    title: titles[originalIndex],
                    originalIndex: originalIndex,
                    selected: _selectedEpisodeIndex == originalIndex,
                    size: cell,
                    // 🔴 横屏网格独立 key 作用域，避免与竖屏预览区/弹窗冲突。
                    keyScope: 'landscape',
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  /// 横屏右栏：选集（上，弹性）+ 播放源（下，固定高度）。
  Widget _buildLandscapeRightColumn() {
    final detail = _videoDetail;
    final titles = (detail != null && detail.episodesTitles.isNotEmpty)
        ? detail.episodesTitles
        : List.generate(
            detail?.episodes.length ?? 0,
            (i) => '第${i + 1}集',
          );
    final displayIndices = _episodeSortAscending
        ? List<int>.generate(detail?.episodes.length ?? 0, (i) => i)
        : List<int>.generate(detail?.episodes.length ?? 0, (i) => i)
              .reversed
              .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (detail != null && detail.episodes.isNotEmpty)
          Expanded(
            child: _buildLandscapeEpisodes(
              titles: titles,
              displayIndices: displayIndices,
            ),
          )
        else
          const Expanded(child: SizedBox.shrink()),
        // 🔴 播放源在右栏底部。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: _buildSourceSelector(compact: true),
        ),
        const SizedBox(height: AppSpacing.lg),
      ],
    );
  }

  /// 横屏必须避让的系统安全区。
  ///
  /// ⚠️ 全局 `SystemUiMode.edgeToEdge`（见 `main_ohos.dart`）会让内容画到状态栏、
  /// 导航条下面。若不做避让，「选集」标题、网格、播放源会被状态栏压住
  /// （2026-12-02 真机截图确认）。
  ///
  /// ⚠️⚠️ **鸿蒙横屏时 `MediaQuery.padding` 为 0**：截图中左栏原本已用
  /// `MediaQuery.paddingOf(context).top` 做避让，海报却仍然顶到状态栏图标上，
  /// 说明引擎在横屏没有注入 window padding（`viewPadding` 同样为 0）。
  /// ⇒ 不能只依赖 MediaQuery，必须用固定下限兜底。
  ///
  /// 兜底值口径：鸿蒙状态栏高度约 32~38vp，取 [kLandscapeTopInsetFallback] = 38，
  /// 与 MediaQuery 取**较大者**（避免两者叠加，也避免平台真上报时又被压小）。
  /// 同时打印实测值，便于下一轮日志核对平台到底上报了多少。
  static const double kLandscapeTopInsetFallback = 38;

  EdgeInsets _landscapeSafeInsets() {
    final mq = MediaQuery.of(context);
    double pick(double padding, double viewPadding) =>
        padding > 0 ? padding : viewPadding;
    final top = pick(mq.padding.top, mq.viewPadding.top);
    final realTop =
        top > kLandscapeTopInsetFallback ? top : kLandscapeTopInsetFallback;
    debugPrint(
      '[横屏安全区] padding=(${mq.padding.left},${mq.padding.top},'
      '${mq.padding.right},${mq.padding.bottom}) '
      'viewPadding=(${mq.viewPadding.left},${mq.viewPadding.top},'
      '${mq.viewPadding.right},${mq.viewPadding.bottom}) '
      '⇒ 实际避让上=$realTop',
    );
    return EdgeInsets.only(
      top: realTop,
      bottom: pick(mq.padding.bottom, mq.viewPadding.bottom),
      left: pick(mq.padding.left, mq.viewPadding.left),
      right: pick(mq.padding.right, mq.viewPadding.right),
    );
  }

  /// 横屏整体布局：**左栏简介 / 右栏选集 + 播放源**。
  Widget _buildLandscapeLayout() {
    final size = MediaQuery.of(context).size;
    final insets = _landscapeSafeInsets();
    // 🔴 安全区在最外层统一避让一次，左右两栏都不必各自重复计算。
    return Padding(
      padding: insets,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 5,
            child: _buildLandscapeLeftColumn(maxHeight: size.height),
          ),
          VerticalDivider(width: 1, color: AppColors.border),
          Expanded(
            flex: 6,
            child: _buildLandscapeRightColumn(),
          ),
        ],
      ),
    );
  }

  Widget _buildPoster() {
    var url = _doubanDetails?.poster ?? widget.poster ?? '';
    if (url.isEmpty) {
      return Container(
        color: AppColors.bgSurface,
        child: Center(
          child: Text(
            widget.title.isNotEmpty ? widget.title.substring(0, 1) : '',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 48,
              color: AppColors.textMuted,
            ),
          ),
        ),
      );
    }

    if (url.startsWith('//')) {
      url = 'https:$url';
    }
    url = BangumiService.proxyImageUrl(url);

    return CachedNetworkImage(
      imageUrl: url,
      // 【2026-11-20】满宽 Hero 背景：竖版海报按宽度铺满并向下延伸，
      //   故宽度方向用 cover，垂直方向刻意露出更多（点击前不显示完）。
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      cacheManager: HainTvCacheManager(),
      // 【2026-11-20】海报现在作为**满宽 Hero 背景**使用，按屏宽解码才不糊；
      //   900×1350 约等于 3x 屏下 300dp 宽的原生像素，内存开销可接受。
      memCacheWidth: 900,
      memCacheHeight: 1350,
      httpHeaders: const {
        'Referer': 'https://m.douban.com',
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
      },
      placeholder: (_, __) => Container(color: AppColors.bgSurface),
      errorWidget: (_, __, ___) => Container(color: AppColors.bgSurface),
    );
  }

  /// 播放源选择区。
  ///
  /// [compact] = true 时用于**横屏右栏底部**：卡片更小、高度更矮，
  ///   给上方的选集网格留出空间。
  Widget _buildSourceSelector({bool compact = false}) {
    final cardWidth = compact ? 84.0 : 110.0;
    // 卡片高度：海报（cardWidth×2/3）+ 名字 + 元信息行。
    final cardHeight = compact ? 176.0 : 232.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              '播放源',
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: compact ? 16 : 18,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            if (_searchingSources)
              const SizedBox(
                width: 16,
                height: 16,
                child: TechLoadingIndicator(strokeWidth: 2),
              ),
            if (_searchingSources) const SizedBox(width: AppSpacing.sm),
            if (_sources.length >= 2)
              GestureDetector(
                onTap: () => _runSpeedTest(force: true),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: AppSpacing.xs,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.bgElevated,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_speedTesting)
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: TechLoadingIndicator(strokeWidth: 2),
                        )
                      else
                        Icon(
                          Icons.network_check,
                          color: AppColors.primary,
                          size: 16,
                        ),
                      const SizedBox(width: AppSpacing.xs),
                      Text(
                        _speedTesting ? '测速中' : '优选测速',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 13,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        SizedBox(
          // 【2026-11-20】卡片改为「海报 + 下方名字/分辨率/速度」的纵向结构，
          //   高度随之增加（海报 165 + 名字 + 元信息行）。
          height: cardHeight,
          child: _sources.isEmpty
              ? _searchingSources
                    ? const SizedBox.shrink()
                    : _fuzzySearchEnabled
                    ? Text(
                        '未找到相关播放源',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 14,
                          color: AppColors.textSecondary,
                        ),
                      )
                    : GestureDetector(
                        onTap: _runFuzzySearch,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.md,
                            vertical: AppSpacing.sm,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.bgElevated,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.search,
                                color: AppColors.primary,
                                size: 16,
                              ),
                              SizedBox(width: AppSpacing.xs),
                              Text(
                                '精确匹配无结果，尝试模糊搜索',
                                style: TextStyle(
                                  fontFamily: 'NotoSansSC',
                                  fontSize: 13,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                    vertical: AppSpacing.xs,
                  ),
                  child: Row(
                    children: [
                      for (var index = 0; index < _sources.length; index++)
                        Padding(
                          padding: EdgeInsets.only(
                            right: index < _sources.length - 1
                                ? AppSpacing.md
                                : AppSpacing.sm,
                          ),
                          child: _buildSourceCard(index, width: cardWidth),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  /// 播放源卡片（2026-11-20 视觉打磨）。
  ///
  /// 【布局】海报在上，**名字 / 分辨率 / 速度在海报下方**（原型 `.srcposter`），
  ///   而不是全部压在海报里 —— 海报上只留角标（速度、分辨率）与选中勾。
  /// 【信息完整性】名字（源名）、分辨率、速度三项全部保留可见。
  Widget _buildSourceCard(int index, {double width = 110}) {
    final source = _sources[index];
    final selected = index == _selectedSourceIndex;
    final speedText = _formatSpeed(source.speed);
    final badgeColor = _speedColor(source.speed);
    final resolutionText = source.resolution?.trim() ?? '';
    final sourceName =
        source.sourceName.isNotEmpty ? source.sourceName : source.title;

    return GestureDetector(
      onTap: () => _onSourceChanged(index),
      child: SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 海报
            AspectRatio(
              aspectRatio: 2 / 3,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: CachedNetworkImage(
                      imageUrl: source.poster?.isNotEmpty == true
                          ? source.poster!
                          : '',
                      fit: BoxFit.cover,
                      cacheManager: HainTvCacheManager(),
                      memCacheWidth: 300,
                      memCacheHeight: 450,
                      placeholder: (_, __) =>
                          Container(color: AppColors.bgSurface),
                      errorWidget: (_, __, ___) => Container(
                        color: AppColors.bgSurface,
                        child: Center(
                          child: Text(
                            sourceName.isNotEmpty
                                ? sourceName.substring(0, 1)
                                : '',
                            style: TextStyle(
                              fontFamily: 'NotoSansSC',
                              fontSize: 24,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // 速度角标
                  if (speedText.isNotEmpty)
                    Positioned(
                      top: 4,
                      right: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: badgeColor,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                        ),
                        child: Text(
                          speedText,
                          style: TextStyle(
                            fontFamily: 'NotoSansSC',
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  // 分辨率角标
                  if (resolutionText.isNotEmpty)
                    Positioned(
                      top: speedText.isNotEmpty ? 24 : 4,
                      right: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.warning,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                        ),
                        child: Text(
                          resolutionText,
                          style: TextStyle(
                            fontFamily: 'NotoSansSC',
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  // 选中标记
                  if (selected)
                    Positioned(
                      top: 4,
                      left: 4,
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: AppColors.primary,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.check,
                          size: 12,
                          color: Colors.white,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            // 源名字
            Text(
              sourceName,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 2),
            // 分辨率 · 速度
            Row(
              children: [
                if (resolutionText.isNotEmpty)
                  Text(
                    resolutionText,
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 10,
                      color: AppColors.textMuted,
                    ),
                  ),
                if (resolutionText.isNotEmpty && speedText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: Text(
                      '·',
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 10,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                if (speedText.isNotEmpty)
                  Flexible(
                    child: Text(
                      speedText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: badgeColor,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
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

  Color _speedColor(double? speedBps) {
    if (speedBps == null) return AppColors.error;
    if (speedBps == -1.0) return AppColors.success;
    if (speedBps <= 0) return AppColors.error;
    if (speedBps >= 1 * 1024 * 1024) return AppColors.success;
    if (speedBps >= 256 * 1024) return AppColors.primary;
    return AppColors.warning;
  }

  Widget _buildInfoSection() {
    final rating = _doubanDetails?.rate ?? _doubanSearchRate;
    final summary = _doubanDetails?.summary ?? _videoDetail?.desc ?? '';
    final directors = _doubanDetails?.directors ?? [];
    final screenwriters = _doubanDetails?.screenwriters ?? [];
    final actors = _doubanDetails?.actors ?? [];
    final countries = _doubanDetails?.countries ?? [];
    final languages = _doubanDetails?.languages ?? [];
    final duration = _doubanDetails?.duration;
    final releaseDate = _doubanDetails?.releaseDate;
    final totalEpisodes = _doubanDetails?.totalEpisodes;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 【2026-11-20】片名 / 豆瓣评分 / 年代 / 类型 已上移至 Hero 海报区，
        //   此处仅保留简介，避免同一信息在页面上重复出现两遍。
        if (!_isBangumiFallback &&
            widget.bangumiRate != null &&
            widget.bangumiRate!.isNotEmpty)
          _buildMetaChip('Bangumi ${widget.bangumiRate}', isBangumi: true),
        if (_isBangumiFallback &&
            rating != null &&
            rating.isNotEmpty)
          _buildMetaChip('Bangumi $rating', isBangumi: true),
        const SizedBox(height: AppSpacing.md),
        if (_doubanLoading)
          const SizedBox(
            width: 24,
            height: 24,
            child: TechLoadingIndicator(strokeWidth: 2),
          )
        else if (summary.isNotEmpty)
          GestureDetector(
            onTap: () => setState(() => _summaryExpanded = !_summaryExpanded),
            child: Text(
              summary,
              maxLines: _summaryExpanded ? null : 3,
              overflow: _summaryExpanded
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 14,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.md),
        _buildInfoRow('导演', directors),
        _buildInfoRow('编剧', screenwriters),
        _buildInfoRow('主演', actors, maxItems: 8),
        if (releaseDate != null && releaseDate.isNotEmpty)
          _buildInfoText('首播', releaseDate),
        const SizedBox(height: AppSpacing.md),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: [
            if (countries.isNotEmpty)
              _buildMetaChip(countries.take(2).join(' / ')),
            if (languages.isNotEmpty) _buildMetaChip(languages.first),
            if (totalEpisodes != null && totalEpisodes > 0)
              _buildMetaChip('共${totalEpisodes}集'),
            if (duration != null && duration.isNotEmpty)
              _buildMetaChip(duration),
          ],
        ),
      ],
    );
  }

  Widget _buildInfoRow(String label, List<String> items, {int maxItems = 5}) {
    if (items.isEmpty) return const SizedBox.shrink();
    final value = items.take(maxItems).join(' / ');
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$label: ',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 14,
              height: 1.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 14,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoText(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$label: ',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 14,
              height: 1.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontFamily: 'NotoSansSC',
                fontSize: 14,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 详情页操作按钮区（功能与 11-20 版完全一致，仅做视觉升级）。
  ///
  /// 【2026-11-30 风格美化】
  ///   - 「继续播放 / 播放」= **渐变胶囊主按钮**（青→蓝），带播放图标；
  ///   - 「从头播放 / 收藏」= **幽灵胶囊**（透明底 + 描边）；
  ///   - 按钮逻辑、来源提示、收藏切换等**一律沿用原实现**，不改行为。
  Widget _buildActionButtons() {
    final record = _playRecord;
    // 未手动切源时优先使用播放记录原始源；手动切源后跟随当前选中的源。
    final effectiveSourceIndex = _sources.isNotEmpty
        ? _selectedSourceIndex.clamp(0, _sources.length - 1)
        : -1;
    final continueSourceIndex = record != null && effectiveSourceIndex >= 0
        ? (_sourceSwitchedByUser
              ? effectiveSourceIndex
              : _findSourceIndex(record.source, record.id) ??
                    effectiveSourceIndex)
        : effectiveSourceIndex;
    final continueSource = continueSourceIndex >= 0
        ? _sources[continueSourceIndex]
        : const SourceOption(source: '', sourceName: '', id: '', title: '');
    final sourceName = record != null && continueSourceIndex >= 0
        ? (continueSource.sourceName.isNotEmpty
              ? continueSource.sourceName
              : continueSource.source)
        : '';
    final hasRecord = record != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ---- 主按钮：继续播放 / 播放 ----
        _buildGradientPlayButton(
          icon: hasRecord ? Icons.play_arrow_rounded : Icons.play_arrow,
          label: hasRecord ? '继续播放' : _playButtonTextWithoutRecord,
          subtitle: hasRecord && sourceName.isNotEmpty ? '来源：$sourceName' : null,
          enabled: hasRecord ? true : _canPlayWithoutRecord,
          onTap: hasRecord
              ? () => _playEpisode(
                    record.index > 0 ? record.index - 1 : 0,
                    initialPlayTime: record.playTime,
                    preferredSourceIndex: continueSourceIndex,
                  )
              : () => _playEpisode(_selectedEpisodeIndex),
        ),
        const SizedBox(height: AppSpacing.sm),
        // ---- 副按钮行：从头播放 + 收藏 ----
        Row(
          children: [
            if (hasRecord)
              Expanded(
                child: _buildGhostActionButton(
                  icon: Icons.replay,
                  label: '从头播放',
                  onTap: () => _playEpisode(0),
                ),
              ),
            if (hasRecord) const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: _buildGhostActionButton(
                icon: _isFavorite ? Icons.favorite : Icons.favorite_border,
                label: _isFavorite ? '已收藏' : '收藏',
                highlighted: _isFavorite,
                onTap: _toggleFavorite,
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 渐变胶囊主按钮（青 → 蓝），带图标 + 主标题 + 可选副标题。
  Widget _buildGradientPlayButton({
    required IconData icon,
    required String label,
    String? subtitle,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final active = enabled;
    return Opacity(
      opacity: active ? 1 : 0.45,
      child: GestureDetector(
        onTap: active ? onTap : null,
        child: Container(
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.sm,
          ),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: active
                  ? const [Color(0xFF00C8E0), Color(0xFF3B82F6)]
                  : const [Color(0xFF4A5568), Color(0xFF4A5568)],
            ),
            borderRadius: BorderRadius.circular(AppRadius.full),
            boxShadow: active
                ? [
                    BoxShadow(
                      color: AppColors.primary.withValues(alpha: 0.32),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: Colors.white, size: 22),
              const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'NotoSansSC',
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
              if (subtitle != null && subtitle.isNotEmpty) ...[
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 11.5,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 幽灵胶囊副按钮（透明底 + 描边）。
  Widget _buildGhostActionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlighted = false,
  }) {
    final fg = highlighted ? AppColors.primary : AppColors.textPrimary;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        decoration: BoxDecoration(
          color: highlighted
              ? AppColors.primaryTint.withValues(alpha: 0.55)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.full),
          border: Border.all(
            color: highlighted ? AppColors.primary : AppColors.border,
            width: 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: fg, size: 18),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'NotoSansSC',
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetaChip(
    String text, {
    bool isPrimary = false,
    bool isBangumi = false,
  }) {
    final Color bgColor;
    final Color fgColor;
    if (isBangumi) {
      bgColor = const Color(0xFFFBCFE8); // 浅粉
      fgColor = const Color(0xFFDB2777); // 深粉
    } else if (isPrimary) {
      bgColor = AppColors.primaryTint;
      fgColor = AppColors.primary;
    } else {
      bgColor = AppColors.bgElevated;
      fgColor = AppColors.textSecondary;
    }

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'NotoSansSC',
          fontSize: 12,
          fontWeight: isPrimary || isBangumi
              ? FontWeight.w600
              : FontWeight.w400,
          color: fgColor,
        ),
      ),
    );
  }

  /// 选集区（功能不变：点击即播、正序/倒序切换、选中态高亮）。
  ///
  /// 【2026-11-30 风格美化】由「横向滚动 100dp 宽条目」改为
  ///   **5 列圆角方块格**（与目标效果图一致），排序切换从标题行右侧
  ///   移到**网格下方的单个胶囊**；点击播放逻辑完全不变。
  Widget _buildEpisodes() {
    final detail = _videoDetail;
    if (_detailLoading) {
      return const Padding(
        padding: EdgeInsets.all(AppSpacing.lg),
        child: Center(
          child: TechLoadingIndicator(strokeWidth: 2),
        ),
      );
    }

    if (detail == null || detail.episodes.isEmpty) {
      return const SizedBox.shrink();
    }

    final titles = detail.episodesTitles.isNotEmpty
        ? detail.episodesTitles
        : List.generate(detail.episodes.length, (i) => '第${i + 1}集');

    final displayIndices = _episodeSortAscending
        ? List<int>.generate(detail.episodes.length, (i) => i)
        : List<int>.generate(
            detail.episodes.length,
            (i) => i,
          ).reversed.toList();

    // 🔴🔴🔴 2026-12-02：集数区改为「**两行 + 横向滑动 + 查看更多弹窗**」。
    //
    // 【用户要求（2026-12-02）】
    //   · 集数不全显示，**仅显示两行**（可以左右滑动）；
    //   · 像以前那样有一个「查看更多」，点击弹窗里能更好地选集；
    //   · 选集**超过 100 集**时，弹窗里按 **书签分组**：
    //     1-100、100-200、200-300 …（每页 100 集）。
    //
    // 【为什么两行就够】集数多的剧（如 1000+ 集）全部铺开会让详情页
    //   变成一堵「数字墙」，把简介、演职、选源全挤到屏幕外。
    //
    // 🔴🔴🔴 2026-12-02（用户追加要求）：预览区必须能**滑动查看所有集**，
    //   不能只给前 10 集 ⇒ 横向列表装载**全部**集数（保持两行高度不变，
    //   只是可以一直往右滑）。
    //   「查看更多」弹窗仍保留（>100 集按书签分组更好找）。
    final visibleCount = displayIndices.length;
    final pageCount = episodePreviewPageCount(visibleCount);

    // 🔴🔴🔴 2026-12-02：有播放记录 ⇒ 预览区**自动定位到续播的那一集**。
    //
    // 【为什么必须在布局后做】滚动偏移依赖「格宽」，而格宽由 LayoutBuilder
    //   在布局时才知道 ⇒ 只能在布局完成后（post-frame）跳。
    //   且要求「该集在预览列表里的位置」——列表按 [_episodeSortAscending]
    //   排序，显示的是**显示序**，不是原始集号 ⇒ 必须先在 displayIndices
    //   里反查显示位置。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 🔴🔴🔴 2026-12-02：**已经定位过一次就不再自动跳**，
  //   否则用户手动横向滑动后会被拉回续播集。
      if (_previewLocateDone) return;
      _scrollPreviewToEpisode(_selectedEpisodeIndex, displayIndices);
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: Text(
            '选集',
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: AppColors.textPrimary,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        // 🔴🔴🔴 2026-12-02：**一行**集数（横向滑动可翻到最后一集）+「查看更多」入口。
        //
        // 【布局】横向 ListView，每个 item 是**一页 5 集**（一行 5 列），
        //   页与页之间连续滑动 ⇒ 既保持「只占一行」的视觉体量，
        //   又能一路滑到最后一集（用户要求：不用点弹窗也能看所有集）。
        //
        // 【2026-12-02 用户明确要求「集数仍然保持一行显示」】——
        //   此前一轮做成了两行，本轮按用户要求改回一行。
        SizedBox(
          height: _kEpisodePreviewRowHeight + AppSpacing.sm,
          child: LayoutBuilder(
            builder: (context, constraints) {
              const gap = AppSpacing.sm;
              final cell = (constraints.maxWidth - gap * 4) / 5; // 5 列
              final pageWidth = cell * 5 + gap * 4;
              _episodePreviewStride = pageWidth; // 每页宽度 = 一个滚动步长
              return ListView.builder(
                // 🔴🔴🔴 2026-12-02：**必须挂 controller**。
                //
                // 【为什么】`_scrollPreviewToEpisode` 用 `jumpTo` 定位续播集，
                //   而 `jumpTo` 需要 controller；没有 controller 时
                //   `_episodePreviewScrollController.hasClients` 恒为 false
                //   ⇒ 定位函数**第一行就 return** ⇒ 预览区永远停在第 1 集。
                //   （选集弹窗能定位，正是因为它的 GridView 挂了 controller。）
                controller: _episodePreviewScrollController,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
                physics: const BouncingScrollPhysics(),
                itemCount: pageCount,
                itemExtent: pageWidth,
                itemBuilder: (context, page) {
                  final start = page * kEpisodePreviewPageSize;
                  final end = (start + _kEpisodePreviewPageSize).clamp(
                    0,
                    visibleCount,
                  );
                  final pageIndices = displayIndices.sublist(start, end);
                  return Padding(
                    padding: const EdgeInsets.only(right: gap),
                    child: SizedBox(
                      width: pageWidth - gap,
                      child: _buildEpisodeRow(pageIndices, titles, cell),
                    ),
                  );
                },
              );
            },
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        // 🔴🔴🔴 2026-12-02：「查看更多」入口 —— 打开选集弹窗（>100 集按书签分组）。
        //
        // 【条件从 >10 改为 >100】预览区现在能**横向滑到最后一集**了
        //   （用户要求：不用点弹窗也能看所有集）⇒ ≤100 集时预览区已够用，
        //   再显示「查看更多」就是冗余；只有集数多到需要书签分组时才提示。
        if (detail.episodes.length > _kEpisodeGroupSize)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
            child: Align(
              alignment: Alignment.centerLeft,
              child: GestureDetector(
                onTap: () => _showEpisodePickerSheet(
                  titles: titles,
                  displayIndices: displayIndices,
                ),
                behavior: HitTestBehavior.opaque,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: 7,
                  ),
                  decoration: AppGlass.panelDecoration(radius: AppRadius.full),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '查看更多',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppColors.primary,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: AppColors.primary,
                      ),
                      const SizedBox(width: 2),
                      Text(
                        '共 ${detail.episodes.length} 集',
                        style: TextStyle(
                          fontFamily: 'NotoSansSC',
                          fontSize: 12.5,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.md),
        // 正序 / 倒序：网格下方的单个胶囊，点击切换。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: GestureDetector(
            onTap: () => setState(
              () => _episodeSortAscending = !_episodeSortAscending,
            ),
            behavior: HitTestBehavior.opaque,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: 6,
              ),
              decoration: AppGlass.panelDecoration(radius: AppRadius.full),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '正序',
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 12.5,
                      fontWeight: _episodeSortAscending
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: _episodeSortAscending
                          ? AppColors.primary
                          : AppColors.textSecondary,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      '/',
                      style: TextStyle(
                        fontFamily: 'NotoSansSC',
                        fontSize: 12.5,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                  Text(
                    '倒序',
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 12.5,
                      fontWeight: _episodeSortAscending
                          ? FontWeight.w500
                          : FontWeight.w700,
                      color: _episodeSortAscending
                          ? AppColors.textSecondary
                          : AppColors.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 集数格上的文字：「第3集」显示成「3」，其余原样。
  /// 🔴🔴🔴 2026-12-02：单个集数格子（预览行与弹窗共用）。
  ///
  /// 【key 作用域】🔴🔴🔴 2026-12-02：预览行与弹窗**不能共用同一个 key**。
  ///   原实现用 `_episodeKeys.putIfAbsent(originalIndex, () => GlobalKey())`，
  ///   而该 Map 的键只有 `originalIndex` ⇒ 页面预览区与弹窗区拿到**同一个
  ///   GlobalKey** ⇒ 同一帧里挂载了两个相同 GlobalKey 的 widget ⇒ Flutter 抛
  ///   "Duplicate GlobalKey detected" ⇒ 整棵子树重建 ⇒ **打开「查看更多」弹窗时，
  ///   页面原本显示的集数会重新刷新一遍**（用户 2026-12-02 实测反馈）。
  ///   修法：key 加作用域前缀（[keyScope]），预览区与弹窗区各用各的键域。
  ///   （`_episodeKeys` 随之删除 —— 它已无任何读取方，是删掉 4 处
  ///   `_scrollToSelectedEpisode()` 后残留的死代码。）
  Widget _buildEpisodeCell({
    required String title,
    required int originalIndex,
    required bool selected,
    required double size,
    String keyScope = 'preview',
    // 🔴 2026-12-02：预览区改为「两行横向滑动」后，格子的宽/高由外层
   //   ListView（按列布局）决定 ⇒ 允许调用方覆盖尺寸。
    //   弹窗的 Wrap 仍用 size（正方形）。
    double? width,
    double? height,
  }) {
    return SizedBox(
      key: ValueKey('$keyScope-$originalIndex'),
      width: width ?? size,
      height: height ?? size,
      child: GestureDetector(
        onTap: (_playRecord == null && !_canPlayWithoutRecord)
            ? null
            : () => _playEpisode(originalIndex),
        child: Container(
          alignment: Alignment.center,
          decoration: selected
              ? BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      // 【2026-11-30 浅色可视性】浅色主题用加深的
                      // 主色，白字才有足够对比度；暗色沿用原海蓝。
                      AppColors.accent,
                      const Color(0xFF3B82F6),
                    ],
                  ),
                  borderRadius: BorderRadius.all(Radius.circular(14)),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.accent.withValues(alpha: 0.35),
                      blurRadius: 18,
                      spreadRadius: -4,
                      offset: Offset(0, 6),
                    ),
                  ],
                )
              : AppGlass.panelDecoration(radius: 14),
          child: Text(
            _episodeCellLabel(title, originalIndex),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'NotoSansSC',
              fontSize: 14,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? Colors.white : AppColors.textPrimary,
            ),
          ),
        ),
      ),
    );
  }

  /// 🔴🔴🔴 2026-12-02：预览区一页里的**一行**集数格（5 个）。
  Widget _buildEpisodeRow(
    List<int> rowIndices,
    List<String> titles,
    double cell,
  ) {
    const gap = AppSpacing.sm;
    return Row(
      children: [
        for (var i = 0; i < rowIndices.length; i++) ...[
          _buildEpisodeCell(
            title: titles[rowIndices[i]],
            originalIndex: rowIndices[i],
            selected: _selectedEpisodeIndex == rowIndices[i],
            size: cell,
            width: cell,
            height: _kEpisodePreviewRowHeight,
          ),
          if (i < rowIndices.length - 1) const SizedBox(width: gap),
        ],
      ],
    );
  }

  /// 🔴🔴🔴 2026-12-02：详情页书签页签条（选集 / 简介）。
  ///
  /// 【为什么是书签样式】用户要求「与选集**并列的书签**显示选择」。
  ///   采用下划线式页签（当前项高亮 + 底部指示条），
  ///   视觉上与内容区的分隔清晰，且不抢播放按钮的视觉焦点。
  Widget _buildDetailTabs() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      child: Row(
        children: List.generate(_kDetailTabs.length, (i) {
          final active = _detailTabIndex == i;
          return GestureDetector(
            onTap: () => setState(() => _detailTabIndex = i),
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.only(right: AppSpacing.lg),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _kDetailTabs[i],
                    style: TextStyle(
                      fontFamily: 'NotoSansSC',
                      fontSize: 16,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      color: active
                          ? AppColors.textPrimary
                          : AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    width: 22,
                    height: 3,
                    decoration: BoxDecoration(
                      color: active ? AppColors.accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }

  /// 🔴 2026-12-02：当前页签对应的内容。
  Widget _buildDetailTabBody() {
    if (_detailTabIndex == 1) {
      // 「简介」页签：原先平铺在选集上方的那一大块信息。
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
        child: _buildInfoSection(),
      );
    }
    return _buildEpisodes();
  }

  /// 🔴🔴🔴 2026-12-02：**选集弹窗**（「查看更多」）。
  ///
  /// 【用户要求（2026-12-02）】
  ///   · 详情页只显示两行集数，「查看更多」打开弹窗选集；
  ///   · 选集**超过 100 集**时，按**书签分组**显示：
  ///     标签页 `1-100`、`100-200`、`200-300` …（每页 100 集）；
  ///     点击标签切到该组，组内按 5 列网格展示。
  ///
  /// 【分组规则】
  ///   · 组名 = `起始集-结束集`，起始从 1 开始，每组 100 集；
  ///   · 最后一组不足 100 集时，结束集 = 实际总集数；
  ///   · 倒序时组内也倒序（与页面预览区保持一致）。
  Future<void> _showEpisodePickerSheet({
    required List<String> titles,
    required List<int> displayIndices,
  }) async {
    final total = displayIndices.length;
    if (total == 0) return;

    // 🔴 分组：每 [_kEpisodeGroupSize] 集一组。
    final groupCount = (total / _kEpisodeGroupSize).ceil();
    // 🔴🔴🔴 2026-12-02：打开弹窗时**定位到续播的那一集**。
    //
    // 【为什么先定组】>100 集的剧按书签分组（1-100 / 101-200 …），
    //   续播集若在第 3 组，打开时必须直接落在第 3 组，否则用户看到的是
    //   「第 1 组」而选中的那集根本不在屏内。
    int currentGroup = 0;
    if (_playRecord != null) {
      final g = episodeSheetGroupOf(
        _selectedEpisodeIndex,
        _kEpisodeGroupSize,
        total,
      );
      if (g >= 0) currentGroup = g;
    }

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            final groupStart = currentGroup * _kEpisodeGroupSize;
            final groupEnd = ((currentGroup + 1) * _kEpisodeGroupSize - 1)
                .clamp(0, total - 1);
            // 该组内的集（原下标，按页面当前的排序）。
            final groupIndices = displayIndices.sublist(groupStart, groupEnd + 1);

            // 🔴🔴🔴 2026-12-02：把续播集**滚进可视区**。
            //
            // 【时机】每次组切换都要重算（组变了，续播集的行号也变了）。
            //   用 post-frame：GridView 的布局与 maxScrollExtent 要等一帧后
            //   才有效，太早 jumpTo 会被 clamp 掉。
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _scrollSheetToEpisode(_selectedEpisodeIndex, groupIndices);
            });

            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(sheetContext).size.height * 0.78,
              ),
              decoration: BoxDecoration(
                color: AppColors.bgSurface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(20),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 标题栏
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      AppSpacing.md,
                      AppSpacing.lg,
                      AppSpacing.sm,
                    ),
                    child: Row(
                      children: [
                        Text(
                          '选集',
                          style: TextStyle(
                            fontFamily: 'NotoSansSC',
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          '共 $total 集',
                          style: TextStyle(
                            fontFamily: 'NotoSansSC',
                            fontSize: 13,
                            color: AppColors.textSecondary,
                          ),
                        ),
                        const Spacer(),
                        GestureDetector(
                          onTap: () => Navigator.of(sheetContext).pop(),
                          behavior: HitTestBehavior.opaque,
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.close_rounded,
                              size: 22,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  // 书签分组（仅 >100 集才显示）
                  if (groupCount > 1)
                    SizedBox(
                      height: 40,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.lg,
                        ),
                        itemCount: groupCount,
                        itemBuilder: (_, g) {
                          final gs = g * _kEpisodeGroupSize + 1;
                          final ge = ((g + 1) * _kEpisodeGroupSize)
                              .clamp(1, total);
                          final active = g == currentGroup;
                          return Padding(
                            padding: const EdgeInsets.only(right: AppSpacing.sm),
                            child: GestureDetector(
                              onTap: () => setSheetState(() => currentGroup = g),
                              behavior: HitTestBehavior.opaque,
                              child: Container(
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.md,
                                ),
                                decoration: BoxDecoration(
                                  color: active
                                      ? AppColors.accent
                                      : AppGlass.panelDecoration(
                                          radius: AppRadius.full,
                                        ).color,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  '$gs-$ge',
                                  style: TextStyle(
                                    fontFamily: 'NotoSansSC',
                                    fontSize: 13,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: active
                                        ? Colors.white
                                        : AppColors.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  // 当前组的集数网格
                  Flexible(
                    child: LayoutBuilder(
                      builder: (_, constraints) {
                        const gap = AppSpacing.sm;
                        final cell =
                            (constraints.maxWidth - gap * 4) / 5; // 5 列
                        // 🔴🔴🔴 2026-12-02：改用 **GridView（固定 5 列）**。
                        //
                        // 【为什么不用 Wrap】Wrap 是流式布局，每行能放几个
                        //   取决于子项宽度 ⇒ 「第 N 个格子在第几行」不可直接
                        //   算出来 ⇒ 无法把续播集滚进可视区。
                        //   GridView 固定 5 列 ⇒ 行号 = index ~/ 5，
                        //   偏移 = 行号 × (格高 + 行距)，可精确定位。
                        _episodeSheetStride = cell + gap;
                        return GridView.builder(
                          controller: _episodeSheetScrollController,
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.lg,
                            AppSpacing.md,
                            AppSpacing.lg,
                            AppSpacing.lg,
                          ),
                          physics: const BouncingScrollPhysics(),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: _kEpisodePreviewColumns,
                                crossAxisSpacing: gap,
                                mainAxisSpacing: gap,
                                childAspectRatio: 1,
                              ),
                          itemCount: groupIndices.length,
                          itemBuilder: (_, i) {
                            final originalIndex = groupIndices[i];
                            return _buildEpisodeCell(
                              title: titles[originalIndex],
                              originalIndex: originalIndex,
                              selected:
                                  _selectedEpisodeIndex == originalIndex,
                              size: cell,
                              // 🔴 2026-12-02：弹窗用独立 key 作用域，
                              //   避免与页面预览区共用 GlobalKey 而导致
                              //   打开弹窗时页面集数区重建（Duplicate GlobalKey）。
                              keyScope: 'sheet',
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  /// 集数格上的文字：「第3集」显示成「3」，其余原样。
  String _episodeCellLabel(String title, int originalIndex) {
    final match = RegExp(r'第\s*(\d+)\s*集').firstMatch(title);
    if (match != null) return match.group(1)!;
    return title;
  }

  @override
  Widget build(BuildContext context) {
    final hasFatalError =
        _error != null &&
        _videoDetail == null &&
        _doubanDetails == null &&
        !_detailLoading &&
        !_doubanLoading;

    Widget child;
    if (hasFatalError) {
      child = Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error!,
                style: TextStyle(color: AppColors.textSecondary),
              ),
              const SizedBox(height: AppSpacing.lg),
              ElevatedButton(
                onPressed: _loadData,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.md,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                  ),
                ),
                child: const Text(
                  '重试',
                  style: TextStyle(
                    fontFamily: 'NotoSansSC',
                    color: Colors.white,
                    fontSize: 16,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      // 🔴🔴🔴 2026-12-02：**横屏走两栏布局**（左简介 / 右选集+播放源）。
      //
      // 【为什么要在 build 里分支而不是包一层 OrientationBuilder】
      //   竖屏版 Hero 海报要「铺满屏宽作背景、向下溢出」，
      //   横屏版则是「限高的小海报 + 两栏」——
      //   两套结构完全不同，用分支最直接，也避免竖屏 Hero 布局代码被牵连。
      final isLandscape =
          MediaQuery.of(context).orientation == Orientation.landscape;

      if (isLandscape) {
        // 🔴 旋转 ⇒ 重新允许一次选集定位（布局重建，容器换了）。
        _landscapeLocateDone = false;
      }

      child = Scaffold(
        // 【2026-11-20】不再用 SafeArea 包住整页：Hero 海报必须**顶到屏幕物理边缘**
        //   （含状态栏区域）才够沉浸，返回按钮等自元素自行处理安全区偏移。
        body: isLandscape
            ? _buildLandscapeLayout()
            : Stack(
                children: [
                  SingleChildScrollView(
                    controller: _scrollController,
                    padding: const EdgeInsets.only(bottom: AppSpacing.lg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 【2026-11-20 视觉打磨】沉浸式 Hero 海报：
                        //   海报铺满屏宽作为**背景**，底部叠加大标题 + 豆瓣评分 + 年代/类型，
                        //   页面主体内容从其下方「浮」出（背景延伸），取代原先「居中小海报图」。
                        _buildHeroSection(),
                        // 【2026-11-30 风格美化】播放按钮上移到 Hero 正下方，
                        //   与目标效果图一致（原来在简介/演职信息之后、页面很靠下）。
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.lg,
                          ),
                          child: _buildActionButtons(),
                        ),
                        const SizedBox(height: AppSpacing.lg),
                        // 🔴🔴🔴 2026-12-02：简介等信息收进「简介」页签，
                        //   与「选集」并列（点击才显示）。
                        _buildDetailTabs(),
                        const SizedBox(height: AppSpacing.md),
                        _buildDetailTabBody(),
                        const SizedBox(height: AppSpacing.lg),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.lg,
                          ),
                          child: _buildSourceSelector(),
                        ),
                        const SizedBox(height: AppSpacing.xl),
                      ],
                    ),
                  ),
                ],
              ),
      );
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) Navigator.of(context).pop();
      },
      child: child,
    );
  }
}
