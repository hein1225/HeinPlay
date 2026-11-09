/// 🔴🔴 2026-11-04（1.4.2）：AES-128-CBC 分片解密 —— **独立模块**。
///
/// 【为什么单独抽出来】
///   原先把解密写在 `local_m3u8_proxy.dart` 的 `_proxyDecryptedSegment` 里，
///   是**同步纯 Dart 的逐 16 字节 `cbc.processBlock` 循环**，
///   单个分片 0.3~1.47MB ⇒ **全程占死 Dart 主 isolate**。
///
///   真机 hilog 2026-11-04 17:43 实锤（鸿蒙版 mpv 掉帧）：
///   · `drop(dec)=0`、`hwdec=ohcodec` ⇒ 不是解码不够；
///   · 播放速率 0.996×、`avsync≈0` ⇒ 不是代理喂不饱；
///   · **`drop(vo)` 的增量与 `proxyDecryptedSegment` 的时间戳逐个 2 秒窗口一一对应**
///     —— 代理一空闲，est-fps 就从 ~50 回升到 ~58 且丢帧归零。
///   ⇒ 主因就是**主 isolate 被整段解密周期性占死**，
///     拖慢路线 B 外部纹理提交 ⇒ mpv VO 错过 vsync 截止 ⇒ 丢帧。
///
/// 【本模块的职责】
///   只做**纯计算**：给定密文 / key / iv，产出明文。
///   必须是**顶层函数**（可被 [Isolate.run] 捕获），
///   且**不引用任何实例状态**（可跨 isolate 传递）。
///
/// 【失败语义不变】
///   解密失败照旧抛错 ⇒ 代理返回 502 ⇒ 播放器明确失败，
///   不重试、不卡死（符合「播放失败就播放失败」的既有约束）。
library;

import 'dart:typed_data';

import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes_fast.dart';
import 'package:pointycastle/block/modes/cbc.dart';

/// AES-CBC 块大小（字节）。
const int kAesBlockSize = 16;

/// 解密一段 AES-128-CBC 密文。
///
/// [cipherBlock] 密文（长度应为 16 的整数倍）。
/// [key] 16 字节密钥。
/// [iv] 16 字节初始向量。
/// [firstProcessedOffset] 从密文里**跳过的前导字节数**
///   （非块对齐 Range 场景：前一块用作 IV 源，不参与解密）。
///
/// 返回解密后的明文（长度 = cipherBlock.length - firstProcessedOffset）。
///
/// ⚠️ 本函数是**纯计算**，可安全地在后台 isolate 里执行：
///   ```dart
///   final plain = await Isolate.run(() => decryptAesCbcSegment(cipher, key, iv, 0));
///   ```
Uint8List decryptAesCbcSegment(
  Uint8List cipherBlock,
  Uint8List key,
  Uint8List iv,
  int firstProcessedOffset,
) {
  final cbc = CBCBlockCipher(AESFastEngine());
  cbc.init(false, ParametersWithIV(KeyParameter(key), iv));
  final plain = Uint8List(cipherBlock.length - firstProcessedOffset);
  var outOff = 0;
  for (var off = firstProcessedOffset; off + kAesBlockSize <= cipherBlock.length;
      off += kAesBlockSize) {
    cbc.processBlock(cipherBlock, off, plain, outOff);
    outOff += kAesBlockSize;
  }
  return plain;
}
