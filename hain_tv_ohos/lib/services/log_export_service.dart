import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 日志导出服务（鸿蒙）。
///
/// 鸿蒙移动版的日志写在 `getExternalStorageDirectory()/app_logs/` 下
/// （见 [AppLogger] 的 ohos 分支），路径形如
/// `/storage/Users/currentUser/<...>/app_logs/hain_tv_2026-12-03.log`。
/// 该目录虽然「用户可见」，但鸿蒙文件管理器不给三方应用写入**其它**目录的
/// 权限 —— 用户想把日志挪到「下载」或自建文件夹时没有入口。
///
/// 本服务通过原生通道 `hain_tv/log_export` 调系统
/// `DocumentViewPicker.save()`，弹文件管理器的**保存位置选择器**，
/// 用户可任选一个文件夹（下载 / 文档 / 自建目录），原生侧再把沙箱里的日志
/// 复制过去。这样「导出到鸿蒙其他文件夹」就落到系统授权后的 URI 上，
/// 不触碰权限红线。
class LogExportService {
  LogExportService._();

  static const MethodChannel _channel = MethodChannel('hain_tv/log_export');

  /// 导出结果。
  ///
  /// [cancelled] 与 [ok] 互斥：用户在系统选择器里按返回键取消时
  /// `ok=false, cancelled=true`，调用方据此提示「已取消」而不是报错。
  static bool get isSupported => Platform.operatingSystem == 'ohos';

  /// 把 [srcPath] 指向的日志文件导出到用户选定的文件夹。
  ///
  /// 返回 `(ok, cancelled, uri, message)`：
  /// - `ok=true` —— 已复制成功，[uri] 是目标文件的 URI；
  /// - `ok=false, cancelled=true` —— 用户取消；
  /// - `ok=false, cancelled=false` —— 失败，[message] 是原因。
  static Future<LogExportResult> export({
    required String srcPath,
    String? fileName,
  }) async {
    if (!isSupported) {
      return const LogExportResult(
        ok: false,
        cancelled: false,
        message: '仅鸿蒙端支持导出到其它文件夹',
      );
    }
    if (srcPath.isEmpty || !File(srcPath).existsSync()) {
      return const LogExportResult(
        ok: false,
        cancelled: false,
        message: '日志文件不存在，请先开启「获取日志」并产生内容',
      );
    }
    final name = (fileName == null || fileName.isEmpty)
        ? srcPath.split(Platform.pathSeparator).last
        : fileName;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'exportLog',
        {'srcPath': srcPath, 'fileName': name},
      );
      if (raw == null) {
        return const LogExportResult(
          ok: false,
          cancelled: false,
          message: '系统未返回导出结果',
        );
      }
      final ok = raw['ok'] == true;
      final cancelled = raw['cancelled'] == true;
      final uri = (raw['uri'] as String?) ?? '';
      debugPrint('[LogExport] export ok=$ok cancelled=$cancelled uri=$uri');
      return LogExportResult(
        ok: ok,
        cancelled: cancelled,
        uri: uri,
        message: ok
            ? '日志已导出'
            : (cancelled ? '已取消导出' : '导出失败'),
      );
    } on PlatformException catch (e) {
      debugPrint('[LogExport] 导出失败: ${e.code} ${e.message}');
      return LogExportResult(
        ok: false,
        cancelled: false,
        message: e.message?.isNotEmpty == true ? e.message! : '导出失败(${e.code})',
      );
    } catch (e) {
      debugPrint('[LogExport] 导出异常: $e');
      return LogExportResult(
        ok: false,
        cancelled: false,
        message: '导出异常: $e',
      );
    }
  }
}

/// [LogExportService.export] 的结果。
class LogExportResult {
  const LogExportResult({
    required this.ok,
    required this.cancelled,
    this.uri = '',
    this.message = '',
  });

  final bool ok;
  final bool cancelled;
  final String uri;
  final String message;
}
