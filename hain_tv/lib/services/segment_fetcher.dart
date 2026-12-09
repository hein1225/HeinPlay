// ═══════════════════════════════════════════════════════════════════════════
// 🔴 2026-11-09：常驻「分片回源下载器」Isolate（真机 ANR 根治）
//
// 【真机实锤】创维 BA001（Amlogic 5×A53@2.0GHz，Android 11）上点「继续播放」
//   （= 起播定位 open(startAt≠0)）必卡死 → ANR → 进程被杀；「从头播放」与
//   「播放中手动 seek 到同一位置」都正常。官方发布版 1.4.1 同样复现。
//
// 【证据链】
//   1) ANR 线程快照：CPU 100% 全在 Android 主线程（= Flutter UI isolate）的
//      Dart 代码里，mpv / MediaCodec / 解码线程 ≈ 0（→ 与 mpv 渲染、软解、
//      源编码、播放器 UI 都无关）。
//   2) 符号化后的 Dart 栈（用未 strip 的 libapp.so + llvm-addr2line 还原）：
//        LocalM3u8Proxy._pumpPrimeWorkers
//        LocalM3u8Proxy.primePrefetchAt
//        MpvBackend.open
//        → dart:async 的 Future 完成传播链（无限重复）
//      ⇒ 卡点就是**起播定位触发的 prime 预热回源**。
//   3) 同步落盘探针：prime 的 4 路 worker 全部停在 `getStart`（单次 HTTPS
//      超过 20 秒未返回），且期间连 1 秒一次的心跳 Timer 都不执行。
//
// 【根因】dart:io 的 **TLS 握手是在 isolate 线程上同步执行**的密码学运算
//   （弱 CPU 上单次 0.5~3 秒）。起播定位会一次性 prime「落点窗口 13 段 +
//   头部 4 段」= 17 段、5 路并发 HTTPS（非标端口 65 的 CDN）⇒ 主 isolate 被
//   握手同步占满 ⇒ 定时器 / 心跳 / 输入事件全部停摆 ⇒ UI 冻结 + ANR。
//   性能好的设备 CPU 快数倍才扛得住 —— 这正是「好设备能播、弱机必卡」的
//   原因；纯 Dart AES 解密（0.1 段/秒）与 mpv 渲染后端均已排除。
//
// 【修法】把代理侧**所有回源 HTTPS** 搬到这个常驻 Isolate：
//   · 主 isolate 只做「发任务 + 等结果 + 转发字节」，**再也不碰 TLS 握手**；
//   · 下载器内部固定 2 路并发，连接复用（keep-alive）⇒ 每 host 只握手一次；
//   · 只 spawn 一次，且在**应用启动时**就 spawn（避开播放路径上的同步开销）。
// ═══════════════════════════════════════════════════════════════════════════

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../utils/app_logger.dart';

/// 任务包：URL + 请求头 + 回复端口。
class _FetchRequest {
  _FetchRequest(this.url, this.headers, this.replyPort, this.method,
      [this.priority = false]);

  final String url;
  final Map<String, String> headers;
  final SendPort replyPort;
  final String method;

  /// 🔴🔴 2026-11-14：**高优先级**请求（播放器当前正在等的那一段）。
  ///
  /// 【为什么需要优先级】
  ///   下载器只有 4 条连接，且所有来源（播放器请求 / 起播预热 / 连续预取）
  ///   共用这 4 条。若不区分优先级，「连续预取」往队列里压 16 段后，
  ///   播放器下一段的请求会排在队尾 ⇒ 播放器要等**十几段**全部发完才开始下载
  ///   ⇒ 播放卡死、缓冲永远为 0。
  ///
  ///   实测（Windows 真机日志 2026-11-14，VLC 后端）：
  ///     20:39:32 proxySegment request: .../YjBimTGI.ts
  ///     20:39:34 proxySegment request: .../2GMrA3Vn.ts   ← 播放器在等
  ///     20:39:36 Prefetch: 命中并缓存 .../YNPeADln.ts      ← 预取在抢带宽
  ///   预取把带宽吃光 ⇒ 播放器每段都要 2~5 秒 ⇒ 完全无缓冲。
  final bool priority;
}

/// 下载器回传的**流式**响应（状态码 + 头部 + 字节流）。
///
/// 用流式而不是整段字节，是为了保持「边下边转发」：播放器请求一个分片时
/// 若必须等整段（3 秒 / 段）下载完才拿到数据，画面就会出现方块感。
class SegmentStreamResponse {
  SegmentStreamResponse(this.statusCode, this.headers, this.stream);

  final int statusCode;
  final Map<String, String> headers;
  final Stream<List<int>> stream;
}

/// 🔴 2026-11-10：下载器失败时回传的**错误详情**（此前只回 null，
/// 导致 Windows 端分片回源失败完全不可见：代理只能报 "Segment fetch failed"）。
class SegmentFetchError {
  SegmentFetchError(this.message, this.stack, {this.inWorker = false});

  final String message;
  final String stack;

  /// 是否发生在常驻下载器 Isolate 内（false = 主 isolate 兜底路径）。
  final bool inWorker;

  @override
  String toString() =>
      'SegmentFetchError(${inWorker ? 'worker' : 'main'}): $message';
}

/// 下载器回传的完整响应（状态码 + 头部 + 字节）。
class SegmentResponse {
  SegmentResponse(this.statusCode, this.headers, this.body);

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List body;
}

/// 常驻下载器 Isolate 的管理单例。
class SegmentFetcher {
  SegmentFetcher._();

  static final SegmentFetcher instance = SegmentFetcher._();

  SendPort? _workerPort;
  Future<void>? _starting;

  /// 已在缓存/正在下载中的请求（同一 URL 去重，避免重复回源）。
  // 同 URL 去重用的原始 future（响应级）。
  final Map<String, Future<SegmentResponse?>> _inflightResp = {};

  /// 确保下载器 Isolate 已就绪（幂等，可重复调用）。
  ///
  /// 建议在**应用启动时**调用一次，把 spawn 的开销挪出播放路径。
  Future<void> ensureStarted() {
    if (_workerPort != null) return Future.value();
    return _starting ??= _start();
  }

  Future<void> _start() async {
    final ready = Completer<void>();
    try {
      final port = ReceivePort();
      // worker 回传自己的 SendPort 后即可用。
      port.listen((msg) {
        if (msg is SendPort) {
          _workerPort = msg;
          if (!ready.isCompleted) ready.complete();
        }
      });
      // 关闭 ReceivePort 会一并关掉 worker，故这里保留监听直到就绪。
      await Isolate.spawn(_segmentWorkerEntry, port.sendPort);
      await ready.future.timeout(const Duration(seconds: 10));
    } catch (e) {
      _starting = null;
      rethrow;
    }
  }

  /// 在下载器 Isolate 中**流式**下载（保持「边下边转发」，避免播放器等整段
  /// 而产生方块感）。失败返回 null。
  ///
  /// 🔴 2026-11-09：跨 isolate **不直接传 Stream**（实测会让同一分片被播放器
  ///   重复请求多次，表现为画面顿挫）。改为**分块零拷贝传输**：
  ///   worker 先回传「状态码 + 头部」，再逐块回传 [TransferableTypedData]，
  ///   最后回传 null 表示结束；主 isolate 把块喂进本地 [StreamController]，
  /// 在下载器 Isolate 中下载一个分片（**整段字节**），失败返回 null。
  ///
  /// 🔴 2026-11-09 修正：此前实现是「跨 isolate 分块流式传输」（逐块发
  ///   [TransferableTypedData]，主 isolate 拼成流）。真机实测该路线会导致
  ///   **分片字节被截断/错位** —— mpv 持续报
  ///     `mpegts: Packet corrupt (stream = 0, dts = ...)`
  ///   画面出现方块/花屏（官方发布版同一源 0 条该告警 ⇒ 确证是本改动引入）。
  ///   跨 isolate 传完整 [Uint8List] 不会错（单次消息、顺序保证）。
  ///
  ///   「等整段才有数据」带来的顿挫，改由**代理侧的预取命中**来消除
  ///   （起播前把落点窗口提前备好，播放器请求时直接命中本地字节）。
  Future<SegmentResponse?> fetchStream(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    bool priority = false,
  }) {
    return fetchResponse(url, headers, method: method, priority: priority);
  }

  /// 在下载器 Isolate 中下载一个分片，返回 [SegmentResponse]（失败返回 null）。
  ///
  /// [priority] = true 表示「**播放器正在等这一段**」⇒ 在下载器内部插到
  /// 队列最前面，优先占用连接。默认 false（预取/预热用）。
  Future<SegmentResponse?> fetchResponse(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    bool priority = false,
  }) async {
    final existing = _inflightResp[url];
    if (existing != null) return existing;

    final completer = Completer<SegmentResponse?>();
    _inflightResp[url] = completer.future;
    try {
      final resp =
          await _fetchRaw(url, headers, method: method, priority: priority);
      if (!completer.isCompleted) completer.complete(resp);
    } catch (e) {
      if (!completer.isCompleted) completer.complete(null);
    } finally {
      _inflightResp.remove(url);
    }
    return completer.future;
  }

  /// **不去重**的回源（直接向下载器 Isolate 下发一个任务）。
  ///
  /// 分块并行路径内部需要回退到单请求时，必须走这里（而不是
  /// [fetchResponse]），否则会命中自己刚注册的去重 future ⇒ **自等死锁**。
  Future<SegmentResponse?> _fetchRaw(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    bool priority = false,
  }) {
    final port = _workerPort;
    if (port == null) {
      // 下载器不可用 ⇒ 退回主 isolate（行为退化，但至少不致于整体失效）。
      return _fetchInMain(url, headers, method);
    }

    final completer = Completer<SegmentResponse?>();
    final reply = ReceivePort();
    reply.listen((msg) {
      reply.close();
      final resp = msg is SegmentResponse ? msg : null;
      if (msg is SegmentFetchError) {
        // 🔴 2026-11-10：把失败原因写进日志（此前只回 null，Windows 端
        // 分片回源失败完全不可见，只能看到 "Segment fetch failed"）。
        AppLogger.log(
          'SegmentFetcher',
          'worker 回源失败 ${msg.message} | ${msg.stack.split('\n').take(3).join(' / ')}',
        );
      }
      if (!completer.isCompleted) completer.complete(resp);
    });
    port.send(
      _FetchRequest(url, headers, reply.sendPort, method, priority),
    );
    return completer.future;
  }

  /// 🔴🔴🔴 2026-11-21：**并行分块下载**（播放器正在等这一段时使用）。
  ///
  /// ## 为什么需要
  ///
  /// 真机日志实证（2026-11-21 18:00:45~18:00:50，mpv 快退后卡 5 秒）：
  /// 目标分片 `plist120.ts`（2.78 MB）从 CDN 回源耗时 5 秒 ⇒ 期间画面
  /// **完全停住**。而同一时刻代理的 4 条连接并发预取时聚合带宽约
  /// 750 KB/s，单连接只有约 190~250 KB/s ⇒ **瓶颈是「单连接带宽」，
  /// 不是总带宽，也不是源站本身慢**。
  ///
  /// ⇒ 解法：把**播放器正在等的那一段**用 N 条连接**并行 Range 分块**拉取，
  /// 拼回整段再交给上层（解密/PTS 平移照旧，语义完全不变）。
  /// 3 块并发 ≈ 3 倍速度 ⇒ 2.78 MB 的等待从 ~5s 降到 ~1.7s。
  ///
  /// ## 兼容与兜底
  ///
  /// · **探测**：先发一个 `Range: bytes=0-1` 的探针。
  ///   - 回 **206** + `Content-Range: bytes 0-1/<总长>` ⇒ 支持 Range ⇒ 走分块。
  ///   - 回 **200**（源站忽略 Range，把整段都发了）⇒ 探针响应**本身就是整段**
  ///     ⇒ 直接用，不浪费任何带宽（这是最常见的源站行为）。
  ///   - 探针失败 ⇒ 退回普通单请求 [fetchResponse]。
  /// · 任一分块回 200（源站对分块 Range 不支持）⇒ 放弃分块，退回单请求。
  /// · 分块长度对不上 ⇒ 放弃分块，退回单请求。
  ///
  /// [parts] 建议 2~4：太多会让源站限流，反而更慢。
  Future<SegmentResponse?> fetchResponseParallel(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    bool priority = true,
    int parts = 3,
  }) async {
    // ① **同 URL 去重**：播放器偶尔会重复请求同一分片（转源、重试），
    //   若不去重就会并行下载两遍 ⇒ 浪费带宽、反而更慢。
    final existing = _inflightResp[url];
    if (existing != null) return existing;
    final completer = Completer<SegmentResponse?>();
    final guarded = completer.future;
    _inflightResp[url] = guarded;
    try {
      final result = await _fetchResponseParallelInner(
        url,
        headers,
        method: method,
        priority: priority,
        parts: parts,
      );
      if (!completer.isCompleted) completer.complete(result);
    } catch (e) {
      if (!completer.isCompleted) completer.complete(null);
    } finally {
      _inflightResp.remove(url);
    }
    return guarded;
  }

  Future<SegmentResponse?> _fetchResponseParallelInner(
    String url,
    Map<String, String> headers, {
    String method = 'GET',
    bool priority = true,
    int parts = 3,
  }) async {
    // ① HEAD 不能用分块（无体）⇒ 直接单请求。
    if (method != 'GET') {
      return _fetchRaw(url, headers, method: method, priority: priority);
    }

    // 1) 探针：只要 2 个字节，同时探明「支不支持 Range + 总长度」。
    final probe = await _fetchRaw(
      url,
      {
        ...headers,
        'Range': 'bytes=0-1',
      },
      method: method,
      priority: priority,
    );
    if (probe == null) {
      // 探针失败 ⇒ 退回普通下载。
      return _fetchRaw(url, headers, method: method, priority: priority);
    }

    if (probe.statusCode != 206) {
      // 源站忽略了 Range（回 200 全量）⇒ 探针响应就是整段，直接用。
      if (probe.statusCode == 200) {
        return probe;
      }
      return _fetchRaw(url, headers, method: method, priority: priority);
    }

    final total = _parseTotalFromContentRange(probe.headers['content-range']);
    if (total == null || total <= 0) {
      return _fetchRaw(url, headers, method: method, priority: priority);
    }

    // 2) 分块并行下载。
    final n = parts < 1 ? 1 : parts;
    final chunkSize = (total + n - 1) ~/ n;
    final futures = <Future<SegmentResponse?>>[];
    for (var i = 0; i < n; i++) {
      final start = i * chunkSize;
      if (start >= total) break;
      final end = (start + chunkSize - 1) < (total - 1)
          ? start + chunkSize - 1
          : total - 1;
      futures.add(_fetchRaw(
        url,
        {
          ...headers,
          'Range': 'bytes=$start-$end',
        },
        method: method,
        priority: priority,
      ));
    }

    final parts2 = await Future.wait(futures);
    final buffers = <Uint8List>[];
    var sum = 0;
    for (final p in parts2) {
      // 任一分块缺失 / 不是 206 / 长度异常 ⇒ 放弃分块，退回单请求。
      if (p == null || p.statusCode != 206) {
        return _fetchRaw(url, headers, method: method, priority: priority);
      }
      buffers.add(p.body);
      sum += p.body.length;
    }
    if (sum != total) {
      return _fetchRaw(url, headers, method: method, priority: priority);
    }

    // 3) 拼回整段（一次性分配，避免多次 grow）。
    final merged = Uint8List(total);
    var offset = 0;
    for (final b in buffers) {
      merged.setRange(offset, offset + b.length, b);
      offset += b.length;
    }

    final outHeaders = <String, String>{...probe.headers};
    outHeaders['content-length'] = '$total';
    outHeaders.remove('content-range');
    return SegmentResponse(200, outHeaders, merged);
  }

  /// 从 `Content-Range: bytes 0-1/12345` 里解析总长度。
  static int? _parseTotalFromContentRange(String? value) {
    if (value == null || value.isEmpty) return null;
    final slash = value.lastIndexOf('/');
    if (slash < 0 || slash + 1 >= value.length) return null;
    final tail = value.substring(slash + 1).trim();
    if (tail == '*') return null;
    return int.tryParse(tail);
  }

  /// 主 isolate 直连回源（仅在下载器不可用时兜底）。
  Future<SegmentResponse?> _fetchInMain(
      String url, Map<String, String> headers, String method) async {
    // 🔴 2026-11-10：同样「失败即换新连接重试一次」（与 worker 同一口径）。
    for (var attempt = 0; attempt < 2; attempt++) {
      final client = http.Client();
      try {
        final req = http.Request(method, Uri.parse(url));
        req.headers.addAll(headers);
        final streamed =
            await client.send(req).timeout(const Duration(seconds: 30));
        final body = await streamed.stream.toBytes();
        return SegmentResponse(
          streamed.statusCode,
          Map<String, String>.from(streamed.headers),
          body,
        );
      } catch (e, st) {
        // 🔴 2026-11-10：兜底路径同样记录原因（此前静默 catch(_) 返回 null）。
        AppLogger.log(
          'SegmentFetcher',
          '主 isolate 兜底回源失败(第${attempt + 1}次) $e | '
          '${st.toString().split('\n').take(3).join(' / ')}',
        );
      } finally {
        client.close();
      }
    }
    return null;
  }
}

/// 构造带方法与请求头的请求。
http.Request _buildRequest(String method, String url, Map<String, String> headers) {
  final req = http.Request(method, Uri.parse(url));
  req.headers.addAll(headers);
  return req;
}

/// 下载器 Isolate 的入口：接收任务，固定 2 路并发，连接复用。
Future<void> _segmentWorkerEntry(SendPort mainPort) async {
  final ready = ReceivePort();
  mainPort.send(ready.sendPort);

  // 4 个 client = 4 条连接（keep-alive 复用）⇒ 每 host 只握手一次。
  // 并发 4 路是 IO 密集（在 worker 线程上，不占 UI 线程），用于保证起播时
  // 落点段与建索引头部段能并行就位，避免起播慢 / 播放方块感。
  //
  // 🔴 2026-11-10（Windows 实测修复）：**常驻连接的复用是回源失败的真凶**。
  //   现象：Windows 端首段回源**秒失败**（代理 502 "Segment fetch failed"），
  //   而在同机用全新 client 直连同一分片完全正常（200 / 218272 bytes）。
  //   差别只有「连接是否被复用」⇒ 复用到了**已被源站关闭的旧连接**时，
  //   TLS/读取会立刻抛错（HandshakeException / SocketException），
  //   于是每一次分片请求都快速失败 ⇒ mpv 报 -13 ⇒ 播放失败。
  //   修法：失败时**丢弃并重建该 client 再重试一次**（新连接 ⇒ 新握手），
  //   仍失败才回传错误。Android 端因源站连接寿命更长不易触发。
  final clients = [http.Client(), http.Client(), http.Client(), http.Client()];
  // 🔴🔴 2026-11-14：**双队列**（播放器请求 / 后台预取）。
  //   4 条连接是硬上限，播放器与预取共用。若混在一个队列里，
  //   连续预取压 8~16 段后，播放器的下一段请求要排到队尾 ⇒
  //   播放器每段都得等十几秒 ⇒ 缓冲恒为 0（VLC 后端实测）。
  final pendingHigh = <Map<String, dynamic>>[];
  final pendingLow = <Map<String, dynamic>>[];
  var running = 0;

  Future<void> runJob(int idx, Map<String, dynamic> job, int attempt) async {
    final url = job['url'] as String;
    final headers = Map<String, String>.from(job['headers'] as Map);
    final reply = job['reply'] as SendPort;
    final method = job['method'] as String;
    try {
      final streamed = await clients[idx]
          .send(_buildRequest(method, url, headers))
          .timeout(const Duration(seconds: 30));
      final body = await streamed.stream.toBytes();
      reply.send(SegmentResponse(
        streamed.statusCode,
        Map<String, String>.from(streamed.headers),
        body,
      ));
    } catch (e, st) {
      if (attempt == 0) {
        // 第一次失败：换一条**全新连接**再试一次（避免复用死连接）。
        try {
          clients[idx].close();
        } catch (_) {}
        clients[idx] = http.Client();
        await runJob(idx, job, 1);
        return;
      }
      // 🔴 2026-11-10：把异常详情回传主 isolate（此前只回 null）。
      reply.send(SegmentFetchError(
        '$e',
        st.toString(),
        inWorker: true,
      ));
    }
  }

  void pump() {
    while (running < clients.length &&
        (pendingHigh.isNotEmpty || pendingLow.isNotEmpty)) {
      // 高优先级（播放器正在等）永远先发。
      final job = pendingHigh.isNotEmpty
          ? pendingHigh.removeAt(0)
          : pendingLow.removeAt(0);
      running++;
      final idx = (job['slot'] as int) % clients.length;
      runJob(idx, job, 0).whenComplete(() {
        running--;
        pump();
      });
    }
  }

  ready.listen((msg) {
    if (msg is _FetchRequest) {
      final job = <String, dynamic>{
        'url': msg.url,
        'headers': msg.headers,
        'reply': msg.replyPort,
        'method': msg.method,
        'slot': running + pendingHigh.length + pendingLow.length,
      };
      if (msg.priority) {
        pendingHigh.add(job);
      } else {
        pendingLow.add(job);
      }
      pump();
    }
  });
}
