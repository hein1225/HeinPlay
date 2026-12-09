import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes_fast.dart';
import 'package:pointycastle/block/modes/cbc.dart';

import '../utils/app_logger.dart';

/// 🔴🔴🔴 2026-11-21：AES-128-CBC 解密的**后台 Isolate**。
///
/// ## 为什么必须搬到后台
///
/// 本地代理（`LocalM3u8Proxy`）在解密分支里，会对**整个分片**做 AES-CBC 解密：
/// 纯 Dart 的 `CBCBlockCipher.processBlock` 逐块（16 字节）运算，
/// 1.7MB 的分片要跑 **1~2 秒**。这段代码原本跑在**主 isolate** 上，而主 isolate
/// 同时还负责 UI 事件循环 ⇒ 解密期间界面直接卡住。
///
/// 真机日志（2026-11-21 11:26:44~11:26:58）直接印证了这一点：
/// 切换 mpv → vlc 时，主 isolate 连续解密多段分片，
/// **HB-UI 主 isolate 心跳整整停了 14 秒**（tick=106 → tick=107），
/// 界面表现为「切换播放器时短暂软件卡死」。
///
/// ## 做法
///
/// 常驻一个后台 isolate（与 `SegmentFetcher` 的下载器 isolate 同思路）：
/// 主 isolate 把「密钥 + IV + 密文」发过去，后台 isolate 解密后回传明文。
/// · 解密结果与主 isolate 上算出来的**逐字节一致**（同一套 pointycastle 代码）；
/// · 后台 isolate 启动失败时自动回退到主 isolate 解密（行为退化但不出错）。
class AesDecryptWorker {
  AesDecryptWorker._();

  static final AesDecryptWorker instance = AesDecryptWorker._();

  SendPort? _workerPort;
  Future<void>? _starting;
  /// 后台 isolate 是否已就绪。
  bool get isReady => _workerPort != null;

  /// 确保解密 Isolate 已启动（幂等）。
  Future<void> ensureStarted() {
    if (_workerPort != null) return Future.value();
    return _starting ??= _start();
  }

  Future<void> _start() async {
    final ready = Completer<void>();
    try {
      final port = ReceivePort();
      port.listen((msg) {
        if (msg is SendPort) {
          _workerPort = msg;
          if (!ready.isCompleted) ready.complete();
        }
      });
      await Isolate.spawn(_workerEntry, port.sendPort,
          debugName: 'heinplay-aes', errorsAreFatal: false);
      await ready.future.timeout(const Duration(seconds: 10));
      AppLogger.log('AesDecryptWorker', '解密 isolate 已就绪');
    } catch (e) {
      _starting = null;
      AppLogger.log('AesDecryptWorker', '解密 isolate 启动失败，回退主 isolate: $e');
      rethrow;
    }
  }

  /// 在后台 isolate 中做 AES-128-CBC 解密。
  ///
  /// [firstProcessedOffset] > 0 表示密文的首块已被用作 IV（块对齐回退一块），
  /// 明文要从该偏移开始截取 —— 与代理侧原实现完全一致。
  ///
  /// 后台不可用时回退到主 isolate 解密。
  Future<Uint8List> decryptCbc({
    required Uint8List key,
    required Uint8List iv,
    required Uint8List cipherBlock,
    required int firstProcessedOffset,
  }) async {
    final port = _workerPort;
    if (port == null) {
      await ensureStarted().catchError((_) {});
      final fallback = _workerPort;
      if (fallback == null) {
        return decryptCbcInIsolateLocal(
          key: key,
          iv: iv,
          cipherBlock: cipherBlock,
          firstProcessedOffset: firstProcessedOffset,
        );
      }
      return _send(fallback, key, iv, cipherBlock, firstProcessedOffset);
    }
    return _send(port, key, iv, cipherBlock, firstProcessedOffset);
  }

  Future<Uint8List> _send(
    SendPort port,
    Uint8List key,
    Uint8List iv,
    Uint8List cipherBlock,
    int firstProcessedOffset,
  ) async {
    final reply = ReceivePort();
    final completer = Completer<Uint8List>();
    reply.listen((msg) {
      reply.close();
      if (!completer.isCompleted) {
        if (msg is Uint8List) {
          completer.complete(msg);
        } else {
          completer.completeError(
            StateError('AES 解密失败: ${msg is String ? msg : '未知错误'}'),
          );
        }
      }
    });
    port.send(<Object?>[
      'decrypt',
      key,
      iv,
      cipherBlock,
      firstProcessedOffset,
      reply.sendPort,
    ]);
    return completer.future;
  }

  /// 后台 isolate 入口。
  static void _workerEntry(SendPort mainPort) {
    final ready = ReceivePort();
    mainPort.send(ready.sendPort);
    ready.listen((msg) async {
      if (msg is! List) return;
      final reply = msg.length > 5 ? msg[5] : null;
      try {
        final op = msg[0];
        if (op != 'decrypt') return;
        final key = msg[1] as Uint8List;
        final iv = msg[2] as Uint8List;
        final cipherBlock = msg[3] as Uint8List;
        final firstProcessedOffset = msg[4] as int;
        final replyPort = reply as SendPort;
        final plain = decryptCbcInIsolateLocal(
          key: key,
          iv: iv,
          cipherBlock: cipherBlock,
          firstProcessedOffset: firstProcessedOffset,
        );
        replyPort.send(plain);
      } catch (e) {
        if (reply is SendPort) reply.send('$e');
      }
    });
  }

  /// AES-128-CBC 解密（纯函数，主 isolate / 后台 isolate 通用）。
  ///
  /// 返回值与原代理实现逐字节一致：
  /// · `ivFirst` 为首块 IV（fetchStart == 0 时用请求 IV，否则用密文首块）；
  /// · 明文从 `firstProcessedOffset` 开始（跳过被当作 IV 的那块）。
  static Uint8List decryptCbcInIsolateLocal({
    required Uint8List key,
    required Uint8List iv,
    required Uint8List cipherBlock,
    required int firstProcessedOffset,
  }) {
    const bs = 16;
    final ivFirst = (firstProcessedOffset == 0)
        ? iv
        : cipherBlock.sublist(0, bs);
    // AESFastEngine 是纯 Dart 实现里最快的 AES（比 AESEngine 快数倍）；
    // 它的“侧信道”告警针对的是**攻击者可控输入下的密钥恢复**场景，
    // 这里解的是公开媒体分片，不构成风险；保持与原实现一致以确保字节级一致。
    // ignore: deprecated_member_use
    final cbc = CBCBlockCipher(AESFastEngine());
    cbc.init(false, ParametersWithIV(KeyParameter(key), ivFirst));
    final plain = Uint8List(cipherBlock.length - firstProcessedOffset);
    var outOff = 0;
    for (var off = firstProcessedOffset; off + bs <= cipherBlock.length; off += bs) {
      cbc.processBlock(cipherBlock, off, plain, outOff);
      outOff += bs;
    }
    return plain;
  }
}

/// 便于测试/复用的顶层函数（与 isolate 内实现一致）。
Uint8List decryptAesCbc({
  required Uint8List key,
  required Uint8List iv,
  required Uint8List cipherBlock,
  required int firstProcessedOffset,
}) {
  return AesDecryptWorker.decryptCbcInIsolateLocal(
    key: key,
    iv: iv,
    cipherBlock: cipherBlock,
    firstProcessedOffset: firstProcessedOffset,
  );
}
