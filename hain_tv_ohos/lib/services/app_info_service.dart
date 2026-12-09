import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:win32/win32.dart';

/// 应用版本信息缓存，避免在多处重复异步读取 [PackageInfo]。
class AppInfoService {
  /// 兜底版本号，与 pubspec.yaml 的 version 主版本保持一致。
  /// 当 package_info_plus 与 Windows EXE 均读取失败时，至少保证 UI 能显示版本。
  static const String _fallbackVersion = '1.4.2';

  /// 🔴🔴🔴 2026-12-02：**构建标识（BUILD_TAG）**。
  ///
  /// 【为什么必须有】2026-12-02 的排查卡了很久：同一个版本号 `1.4.1` 下先后
  /// 交付了多个包（09:03、10:20…），**真机日志无法区分装的是哪一个**，
  /// 导致「包里明明有新代码、运行时却打出旧代码路径」的矛盾无法收敛。
  ///
  /// 【它是什么】一个**编译期常量**，由构建脚本用 `--dart-define` 注入，
  /// 形如 `2026-12-02T16:20`（构建时刻）。启动时打一条日志 ⇒
  /// **看日志第一行就知道真机装的是哪一版**，从此不再靠版本号猜。
  ///
  /// 【不影响版本号】`pubspec.yaml` 的 `version:` 与 `app.json5` 的
  /// versionCode/versionName **一律不动**（版本号由用户决定）。
  /// 未注入时为空串（本地 `flutter run` / 未带 define 的构建）。
  static const String buildTag = String.fromEnvironment('BUILD_TAG');

  /// 构建标识的可读形式（未注入时返回「dev」）。
  static String get buildTagLabel => buildTag.isEmpty ? 'dev' : buildTag;

  static String _version = '';
  static String _rawVersion = '';
  static String _platform = '';
  static String _userAgent = '';

  /// 应用版本号（例如 1.1.6），读取失败时返回兜底版本号。
  static String get version => _version.isEmpty ? _fallbackVersion : _version;

  /// 原始版本名（可能包含 flavor 后缀，例如 "1.1.6-tv"）。
  static String get rawVersion => _rawVersion.isEmpty ? _fallbackVersion : _rawVersion;

  /// 当前平台标识，用于更新检测匹配对应 APK：
  /// - windows / linux
  /// - mobile（versionName 包含 -mobile）
  /// - tv（默认）
  ///
  /// 注：tvLegacy（Android 5.0+ / API 21）已迁出为独立工程 hain_tv_legacy/，
  /// 该版本由独立工程自行构建并自行处理更新匹配，主工程不再产出 -tvlegacy 包。
  static String get platform {
    if (_platform.isNotEmpty) return _platform;
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'tv';
  }

  /// 用于 HTTP 请求的 User-Agent。
  static String get userAgent => _userAgent.isEmpty ? 'HainTV/$_fallbackVersion Flutter' : _userAgent;

  /// 在应用启动时初始化，仅首次调用会真正读取平台信息。
  /// 版本号会规范化为 major.minor.patch 格式，去掉 package_info_plus
  /// 可能附带的 +buildNumber 后缀以及 Windows EXE 的第四版本号。
  static Future<void> init() async {
    if (_version.isNotEmpty) return;
    try {
      String? rawVersion;
      if (Platform.isWindows) {
        rawVersion = await _readWindowsExeVersion();
        debugPrint('AppInfoService: Windows EXE 版本=$rawVersion');
      }
      if (rawVersion == null || rawVersion.isEmpty) {
        // 🔴🔴 2026-12-01：**鸿蒙优先走原生通道**读版本号。
        //
        // 【为什么】`package_info_plus` 在鸿蒙上**没有原生实现**
        //   （其 plugin.platforms 不含 ohos）⇒ `PackageInfo.fromPlatform()`
        //   抛 `MissingPluginException`（真机 hilog 2026-12-01 12:34 实锤：
        //   `AppInfoService 初始化失败: MissingPluginException(No implementation
        //   found for method getAll on channel plugins.flutter.io/package_info)`）
        //   ⇒ 版本号只能落到兜底常量 ⇒ 改版本号后鸿蒙包显示的仍是旧版本。
        //
        // 【原生通道】`hain_tv/app_info` → EntryAbility.ets 用 bundleManager
        //   读当前包的 versionName / versionCode。
        rawVersion = await _readOhosVersion();
        if (rawVersion == null || rawVersion.isEmpty) {
          final info = await PackageInfo.fromPlatform();
          rawVersion = info.version;
          debugPrint(
            'AppInfoService: PackageInfo version=${info.version}, buildNumber=${info.buildNumber}',
          );
        } else {
          debugPrint('AppInfoService: 原生通道读到版本=$rawVersion');
        }
      }
      _rawVersion = rawVersion;
      _version = _normalizeVersion(_rawVersion);
      if (_version.isEmpty) {
        _version = _fallbackVersion;
        debugPrint('AppInfoService: 所有读取方式均失败，使用兜底版本=$_version');
      }
      _platform = _resolvePlatform(_rawVersion);
      _userAgent = 'HainTV/$_version Flutter';
      debugPrint('AppInfoService: 最终版本=$_version, platform=$_platform, '
          'BUILD_TAG=${buildTagLabel}');
    } catch (e) {
      debugPrint('AppInfoService 初始化失败: $e');
      _version = _fallbackVersion;
      _platform = Platform.isWindows ? 'windows' : (Platform.isLinux ? 'linux' : 'tv');
      _userAgent = 'HainTV/$_version Flutter';
    }
  }

  /// 根据原始版本名后缀解析平台标识。
  static String _resolvePlatform(String rawVersion) {
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    final lower = rawVersion.toLowerCase();
    if (lower.contains('-mobile')) return 'mobile';
    return 'tv';
  }

  /// 🔴🔴 2026-12-01：通过原生通道 `hain_tv/app_info` 读鸿蒙版本号。
  ///
  /// 【为什么需要】
  ///   `package_info_plus` 在鸿蒙上**没有原生实现** ⇒ `PackageInfo.fromPlatform()`
  ///   抛 `MissingPluginException` ⇒ 版本号只能落到兜底常量。
  ///   真机 hilog 2026-12-01 12:34 实锤：
  ///     `AppInfoService 初始化失败: MissingPluginException(No implementation
  ///      found for method getAll on channel plugins.flutter.io/package_info)`
  ///
  /// 【原生侧】`EntryAbility.ets` 用 `bundleManager.getBundleInfoForSelfSync`
  ///   读当前包的 `versionName`（形如 `1.4.1`）。
  ///
  /// 【为什么必须有超时】
  ///   原生通道异常时 Dart 侧 await 会挂起 ⇒ 拖住整个启动流程。
  ///   ⇒ 2 秒超时，失败即返回 null（调用方回退 package_info_plus）。
  static Future<String?> _readOhosVersion() async {
    try {
      final res = await const MethodChannel('hain_tv/app_info')
          .invokeMapMethod<String, dynamic>('getAppInfo')
          .timeout(const Duration(seconds: 2));
      final name = res?['versionName'] as String?;
      if (name != null && name.isNotEmpty) return name;
      return null;
    } catch (e) {
      debugPrint('AppInfoService: 原生通道读版本失败: $e');
      return null;
    }
  }

  /// 规范化版本号为 major.minor.patch：
  /// - 去掉 +buildNumber 后缀，例如 "1.1.6+11" -> "1.1.6"。
  /// - 去掉 Windows EXE 常见的第四版本号，例如 "1.1.6.11" -> "1.1.6"。
  /// - 去掉 Android flavor 后缀，例如 "1.1.6-tv" / "1.1.6-mobile" -> "1.1.6"。
  /// - 不足 3 段补 0，例如 "1.1" -> "1.1.0"。
  static String _normalizeVersion(String version) {
    if (version.isEmpty) return '';
    final withoutBuild = version.split('+')[0];
    // 仅保留开头的数字和点，去掉 -tv/-mobile 等 flavor 后缀。
    final clean = withoutBuild.replaceFirst(RegExp(r'[^\d.].*$'), '');
    final parts = clean.split('.');
    final normalized = <int>[];
    for (int i = 0; i < 3; i++) {
      normalized.add(i < parts.length ? int.tryParse(parts[i]) ?? 0 : 0);
    }
    return normalized.join('.');
  }

  /// 通过 Win32 API 读取当前 Windows 可执行文件的版本信息。
  /// 优先从 StringFileInfo 的 FileVersion 字段取值。
  static Future<String?> _readWindowsExeVersion() async {
    try {
      final exePath = Platform.resolvedExecutable;
      final pPath = exePath.toPcwstr(allocator: calloc);

      final handle = calloc<Uint32>();
      final sizeResult = GetFileVersionInfoSize(pPath, handle);
      final size = sizeResult.value;
      if (size == 0) {
        free(pPath);
        free(handle);
        return null;
      }

      final data = calloc<Uint8>(size);
      final infoResult = GetFileVersionInfo(pPath, size, data);
      free(pPath);
      free(handle);

      if (!infoResult.value) {
        free(data);
        return null;
      }

      final pBuffer = calloc<Pointer>();
      final pLen = calloc<Uint32>();

      final translationQuery = r'\VarFileInfo\Translation'.toPcwstr(
        allocator: calloc,
      );
      if (!VerQueryValue(data, translationQuery, pBuffer, pLen)) {
        free(translationQuery);
        free(pBuffer);
        free(pLen);
        free(data);
        return null;
      }
      free(translationQuery);

      final translation = pBuffer.value.cast<Uint16>();
      final lang = translation[0].toRadixString(16).padLeft(4, '0');
      final codepage = translation[1].toRadixString(16).padLeft(4, '0');

      final fileVersionQuery =
          '\\StringFileInfo\\$lang$codepage\\FileVersion'.toPcwstr(
            allocator: calloc,
          );
      if (!VerQueryValue(data, fileVersionQuery, pBuffer, pLen)) {
        free(fileVersionQuery);
        free(pBuffer);
        free(pLen);
        free(data);
        return null;
      }
      free(fileVersionQuery);

      final versionPtr = pBuffer.value.cast<Utf16>();
      final version = versionPtr.toDartString();

      free(pBuffer);
      free(pLen);
      free(data);

      return version;
    } catch (e) {
      debugPrint('AppInfoService: 读取 Windows EXE 版本失败: $e');
      return null;
    }
  }
}
