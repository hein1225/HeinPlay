import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/account_info.dart';

enum DoubanDataSource { direct, cdnTencent, cdnAliyun, corsProxy }

/// 播放后端枚举。
///
/// 【tvLegacy mpv-only】本工程实际只有 [mpv] 可用（见
/// `player_backend_factory.dart`）。枚举只保留 `exo` / `vlc` 两个历史值与 [mpv]：
/// - `exo` / `vlc` 对应主工程历史后端，tvLegacy 无运行时，仅作占位以免
///   既有 UI / 远控页面的 switch 分支散落各处；任何取值最终都会被
///   「读取侧强制纠正为 mpv」收敛。
/// - 原先的 `fvp`（libmdk/ffmpeg）已随工程整体移除，**枚举成员已删除**；
///   老用户 prefs 里可能仍存字符串 `"fvp"`，该历史值由
///   [UserDataService._legacyFvpBackendName] 字面量常量识别，
///   升级后一律纠正为 mpv（见 [UserDataService.migratePlayerBackendToMpv]）。
enum PlayerBackendType { exo, vlc, mpv }

enum BufferProfile { standard, enhanced, power, lowLatency }

enum BangumiApiProxyType { direct, cmliussss, custom }

enum BangumiImageProxyType { direct, cmliussss, custom }

enum InternetServerDnsPreference { ipv4, ipv6, any }

class UserDataService {
  static const String _serverUrlKey = 'server_url';
  static const String _backupServerUrlKey = 'backup_server_url';
  static const String _lastSelectedServerUrlKey = 'last_selected_server_url';
  static const String _internetServerDnsPreferenceKey =
      'internet_server_dns_preference';
  static const String _usernameKey = 'username';
  static const String _passwordKey = 'password';
  static const String _cookiesKey = 'cookies';
  static const String _mainAccountKey = 'main_account';
  static const String _subAccountKey = 'sub_account';
  static const String _activeAccountKey = 'active_account';
  static const String _windowsFullscreenAlwaysOnTopKey =
      'windows_fullscreen_always_on_top';
  static const String _windowsMiniPlayerEnabledKey =
      'windows_mini_player_enabled';
  static const String _autoSelectLowLatencyServerKey =
      'auto_select_low_latency_server';
  static const String _doubanDataSourceKey = 'app_douban_source';
  static const String _playerBackendKey = 'player_backend';
  static const String _livePlayerBackendKey = 'live_player_backend';
  static const String _autoSkipOpeningEndingKey = 'auto_skip_opening_ending';
  static const String _autoPlayNextEpisodeKey = 'auto_play_next_episode';
  static const String _defaultQualityKey = 'default_quality';
  static const String _autoSwitchPlayerKey = 'auto_switch_player';
  static const String _autoSwitchSourceKey = 'auto_switch_source';
  static const String _autoSwitchSourceTimeoutKey =
      'auto_switch_source_timeout_seconds';
  static const String _autoSpeedTestKey = 'auto_speed_test';
  static const String _logEnabledKey = 'log_enabled';
  static const String _skippedVersionKey = 'skipped_update_version';
  static const String _lastUpdateCheckTimeKey = 'last_update_check_time';
  static const String _defaultUpdateChannelKey = 'default_update_channel';
  static const String _perVideoPlayerBackendPrefix =
      'per_video_player_backend_';
  static const String _homeFirstEntryCompletedKey =
      'home_first_entry_completed';
  // M3U8 代理地址存储键
  static const String _m3u8ProxyUrlKey = 'm3u8_proxy_url';
  static const String _hardwareDecodingKey = 'hardware_decoding';
  static const String _bufferProfileKey = 'buffer_profile';
  // 搜索结果聚合：按「标题 + 年份」把同一部影片的多源结果合并成一条卡片。
  // 默认开启；关闭后完全回到「每源一条」的旧行为。
  static const String _aggregateSearchKey = 'aggregate_search';
  // 详情页首段预取（1.4.2 F1）：从播放记录进入详情页时，提前预取首段分片。
  // 默认开启；关闭后完全回到 1.4.1 行为。
  static const String _precacheOnDetailKey = 'precache_on_detail';

  // 直播设置
  static const String _lunaTvLiveEnabledKey = 'lunatv_live_enabled';
  static const String _liveSourceCacheHoursKey = 'live_source_cache_hours';
  static const String _epgLoadEnabledKey = 'epg_load_enabled';
  // 本地 M3U8 代理总开关：开启时点播 M3U8 经由本地代理（统一请求头/去广告），
  // 关闭时直接播放原始地址。直播默认直连，不受此开关影响。
  static const String _localProxyEnabledKey = 'local_proxy_enabled';
  // 无缝换台：换台时先在后台预载目标频道，就绪（或超时）后再切换画面。
  static const String _seamlessChannelSwitchKey = 'seamless_channel_switch';
  // FCC 快速换台：读取直播源中的 FCC 地址进行快速换台。
  static const String _fccFastSwitchKey = 'fcc_fast_switch';

  // Bangumi 代理设置
  static const String _bangumiApiProxyTypeKey = 'bangumi_api_proxy_type';
  static const String _bangumiApiProxyUrlKey = 'bangumi_api_proxy_url';
  static const String _bangumiImageProxyTypeKey = 'bangumi_image_proxy_type';
  static const String _bangumiImageProxyUrlKey = 'bangumi_image_proxy_url';

  // 内存缓存，便于图片代理在 build 阶段同步读取
  static BangumiApiProxyType? _cachedBangumiApiProxyType;
  static String? _cachedBangumiApiProxyUrl;
  static BangumiImageProxyType? _cachedBangumiImageProxyType;
  static String? _cachedBangumiImageProxyUrl;

  static Future<void> saveUserData({
    required String serverUrl,
    required String username,
    required String password,
    required String cookies,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_serverUrlKey, serverUrl);
    await prefs.setString(_usernameKey, username);
    await prefs.setString(_passwordKey, password);
    await prefs.setString(_cookiesKey, cookies);

    // 同时写入新账号模型，保持新旧数据一致，便于后续逐步迁移。
    final activeType = await getActiveAccount();
    final account = AccountInfo(
      username: username,
      password: password,
      cookies: cookies,
    );
    if (activeType == 'sub') {
      await saveSubAccount(account);
    } else {
      await saveMainAccount(account);
    }
  }

  static Future<String?> getServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_serverUrlKey);
  }

  static Future<void> saveServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_serverUrlKey, url.trim());
  }

  static Future<void> saveBackupServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_backupServerUrlKey, url.trim());
  }

  static Future<String> getBackupServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_backupServerUrlKey) ?? '';
  }

  static Future<void> saveLastSelectedServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lastSelectedServerUrlKey, url.trim());
  }

  static Future<String?> getLastSelectedServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_lastSelectedServerUrlKey);
  }

  static Future<InternetServerDnsPreference>
  getInternetServerDnsPreference() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_internetServerDnsPreferenceKey);
    // 默认优先解析 IPv4，避免在 IPv6 不完整网络下因系统 Happy Eyeballs 等待过久而加载慢。
    if (index == null) return InternetServerDnsPreference.ipv4;
    return InternetServerDnsPreference.values[index];
  }

  static Future<void> saveInternetServerDnsPreference(
    InternetServerDnsPreference value,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_internetServerDnsPreferenceKey, value.index);
  }

  static Future<void> clearLastSelectedServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_lastSelectedServerUrlKey);
  }

  /// 判断当前连接的服务器类型，返回 'internet' 或 'lan'。
  static Future<String> getCurrentServerType() async {
    final primary = await getServerUrl();
    final backup = await getBackupServerUrl();
    final selected = await getLastSelectedServerUrl();
    // 🔴 2026-11-07：取值优先级必须与 ConnectivityService._checkConnection() **完全一致**：
    //   selected（测速/手动选中的地址）→ primary（互联网服务器）→ backup（局域网服务器）。
    // 【原来的 bug】effective 只取了 selected ?? primary ?? ''，漏了 backup 兜底 ——
    //   用户只配置了「局域网服务器地址」时（IP 会话迁移到 backup 槽位），
    //   effective 为空 ⇒ 直接返回 'internet' ⇒ 状态栏一直显示「互联网已连接」，
    //   而实际连的是局域网服务器。
    final effective = (selected != null && selected.trim().isNotEmpty)
        ? selected
        : (primary != null && primary.trim().isNotEmpty) ? primary : backup;
    if (effective.trim().isEmpty) return 'internet';

    String normalize(String url) {
      return url.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
    }

    final normalized = normalize(effective);
    final normalizedBackup = normalize(backup);
    // 与局域网服务器地址一致 ⇒ 局域网。
    if (normalizedBackup.isNotEmpty && normalized == normalizedBackup) {
      return 'lan';
    }
    // 没有配置局域网地址、但生效地址是 IP ⇒ 局域网（局域网地址本质上就是 IP）。
    if (normalizedBackup.isEmpty && isIpAddress(effective)) {
      return 'lan';
    }
    // 🔴🔴 2026-11-08：生效地址落在**私有网段** ⇒ 局域网（不看槽位）。
    //   覆盖「用户把局域网 IP 直接填进互联网服务器输入框 / 旧数据留在主槽位」
    //   的场景，否则状态栏会把局域网连接显示成「互联网服务器已连接」。
    if (isLanAddress(effective)) {
      return 'lan';
    }
    return 'internet';
  }

  static Future<String?> getUsername() async {
    final account = await getCurrentAccount();
    if (account != null) return account.username;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_usernameKey);
  }

  static Future<String?> getPassword() async {
    final account = await getCurrentAccount();
    if (account != null) return account.password;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_passwordKey);
  }

  static Future<String?> getCookies() async {
    final account = await getCurrentAccount();
    if (account != null && account.cookies.isNotEmpty) {
      return account.cookies;
    }
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_cookiesKey);
  }

  static Future<bool> isLoggedIn() async {
    final cookies = await getCookies();
    return cookies != null && cookies.isNotEmpty;
  }

  /// 退出登录时仅清除当前账号的 Cookie，保留账号名/密码便于再次登录。
  static Future<void> clearUserData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cookiesKey);
    await clearCurrentAccountCookies();
  }

  /// 清除所有账号与服务器数据（谨慎使用）。
  static Future<void> clearAllUserData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_serverUrlKey);
    await prefs.remove(_backupServerUrlKey);
    await prefs.remove(_lastSelectedServerUrlKey);
    await prefs.remove(_usernameKey);
    await prefs.remove(_passwordKey);
    await prefs.remove(_cookiesKey);
    await prefs.remove(_mainAccountKey);
    await prefs.remove(_subAccountKey);
    await prefs.remove(_activeAccountKey);
  }

  static Future<Map<String, String?>> getAllUserData() async {
    final prefs = await SharedPreferences.getInstance();
    final account = await getCurrentAccount();
    return {
      'serverUrl': prefs.getString(_serverUrlKey),
      'username': account?.username ?? prefs.getString(_usernameKey),
      'password': account?.password ?? prefs.getString(_passwordKey),
      'cookies': account?.cookies ?? prefs.getString(_cookiesKey),
    };
  }

  static Future<bool> hasAutoLoginData() async {
    final data = await getAllUserData();
    return data.values.every((v) => v != null && v.isNotEmpty);
  }

  // ===================== 账号槽位管理 =====================

  static Future<void> saveMainAccount(AccountInfo account) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_mainAccountKey, json.encode(account.toJson()));
  }

  static Future<AccountInfo?> getMainAccount() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_mainAccountKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return AccountInfo.fromJson(json.decode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveSubAccount(AccountInfo account) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_subAccountKey, json.encode(account.toJson()));
  }

  static Future<AccountInfo?> getSubAccount() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_subAccountKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return AccountInfo.fromJson(json.decode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  static Future<void> setActiveAccount(String type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_activeAccountKey, type == 'sub' ? 'sub' : 'main');
  }

  static Future<String> getActiveAccount() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeAccountKey) ?? 'main';
  }

  static Future<AccountInfo?> getCurrentAccount() async {
    final type = await getActiveAccount();
    return type == 'sub' ? await getSubAccount() : await getMainAccount();
  }

  static Future<void> clearCurrentAccountCookies() async {
    final type = await getActiveAccount();
    if (type == 'sub') {
      final account = await getSubAccount();
      if (account != null) {
        await saveSubAccount(account.copyWith(cookies: ''));
      }
    } else {
      final account = await getMainAccount();
      if (account != null) {
        await saveMainAccount(account.copyWith(cookies: ''));
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cookiesKey);
  }

  /// 首次启动 v1.2.0 时将旧键 username/password/cookies 迁移到 main_account，
  /// 并将旧版单一服务器地址按域名/IP 区分导入到互联网/局域网服务器。
  static Future<void> migrateLegacyAccount() async {
    final mainAccount = await getMainAccount();
    final prefs = await SharedPreferences.getInstance();
    final username = prefs.getString(_usernameKey);
    final password = prefs.getString(_passwordKey);
    final cookies = prefs.getString(_cookiesKey);

    if ((mainAccount == null || mainAccount.password.isEmpty) &&
        password != null &&
        password.isNotEmpty) {
      await saveMainAccount(
        AccountInfo(
          username: username ?? '',
          password: password,
          cookies: cookies ?? '',
        ),
      );
      await setActiveAccount('main');
      await clearLegacyAccountData();
    }

    // 迁移旧版单一服务器地址：域名保留在互联网服务器，IP 地址迁移到局域网服务器。
    final legacyServerUrl = prefs.getString(_serverUrlKey);
    if (legacyServerUrl != null && legacyServerUrl.trim().isNotEmpty) {
      final url = legacyServerUrl.trim();
      if (isIpAddress(url)) {
        final backup = await getBackupServerUrl();
        if (backup.isEmpty) {
          await saveBackupServerUrl(url);
          await prefs.remove(_serverUrlKey);
          await clearLastSelectedServerUrl();
        }
      } else {
        // 域名地址已保存在 _serverUrlKey（互联网服务器），无需移动。
        // 清除可能指向旧地址的选中记录，让启动测速/连接逻辑重新选择。
        await clearLastSelectedServerUrl();
      }
    }

    // 播放后端升级迁移（历史后端 -> mpv）：必须早于任何读取播放后端的逻辑，
    // 因此放在此处（迁移总入口）而非各页面 initState。
    await migratePlayerBackendToMpv();

    // 直播默认后端迁移（历史默认值），独立于账号迁移。
    await migrateLivePlayerBackendDefault();
  }

  /// 将用户输入的主/备服务器地址按 IP/域名分类。
  /// IP 地址归入局域网服务器，域名归入互联网服务器，确保登录后地址显示在正确位置。
  static ({String internet, String lan}) classifyServerUrls(
    String primaryUrl,
    String backupUrl,
  ) {
    final primaryIsIp = primaryUrl.isNotEmpty && isIpAddress(primaryUrl);
    final backupIsIp = backupUrl.isNotEmpty && isIpAddress(backupUrl);

    // 主输入框是 IP、备用输入框是域名：互换，让域名去互联网服务器。
    if (primaryIsIp && backupUrl.isNotEmpty && !backupIsIp) {
      return (internet: backupUrl, lan: primaryUrl);
    }

    // 主输入框是 IP：归入局域网服务器。
    if (primaryIsIp) {
      return (internet: '', lan: primaryUrl);
    }

    return (internet: primaryUrl, lan: backupUrl);
  }

  /// 判断地址是否属于**局域网私有网段**。
  ///
  /// 【为什么需要单独判定】局域网服务器地址有两个来源：
  ///   ① 登记在「局域网服务器」槽位（backup）；
  ///   ② 用户只配了一个地址，直接填进「互联网服务器」输入框（此时被 IP 归类
  ///      规则搬到 backup，但**旧数据/迁移前数据**仍可能留在主槽位）。
  /// 只按槽位判定会漏掉 ② ⇒ 状态栏把局域网连接显示成「互联网服务器已连接」
  /// （2026-11-08 用户实测反馈）。
  ///
  /// 判定范围：10.0.0.0/8、172.16.0.0/12、192.168.0.0/16、127.0.0.0/8、
  /// 169.254.0.0/16，以及 IPv6 的 ::1 与 fc00::/7（ULA）。
  static bool isLanAddress(String url) {
    final raw = url.trim();
    if (raw.isEmpty) return false;
    var host = raw;
    try {
      final parsed = Uri.parse(raw);
      if (parsed.host.isNotEmpty) host = parsed.host;
    } catch (_) {
      // 非法 URI ⇒ 直接按原串判定。
    }
    final ipv4 = RegExp(
      r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$',
    ).firstMatch(host);
    if (ipv4 != null) {
      final a = int.tryParse(ipv4.group(1)!) ?? -1;
      final b = int.tryParse(ipv4.group(2)!) ?? -1;
      if (a == 10 || a == 127) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 192 && b == 168) return true;
      if (a == 169 && b == 254) return true;
      return false;
    }
    final h = host.toLowerCase();
    if (h == '::1') return true;
    if (h.startsWith('fc') || h.startsWith('fd')) return true;
    return false;
  }

  /// 判断服务器地址的主机部分是否为 IPv4/IPv6 地址。
  static bool isIpAddress(String url) {
    try {
      final uri = Uri.parse(url);
      final host = uri.host;
      if (host.isEmpty) return false;
      // 简单 IPv4 正则校验。
      final ipv4RegExp = RegExp(
        r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$',
      );
      if (ipv4RegExp.hasMatch(host)) {
        return host.split('.').every((part) {
          final n = int.tryParse(part);
          return n != null && n >= 0 && n <= 255;
        });
      }
      // IPv6 包含冒号即可识别。
      if (host.contains(':')) return true;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 仅删除旧账号键，保留服务器地址等全局键。
  static Future<void> clearLegacyAccountData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_usernameKey);
    await prefs.remove(_passwordKey);
    await prefs.remove(_cookiesKey);
  }

  // ===================== Windows 窗口设置 =====================

  static Future<bool> getWindowsFullscreenAlwaysOnTop() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_windowsFullscreenAlwaysOnTopKey) ?? false;
  }

  static Future<void> setWindowsFullscreenAlwaysOnTop(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_windowsFullscreenAlwaysOnTopKey, value);
  }

  static Future<bool> getWindowsMiniPlayerEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_windowsMiniPlayerEnabledKey) ?? false;
  }

  static Future<void> setWindowsMiniPlayerEnabled(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_windowsMiniPlayerEnabledKey, value);
  }

  // ===================== 服务器自动测速开关 =====================

  static Future<bool> getAutoSelectLowLatencyServer() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoSelectLowLatencyServerKey) ?? true;
  }

  static Future<void> setAutoSelectLowLatencyServer(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoSelectLowLatencyServerKey, value);
  }

  static Future<void> saveDoubanDataSource(DoubanDataSource source) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_doubanDataSourceKey, source.index);
  }

  static Future<DoubanDataSource> getDoubanDataSource() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_doubanDataSourceKey);
    if (index != null && index >= 0 && index < DoubanDataSource.values.length) {
      return DoubanDataSource.values[index];
    }
    return DoubanDataSource.direct;
  }

  static Future<void> savePlayerBackend(PlayerBackendType type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_playerBackendKey, type.name);
  }

  /// 本工程唯一可用的播放后端。**不能** import `player_backend_factory.dart`
  /// 取 `availableBackends`（该文件反过来 import 本文件，会形成循环依赖），
  /// 故在此以常量复述，改动时两处必须同步。
  static const PlayerBackendType _onlyAvailableBackend = PlayerBackendType.mpv;

  /// 历史后端名 "fvp"（libmdk/ffmpeg，已整体移除）。
  /// 老用户 prefs 可能仍存该值，升级后一律纠正为 mpv。
  ///
  /// 该后端已不在 [PlayerBackendType] 枚举里，只能以字面量常量表达；
  /// 读取与迁移路径都据此识别老值。
  static const String _legacyFvpBackendName = 'fvp';

  /// 解析已保存的后端字符串；**任何历史值（null / fvp / exo / vlc）一律
  /// 纠正为 mpv**。
  ///
  /// 这是「升级强制切 mpv」的读取侧兜底：即使迁移函数 [migratePlayerBackendToMpv]
  /// 因故未执行（例如 prefs 被外部工具写回旧值），读取路径也不会把用户留在
  /// 「选了已移除后端」的坏状态。
  ///
  /// [name] 仅用于文档意图，不参与判定 —— 保留形参是为了让调用点
  /// 读起来仍是「解析这个存储值」，避免后续有人误以为可以直接返回它。
  static PlayerBackendType _resolveStoredBackend(String? name) {
    // 🔴 历史值优先判定：老用户 prefs 里可能仍存 "fvp"（该后端已移除），
    //   必须先于枚举名匹配处理，否则老值会落到下面的兜底分支。
    if (name == _legacyFvpBackendName) return _onlyAvailableBackend;
    return _onlyAvailableBackend;
  }

  static Future<PlayerBackendType> getPlayerBackend() async {
    final prefs = await SharedPreferences.getInstance();
    return _resolveStoredBackend(prefs.getString(_playerBackendKey));
  }

  static Future<void> saveLivePlayerBackend(PlayerBackendType type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_livePlayerBackendKey, type.name);
  }

  static Future<PlayerBackendType> getLivePlayerBackend() async {
    final prefs = await SharedPreferences.getInstance();
    return _resolveStoredBackend(prefs.getString(_livePlayerBackendKey));
  }

  /// 【tvLegacy fvp -> mpv 升级迁移】把用户已保存的播放后端**强制**改写为 mpv。
  ///
  /// 背景：本工程 1.4.0 起把唯一播放后端从 **fvp** 替换为 **mpv**（官方 mpv 内核
  /// 经本工程 `.mpv-android/` 交叉编译 + 自写 Kotlin/JNI 壳），fvp 插件已从
  /// `pubspec.yaml` 整体摘除。老用户 prefs 里存的是 `"fvp"`（旧版唯一可选值，
  /// 因此几乎人人都是这个值），若不迁移，设置页会显示一个本工程根本没有的后端。
  ///
  /// 与主工程历史上的「尊重用户选择」式迁移不同，这里**必须强制覆盖**：
  /// 因为 mpv 是本工程唯一存在的后端，保留老值不是「尊重选择」而是坏数据。
  /// 覆盖范围（对 [PlayerBackendType] 里的任何历史值一视同仁，
  /// 包括 [_legacyFvpBackendName] 代表的 "fvp"）：
  /// 1. 全局点播后端 `player_backend`；
  /// 2. 全局直播后端 `live_player_backend`；
  /// 3. 所有单视频级后端 `per_video_player_backend_*`（旧版可能逐个记过 fvp）。
  ///
  /// 读取侧 [_resolveStoredBackend] 是同一语义的兜底，两者共同保证
  /// 「无论 prefs 里是什么，运行时永远是 mpv」。
  static const String _mpvMigrationKey = 'player_backend_migrated_to_mpv_v1';

  static Future<void> migratePlayerBackendToMpv() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_mpvMigrationKey) ?? false) return;

    // 无论当前存的是历史 "fvp"（[_legacyFvpBackendName]）还是其它历史值，
    // 一律覆盖为 mpv。
    await prefs.setString(_playerBackendKey, _onlyAvailableBackend.name);
    await prefs.setString(_livePlayerBackendKey, _onlyAvailableBackend.name);

    // 清掉所有单视频级后端记录：本工程只有 mpv，留着旧值只会在
    // 设置页/诊断日志里显示成「每集单独设过后端」的假象。
    final perVideoKeys = prefs
        .getKeys()
        .where((k) => k.startsWith(_perVideoPlayerBackendPrefix))
        .toList();
    for (final k in perVideoKeys) {
      await prefs.remove(k);
    }

    await prefs.setBool(_mpvMigrationKey, true);
  }

  /// 直播默认后端历史迁移：旧版本曾多次调整过 Android 的直播默认后端。
  /// 本迁移仅保证只执行一次，不再强制改动用户的已保存选择——
  /// 无保存项的用户会自然落到当前默认，已保存过的用户保持不变（尊重其选择）。
  ///
  /// 注意：[_livePlayerBackendMigratedKey] 的字面值是历史 prefs 键名，
  /// 改名会导致该迁移对已迁移过的用户再执行一次，故**保持原样**。
  static const String _livePlayerBackendMigratedKey =
      'live_player_backend_migrated_to_fvp';

  static Future<void> migrateLivePlayerBackendDefault() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_livePlayerBackendMigratedKey) ?? false) return;
    // 不强制清除任何已保存值：新默认由 [_platformDefaultLiveBackend] 提供，
    // 仅记录迁移已完成避免重复执行。
    await prefs.setBool(_livePlayerBackendMigratedKey, true);
  }

  static Future<void> saveAutoSkipOpeningEnding(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoSkipOpeningEndingKey, enabled);
  }

  static Future<bool> getAutoSkipOpeningEnding() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoSkipOpeningEndingKey) ?? true;
  }

  static Future<void> saveAutoPlayNextEpisode(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoPlayNextEpisodeKey, enabled);
  }

  static Future<bool> getAutoPlayNextEpisode() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoPlayNextEpisodeKey) ?? true;
  }

  static Future<void> saveDefaultQuality(String quality) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_defaultQualityKey, quality);
  }

  static Future<String> getDefaultQuality() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_defaultQualityKey) ?? '自动';
  }

  static Future<void> saveAutoSwitchPlayer(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoSwitchPlayerKey, enabled);
  }

  static Future<bool> getAutoSwitchPlayer() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoSwitchPlayerKey) ?? true;
  }

  static Future<void> saveAutoSwitchSource(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoSwitchSourceKey, enabled);
  }

  static Future<bool> getAutoSwitchSource() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoSwitchSourceKey) ?? true;
  }

  static Future<void> saveAutoSpeedTest(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoSpeedTestKey, enabled);
  }

  static Future<bool> getAutoSpeedTest() async {
    final prefs = await SharedPreferences.getInstance();
    // 默认开启自动测速，与历史行为保持一致。
    return prefs.getBool(_autoSpeedTestKey) ?? true;
  }

  static Future<void> saveLogEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_logEnabledKey, enabled);
  }

  static Future<bool> getLogEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    // 默认关闭文件日志，避免长期占用存储。
    return prefs.getBool(_logEnabledKey) ?? false;
  }

  static Future<void> saveAutoSwitchSourceTimeout(int seconds) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_autoSwitchSourceTimeoutKey, seconds);
  }

  static Future<int> getAutoSwitchSourceTimeout() async {
    final prefs = await SharedPreferences.getInstance();
    var value = prefs.getInt(_autoSwitchSourceTimeoutKey) ?? 15;
    // 旧版本允许选择 5 秒，现最短为 10 秒，自动迁移旧配置
    if (value < 10) {
      value = 10;
      await prefs.setInt(_autoSwitchSourceTimeoutKey, value);
    }
    return value;
  }

  static Future<void> saveM3u8ProxyUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_m3u8ProxyUrlKey, url.trim());
  }

  static Future<String> getM3u8ProxyUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_m3u8ProxyUrlKey) ?? '';
  }

  static Future<void> saveHardwareDecoding(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_hardwareDecodingKey, enabled);
  }

  static Future<bool> getHardwareDecoding() async {
    final prefs = await SharedPreferences.getInstance();
    // 默认开启硬件解码，用户可在播放器设置中手动关闭。
    return prefs.getBool(_hardwareDecodingKey) ?? true;
  }

  /// 搜索结果聚合开关（1.4.2 新增，F2）。
  ///
  /// 默认开启：同一部影片（标题 + 年份相同）的多个来源合并为一条结果卡片，
  /// 进入详情页后可切换不同源。关闭后完全回到「每源一条」的旧行为。
  static Future<bool> getAggregateSearch() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_aggregateSearchKey) ?? true;
  }

  static Future<void> saveAggregateSearch(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_aggregateSearchKey, enabled);
  }

  /// 详情页首段预取开关（1.4.2 新增，F1）。
  ///
  /// 默认开启：从播放记录进入详情页时，提前预取该源的首段分片，
  /// 点播放时起播更快。关闭后不做任何预取请求。
  static Future<bool> getPrecacheOnDetail() async {
    final prefs = await SharedPreferences.getInstance();
    // 🔴🔴🔴 2026-11-06：**默认关闭**「详情页首段预取」。
    //   用户明确要求：详情页预载改为默认关闭（用户可自行在设置里打开）。
    //   ⚠️ 只改**默认值**（未写过该项的用户生效）；已写过 true/false 的用户保持原值。
    return prefs.getBool(_precacheOnDetailKey) ?? false;
  }

  static Future<void> savePrecacheOnDetail(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_precacheOnDetailKey, enabled);
  }

  static Future<void> saveBufferProfile(BufferProfile profile) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_bufferProfileKey, profile.index);
  }

  static Future<BufferProfile> getBufferProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_bufferProfileKey);
    if (index != null && index >= 0 && index < BufferProfile.values.length) {
      return BufferProfile.values[index];
    }
    return BufferProfile.standard;
  }

  static Future<void> saveLunaTvLiveEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_lunaTvLiveEnabledKey, enabled);
  }

  static Future<bool> getLunaTvLiveEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_lunaTvLiveEnabledKey) ?? true;
  }

  /// 直播源缓存时间（小时），默认 24 小时（1 天）。
  static Future<int> getLiveSourceCacheHours() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_liveSourceCacheHoursKey) ?? 24;
  }

  /// 保存直播源缓存时间（小时）。
  static Future<void> saveLiveSourceCacheHours(int hours) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_liveSourceCacheHoursKey, hours);
  }

  /// 是否加载 EPG 节目单（含时移 catchup 信息），默认开启。
  ///
  /// 关闭后进入直播页只拉取频道列表并立即播放，不在后台拉取节目单/时移元数据，
  /// 以降低直播连接耗时；开启时（默认）频道列表就绪后立即开播，
  /// 节目单与时移信息在后台异步加载并刷新。
  static Future<bool> getEpgLoadEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_epgLoadEnabledKey) ?? true;
  }

  static Future<void> saveEpgLoadEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_epgLoadEnabledKey, enabled);
  }

  /// 本地 M3U8 代理总开关，默认开启。
  ///
  /// 关闭后点播 M3U8 直接播放原始地址，不经过本地代理；用于排查代理导致的
  /// 播放卡顿/兼容问题（例如部分设备对本地代理不兼容时）。
  static Future<bool> getLocalProxyEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_localProxyEnabledKey) ?? false;
  }

  static Future<void> saveLocalProxyEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_localProxyEnabledKey, enabled);
  }

  /// 无缝换台总开关，默认关闭。
  ///
  /// 开启后换台不会立即黑屏：当前频道画面保持播放，目标频道在后台预载，
  /// 首帧就绪（或达到 [seamlessSwitchTimeoutMs] 超时）后再切换画面。
  /// 注意：预载期间会同时解码两路直播流，消耗更多流量与设备性能。
  /// 关闭时恢复传统换台（立即切换、期间黑屏加载）。
  static Future<bool> getSeamlessChannelSwitch() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_seamlessChannelSwitchKey) ?? false;
  }

  static Future<void> saveSeamlessChannelSwitch(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_seamlessChannelSwitchKey, enabled);
  }

  /// 无缝换台预载超时（毫秒）。超时后无论是否就绪都立即切换，避免久等。
  static const int seamlessSwitchTimeoutMs = 3000;

  /// FCC 快速换台开关，默认关闭。
  ///
  /// 开启后如果直播源（M3U 属性）提供了 FCC 地址，换台时优先使用 FCC 地址
  /// 拉流以缩短首帧时间；未提供 FCC 地址的频道自动回退到普通地址。
  static Future<bool> getFccFastSwitch() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_fccFastSwitchKey) ?? false;
  }

  static Future<void> saveFccFastSwitch(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_fccFastSwitchKey, enabled);
  }

  static String _perVideoBackendKey(String source, String id) {
    return '$_perVideoPlayerBackendPrefix${source}_$id';
  }

  static Future<void> savePlayerBackendForVideo(
    String source,
    String id,
    PlayerBackendType type,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_perVideoBackendKey(source, id), type.name);
  }

  /// 🔴 2026-11-04（1.4.2）读取「按视频保存的后端」的**原始值**（未保存过返回 null）。
  ///
  /// 与 [getPlayerBackendForVideo] 的区别：后者在未保存时返回 fallback（平台默认），
  /// 无法区分「用户明确选了 X」与「从没选过」；
  /// 而「继续播放」需要这个区分 —— 没选过时应当**沿用播放记录里上次用的后端**。
  static Future<PlayerBackendType?> getStoredPlayerBackendForVideo(
    String source,
    String id,
  ) async {
    if (source.isEmpty || id.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_perVideoBackendKey(source, id));
    if (name == null || name.isEmpty) return null;
    for (final e in PlayerBackendType.values) {
      if (e.name == name) return e;
    }
    return null;
  }

  static Future<PlayerBackendType> getPlayerBackendForVideo(
    String source,
    String id, {
    PlayerBackendType? fallback,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_perVideoBackendKey(source, id));
    // 单视频级设置同样强制收敛到 mpv（旧版可能存了已移除的历史后端）。
    return _resolveStoredBackend(name);
  }

  static Future<void> saveSkippedVersion(String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_skippedVersionKey, version);
  }

  static Future<String?> getSkippedVersion() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_skippedVersionKey);
  }

  static Future<void> saveLastUpdateCheckTime(DateTime time) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_lastUpdateCheckTimeKey, time.millisecondsSinceEpoch);
  }

  static Future<DateTime?> getLastUpdateCheckTime() async {
    final prefs = await SharedPreferences.getInstance();
    final ms = prefs.getInt(_lastUpdateCheckTimeKey);
    if (ms == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// 获取默认更新渠道：'domestic' 或 'github'，未设置时默认返回 'domestic'。
  static Future<String> getDefaultUpdateChannel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_defaultUpdateChannelKey) ?? 'domestic';
  }

  /// 保存默认更新渠道：'domestic' 或 'github'。
  static Future<void> saveDefaultUpdateChannel(String channel) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_defaultUpdateChannelKey, channel);
  }

  /// 是否已完成首次进入首页的全量刷新。
  static Future<bool> isHomeFirstEntryCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_homeFirstEntryCompletedKey) ?? false;
  }

  /// 标记首次进入首页的全量刷新已完成。
  static Future<void> markHomeFirstEntryCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_homeFirstEntryCompletedKey, true);
  }

  /// 重置首次进入首页刷新标记，用于每次 App 启动后强制重新从云端刷新。
  static Future<void> resetHomeFirstEntryCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_homeFirstEntryCompletedKey, false);
  }

  // ===================== Bangumi 代理设置 =====================

  static BangumiApiProxyType? get cachedBangumiApiProxyType =>
      _cachedBangumiApiProxyType;
  static String? get cachedBangumiApiProxyUrl => _cachedBangumiApiProxyUrl;
  static BangumiImageProxyType? get cachedBangumiImageProxyType =>
      _cachedBangumiImageProxyType;
  static String? get cachedBangumiImageProxyUrl => _cachedBangumiImageProxyUrl;

  static Future<void> reloadBangumiProxyCache() async {
    _cachedBangumiApiProxyType = await getBangumiApiProxyType();
    _cachedBangumiApiProxyUrl = await getBangumiApiProxyUrl();
    _cachedBangumiImageProxyType = await getBangumiImageProxyType();
    _cachedBangumiImageProxyUrl = await getBangumiImageProxyUrl();
  }

  static Future<BangumiApiProxyType> getBangumiApiProxyType() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_bangumiApiProxyTypeKey);
    if (index != null &&
        index >= 0 &&
        index < BangumiApiProxyType.values.length) {
      return BangumiApiProxyType.values[index];
    }
    return BangumiApiProxyType.cmliussss;
  }

  static Future<void> saveBangumiApiProxyType(BangumiApiProxyType value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_bangumiApiProxyTypeKey, value.index);
    _cachedBangumiApiProxyType = value;
  }

  static Future<String> getBangumiApiProxyUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_bangumiApiProxyUrlKey) ?? '';
  }

  static Future<void> saveBangumiApiProxyUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_bangumiApiProxyUrlKey, url.trim());
    _cachedBangumiApiProxyUrl = url.trim();
  }

  static Future<BangumiImageProxyType> getBangumiImageProxyType() async {
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getInt(_bangumiImageProxyTypeKey);
    if (index != null &&
        index >= 0 &&
        index < BangumiImageProxyType.values.length) {
      return BangumiImageProxyType.values[index];
    }
    return BangumiImageProxyType.cmliussss;
  }

  static Future<void> saveBangumiImageProxyType(
    BangumiImageProxyType value,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_bangumiImageProxyTypeKey, value.index);
    _cachedBangumiImageProxyType = value;
  }

  static Future<String> getBangumiImageProxyUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_bangumiImageProxyUrlKey) ?? '';
  }

  static Future<void> saveBangumiImageProxyUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_bangumiImageProxyUrlKey, url.trim());
    _cachedBangumiImageProxyUrl = url.trim();
  }
}
