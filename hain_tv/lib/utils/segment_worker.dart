import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import '../services/aes_segment_decryptor.dart';
import '../services/ts_pts_normalizer.dart';

/// 🔴🔴🔴 2026-11-08：后台分片处理 worker（**长驻 isolate + 零拷贝字节传输**）。
///
/// 【为什么不用 `Isolate.run`】
/// `Isolate.run` 每调用一次就 **spawn 一个新 isolate**，并且闭包捕获的
/// `Uint8List` 会走 isolate 消息机制**整块复制**。分片动辄 0.3~2.5MB，
/// 一集 487~1490 段 ⇒ 几百次 spawn + 几百 MB 拷贝，主 isolate 在
/// 「spawn + memcpy」上被占住十几秒 ⇒ Android 主线程饥饿 ⇒ 系统判 ANR
/// （真机实证：`ANR in com.heinplay.hain_tv ... 21206ms / 21131ms`，
///  且卡死窗口内 flutter **零日志输出**）。
///
/// 【本 worker 的做法】
/// · **一个长驻 isolate**：不反复 spawn。
/// · **字节零拷贝**：进/出都用 [TransferableTypedData]（共享内存映射），
///   不再走 isolate 消息复制。
/// · **合并往返**：解密 + 扫 PTS 在 worker 一次做完，明文**留在 worker 里**
///   （按 jobId 缓存），主 isolate 算完 delta 后再用 jobId 令 worker 平移并
///   回传结果 ⇒ 大字节**只进一次、回一次**。
///
/// 【使用约定】
/// ```dart
/// final job = await SegmentWorker.instance.prepare(
///   cipher: TransferableTypedData.fromList([cipherBytes]),
///   key: key, iv: iv, firstProcessedOffset: 0,
/// );
/// final pts = job.pts;                      // 首帧视频 PTS（ms），读不出为 null
/// final shifted = await SegmentWorker.instance.shift(job.jobId, deltaMs);
/// SegmentWorker.instance.release(job.jobId);
/// ```
/// 一次分片处理的句柄。
class SegmentJob {
  final int jobId;
  final int? pts;

  /// 解密后的明文（仅当 prepare 时 `returnBytes: true` 才非空）。
  final Uint8List? bytes;
  SegmentJob(this.jobId, this.pts, this.bytes);
}

class SegmentWorker {
  SegmentWorker._();

  static final SegmentWorker instance = SegmentWorker._();

  SendPort? _port;
  Future<SendPort>? _starting;
  final Map<int, Completer<List<Object?>>> _pending = {};
  int _seq = 0;

  Future<SendPort> _ensurePort() {
    final existing = _port;
    if (existing != null) return Future<SendPort>.value(existing);
    final starting = _starting;
    if (starting != null) return starting;
    final completer = Completer<SendPort>();
    _starting = completer.future;
    (() async {
      try {
        final rp = ReceivePort();
        await Isolate.spawn(
          _segmentWorkerMain,
          rp.sendPort,
          debugName: 'heinplay-segment-worker',
        );
        rp.listen((msg) {
          if (msg is SendPort) {
            _port = msg;
            if (!completer.isCompleted) completer.complete(msg);
            return;
          }
          // 🔴🔴🔴 2026-11-08 修复（**致命**）：worker 的**业务回复**此前无人接收。
          //   rp.listen 只处理了 SendPort 握手，worker 干完活回传的
          //   `[id, payload]` 被直接丢弃 ⇒ `_pending[id]` 里的 Completer
          //   永远不被 complete ⇒ `prepare()` / `shift()` 的 await 永久挂起
          //   ⇒ 代理处理分片时永远等不到解密/PTS 结果 ⇒ 一播放就卡死。
          //   （真机 2026-11-08 21:2x：TV 版一播放即卡死，无任何 flutter 日志。）
          if (msg is List && msg.length >= 2 && msg[0] is int) {
            final id = msg[0] as int;
            final payload = msg[1];
            final waiter = _pending.remove(id);
            if (waiter != null && !waiter.isCompleted) {
              waiter.complete(payload);
            }
          }
        });
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
        // ignore: unnecessary_statements
      } finally {
        _starting = null;
      }
    })();
    return completer.future;
  }

  /// 🔴 2026-11-08：worker 调用一律**带超时**。
  ///
  /// 【为什么必须】worker 是**必经路径**：解密、PES 扫描、PTS 平移都等它。
  ///   若 worker 侧死循环 / 消息丢失 / 任何未预料的挂起，`await` 会**永久**
  ///   悬挂 ⇒ 代理处理分片的请求永远不返回 ⇒ 播放器一直等首帧 ⇒ 表现为
  ///   「一播放就卡死」（且没有任何日志，因为 Dart 侧还在等）。
  ///   加超时后，最坏情况退化为「回退主 isolate 同步处理」，
  ///   表现为慢，而不是永久卡死。
  static const Duration _kCallTimeout = Duration(seconds: 10);

  Future<List<Object?>> _call(List<Object?> message) async {
    final port = await _ensurePort();
    final id = ++_seq;
    final completer = Completer<List<Object?>>();
    _pending[id] = completer;
    try {
      port.send(<Object?>[id, message]);
    } catch (e) {
      _pending.remove(id);
      throw e;
    }
    try {
      return await completer.future.timeout(_kCallTimeout);
    } on TimeoutException {
      _pending.remove(id);
      throw TimeoutException(
        '分片处理 worker 超时（${_kCallTimeout.inSeconds}s）：${message.first}',
      );
    }
  }

  /// 准备一个分片：可选解密 + 扫首帧 PTS。返回的 [Job] 持有 jobId，
  /// 后续可用 [shift] 让 worker 平移同一份明文（**不必再传字节**）。
  Future<SegmentJob> prepare({
    required TransferableTypedData bytes,
    required List<int> key,
    required List<int> iv,
    int firstProcessedOffset = 0,
    bool decrypt = false,
    bool returnBytes = false,
  }) async {
    final reply = await _call(<Object?>[
      'prepare',
      bytes,
      key,
      iv,
      firstProcessedOffset,
      decrypt,
      returnBytes,
    ]);
    final jobId = (reply[0] as int?) ?? 0;
    final pts = reply[1] as int?;
    final ttd = reply[2] as TransferableTypedData?;
    return SegmentJob(jobId, pts, ttd?.materialize().asUint8List());
  }

  /// 令 worker 平移 jobId 对应的明文并回传结果。
  /// 返回 `null` 表示自校验失败（调用方应回退到未平移字节）。
  Future<Uint8List?> shift(int jobId, int deltaMs) async {
    if (deltaMs == 0) return null;
    final reply = await _call(<Object?>['shift', jobId, deltaMs]);
    final ok = (reply[0] as bool?) ?? false;
    if (!ok) return null;
    final ttd = reply[1] as TransferableTypedData?;
    if (ttd == null) return null;
    return ttd.materialize().asUint8List();
  }

  /// 释放 worker 侧缓存的明文（分片处理完必须调用，否则内存持续增长）。
  ///
  /// 🔴 不走 [_call]：这里**不需要等回复**，也不该在 `_pending` 里登记条目
  ///   （每集上千次调用，登记等回复会白白堆积）。worker 的回信没有对应的
  ///   pending，会被监听回调直接忽略。
  void release(int jobId) {
    if (jobId <= 0) return;
    final port = _port;
    if (port == null) return;
    try {
      port.send(<Object?>[++_seq, <Object?>['release', jobId]]);
    } catch (_) {
      // worker 已退出：缓存随之消失，忽略。
    }
  }
}

/// worker isolate 内部缓存的明文（按 jobId）。每个 isolate 有独立副本。
final Map<int, Uint8List> _workerPlainCache = <int, Uint8List>{};

/// worker isolate 入口。
void _segmentWorkerMain(SendPort mainPort) {
  final cmd = ReceivePort();
  mainPort.send(cmd.sendPort);
  cmd.listen((message) {
    if (message is! List || message.length < 2) return;
    final id = message[0] as int;
    final payload = message[1] as List<Object?>;
    final op = payload[0] as String;
    try {
      switch (op) {
        case 'prepare':
          final ttd = payload[1] as TransferableTypedData;
          final key = (payload[2] as List).cast<int>();
          final iv = (payload[3] as List).cast<int>();
          final firstProcessedOffset = (payload[4] as int?) ?? 0;
          final decrypt = (payload[5] as bool?) ?? false;
          final returnBytes = (payload[6] as bool?) ?? false;
          var bytes = ttd.materialize().asUint8List();
          if (decrypt) {
            bytes = decryptAesCbcSegment(
              bytes,
              Uint8List.fromList(key),
              Uint8List.fromList(iv),
              firstProcessedOffset,
            );
          }
          final jobId = id;
          _workerPlainCache[jobId] = bytes;
          final pts = firstPesPtsMs(bytes, videoOnly: true);
          mainPort.send(<Object?>[
            id,
            <Object?>[
              jobId,
              pts,
              returnBytes ? TransferableTypedData.fromList(<Uint8List>[bytes]) : null,
            ],
          ]);
          break;
        case 'shift':
          final jobId = (payload[1] as int?) ?? 0;
          final deltaMs = (payload[2] as int?) ?? 0;
          final plain = _workerPlainCache[jobId];
          if (plain == null || deltaMs == 0) {
            mainPort.send(<Object?>[id, <Object?>[false, null, null]]);
            break;
          }
          final shifted = normalizeTsPts(plain, deltaMs);
          final chk = verifyPtsShift(plain, shifted, deltaMs, videoOnly: true);
          if (!chk.ok) {
            mainPort.send(<Object?>[id, <Object?>[false, null, chk.reason]]);
            break;
          }
          mainPort.send(<Object?>[
            id,
            <Object?>[
              true,
              TransferableTypedData.fromList(<Uint8List>[shifted]),
              null,
            ],
          ]);
          break;
        case 'release':
          final jobId = (payload[1] as int?) ?? 0;
          _workerPlainCache.remove(jobId);
          mainPort.send(<Object?>[id, <Object?>[true]]);
          break;
        default:
          mainPort.send(<Object?>[id, <Object?>[false, null, 'unknown-op']]);
      }
    } catch (e) {
      mainPort.send(<Object?>[id, <Object?>[null, null, '$e']]);
    }
  });
}
