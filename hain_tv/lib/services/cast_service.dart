import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/play_record.dart';
import '../utils/app_logger.dart';

/// 🔴 2026-11-04（1.4.2 · F3）手机 → TV 局域网播放记录分享。
///
/// ## 范围（用户明确约束）
///   · **仅局域网**：目标必须是私有网段裸 IP（10/8、172.16/12、192.168/16），
///     拒绝公网 IP 与域名；
///   · **不做云端中转 / 打洞 / 跨网投屏**，手机与 TV 必须处于同一内网；
///   · 手机端是**纯 HTTP 客户端**，不常驻任何后台服务。
///
/// ## 协议
///   `POST http://<TV_IP>:5025/api/command/cast`
///   body: `{title, year, source, sourceName, vodId, cover, episodeIndex,
///           totalEpisodes, playTime, totalTime, searchTitle, doubanId, deviceName}`
///   resp: `{"status":"ok","received":true}`

/// 🔴 2026-11-04：局域网扫描得到的电视设备。
class CastDevice {
  /// 设备 IP（不含端口）。
  final String host;

  /// 设备端口（TV 端固定 5025）。
  final int port;

  /// 设备名称（来自 TV 端 /api/info 的 deviceName，失败时为 IP 兜底）。
  final String name;

  const CastDevice({
    required this.host,
    this.port = 5025,
    required this.name,
  });

  /// `host:port` 形式，可直接用于 [CastService.sendCast]。
  String get hostPort => '$host:$port';

  @override
  String toString() => 'CastDevice($hostPort, $name)';
}

class CastService {
  CastService._();

  static const String _devicesKey = 'cast_devices';
  static const int _defaultPort = 5025;

  /// 🔴 2026-11-04：局域网自动发现（手机 → TV 设备扫描）。
  ///
  /// 实现方式：**对手机当前所在网段做 TCP 端口连通性探测**。
  ///   · 先用 [NetworkInterface] 找出本机的局域网 IPv4；
  ///   · 对同网段（/24）逐个尝试连接 TV 端固定端口 5025；
  ///   · 端口可连通的候选再发一次 `GET /api/info` 取回 `deviceName`。
  ///
  /// 说明：TV 端已在 5025 上常驻 HTTP 服务（见 remote_input_service.dart
  ///   的 `/api/info`），故此处无需额外的 mDNS/组播协议，也不会引入新依赖。
  ///
  /// 返回值：发现的设备列表（可能为空，表示扫不到）。
  static Future<List<CastDevice>> discoverDevices({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final ports = await _scanSubnetHosts(timeout: timeout);
    final devices = <CastDevice>[];
    for (final host in ports) {
      final name = await _queryDeviceName(host);
      devices.add(CastDevice(host: host, name: name ?? host));
    }
    // 排序：先按名称再按 IP，保证展示稳定。
    devices.sort((a, b) => a.hostPort.compareTo(b.hostPort));
    return devices;
  }

  /// 扫描本机所在 /24 网段，返回端口可连通的候选 IP 列表。
  static Future<List<String>> _scanSubnetHosts({
    required Duration timeout,
  }) async {
    final subnets = await _localIPv4Subnets();
    if (subnets.isEmpty) return const [];

    // 单个主机的连接超时：整体扫描预算有限，取 300ms 足够区分「开着」与「没开」。
    const perHostTimeout = Duration(milliseconds: 300);
    // 并发探测数量：一次性扫 254 个地址太慢，分批并发才够快。
    const concurrency = 48;
    final deadline = DateTime.now().add(timeout);

    final targets = <String>[
      for (final subnet in subnets)
        for (var host = 1; host <= 254; host++) '$subnet.$host',
    ];

    final found = <String>{};
    for (var i = 0; i < targets.length; i += concurrency) {
      final batch = targets.sublist(
        i,
        (i + concurrency > targets.length) ? targets.length : i + concurrency,
      );
      final results = await Future.wait(
        batch.map(
          (ip) => _isPortOpen(ip, _defaultPort, perHostTimeout)
              .then((ok) => ok ? ip : null)
              .catchError((_) => null),
        ),
      );
      for (final ip in results) {
        if (ip != null) found.add(ip);
      }
      // 超出总预算则提前收手，交给 UI 走手动输入兜底。
      if (DateTime.now().isAfter(deadline)) break;
    }
    return found.toList();
  }

  /// 取本机所有非回环 IPv4，并截取前三段作为 /24 网段前缀。
  static Future<List<String>> _localIPv4Subnets() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final prefixes = <String>{};
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length != 4) continue;
          // 跳过回环与 0 号网段
          if (parts[0] == '127' || parts[0] == '0') continue;
          prefixes.add(parts.take(3).join('.'));
        }
      }
      return prefixes.toList();
    } catch (e) {
      AppLogger.log('CastService', '获取本机网段失败: $e');
      return const [];
    }
  }

  /// 探测指定主机端口是否可连通（TCP）。
  static Future<bool> _isPortOpen(
    String host,
    int port,
    Duration timeout,
  ) async {
    Socket? socket;
    try {
      socket = await Socket.connect(host, port, timeout: timeout);
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  /// 读取 TV 端设备名（`GET /api/info`），失败返回 null。
  static Future<String?> _queryDeviceName(String host) async {
    try {
      final response = await http
          .get(
            Uri.parse('http://$host:$_defaultPort/api/info'),
          )
          .timeout(const Duration(seconds: 2));
      if (response.statusCode != 200) return null;
      final body = jsonDecode(response.body);
      if (body is! Map) return null;
      final name = (body['deviceName'] as String? ?? '').trim();
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// 最近使用过的设备（`host:port` 列表，最多 8 条）。
  static Future<List<String>> getRecentDevices() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(_devicesKey) ?? const <String>[];
    return list;
  }

  static Future<void> saveDevice(String hostPort) async {
    final value = hostPort.trim();
    if (value.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final list = [...(prefs.getStringList(_devicesKey) ?? const <String>[])];
    list.remove(value);
    list.insert(0, value);
    if (list.length > 8) list.removeRange(8, list.length);
    await prefs.setStringList(_devicesKey, list);
  }

  static Future<void> clearDevices() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_devicesKey);
  }

  /// 校验目标地址：**只允许局域网私有网段裸 IP**。
  ///
  /// 返回 null 表示合法；否则返回错误文案。
  static String? validateHostPort(String input) {
    final raw = input.trim();
    if (raw.isEmpty) return '请输入电视的 IP 地址';
    // 允许用户直接带端口
    final parts = raw.split(':');
    if (parts.length > 2) return '地址格式不正确，例：192.168.1.20';
    final host = parts[0].trim();
    if (parts.length == 2) {
      final port = int.tryParse(parts[1].trim());
      if (port == null || port <= 0 || port > 65535) return '端口号不正确';
    }
    if (host.isEmpty) return '请输入电视的 IP 地址';
    if (host.contains('.') && !_isIpv4(host)) {
      return '只支持局域网 IP 地址（不能填域名）';
    }
    if (!_isPrivateIpv4(host)) {
      return '只支持局域网 IP（10.x / 172.16-31.x / 192.168.x）';
    }
    return null;
  }

  static bool _isIpv4(String s) {
    final segs = s.split('.');
    if (segs.length != 4) return false;
    for (final seg in segs) {
      final v = int.tryParse(seg);
      if (v == null || v < 0 || v > 255) return false;
      if (seg.length > 1 && seg.startsWith('0')) return false;
    }
    return true;
  }

  /// 是否私有网段（10/8、172.16/12、192.168/16）。
  static bool _isPrivateIpv4(String host) {
    if (!_isIpv4(host)) return false;
    final segs = host.split('.').map((e) => int.parse(e)).toList();
    if (segs[0] == 10) return true;
    if (segs[0] == 172 && segs[1] >= 16 && segs[1] <= 31) return true;
    if (segs[0] == 192 && segs[1] == 168) return true;
    return false;
  }

  /// 把 `IP` 或 `IP:端口` 规整为 `host:port`。
  static String normalizeHostPort(String input, {int defaultPort = _defaultPort}) {
    final raw = input.trim();
    final idx = raw.lastIndexOf(':');
    if (idx > 0) {
      final host = raw.substring(0, idx).trim();
      final port = int.tryParse(raw.substring(idx + 1).trim());
      if (port != null && port > 0 && port <= 65535) {
        return '$host:$port';
      }
    }
    return '$raw:$defaultPort';
  }

  /// 把播放记录推送到指定 TV。
  ///
  /// 成功返回 null；失败返回可直接展示给用户的错误文案。
  static Future<String?> sendCast({
    required String hostPort,
    required PlayRecord record,
    String deviceName = '海因影视 手机',
  }) async {
    final target = normalizeHostPort(hostPort);
    final invalid = validateHostPort(target);
    if (invalid != null) return invalid;

    final payload = <String, dynamic>{
      'title': record.title,
      'year': record.year,
      'source': record.source,
      'sourceName': record.sourceName,
      'vodId': record.id,
      'cover': record.cover,
      'episodeIndex': record.index,
      'totalEpisodes': record.totalEpisodes,
      'playTime': record.playTime,
      'totalTime': record.totalTime,
      'searchTitle': record.searchTitle.isNotEmpty ? record.searchTitle : record.title,
      'doubanId': record.doubanId ?? '',
      'deviceName': deviceName,
    };

    try {
      final response = await http
          .post(
            Uri.parse('http://$target/api/command/cast'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) {
        return '电视返回错误（${response.statusCode}）';
      }
      final body = jsonDecode(response.body);
      if (body is! Map) return '电视返回数据异常';
      if (body['status'] != 'ok') {
        final err = body['error'];
        return err is String && err.isNotEmpty ? err : '电视未接受该请求';
      }
      await saveDevice(target);
      return null;
    } on http.ClientException catch (e) {
      AppLogger.log('CastService', '分享失败（连接错误）: $e');
      return '未找到电视，请确认手机与电视处于同一局域网';
    } catch (e) {
      AppLogger.log('CastService', '分享失败: $e');
      return '分享失败：$e';
    }
  }
}
