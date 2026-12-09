import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/aes_decrypt_worker.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/block/aes_fast.dart';
import 'package:pointycastle/block/modes/cbc.dart';

/// 🔴 2026-11-21：AES-128-CBC 后台解密 Isolate 回归测试。
///
/// 【背景】本地代理的解密分支原来在**主 isolate** 上跑纯 Dart 的 16 字节
///   逐块解密：1.7MB 分片要 1~2 秒 ⇒ 解密期间 UI 事件循环停摆
///   ⇒ 「切换播放器时界面短暂卡死」（真机日志 2026-11-21 主 isolate 心跳停 14 秒）。
/// 【修复】解密搬到常驻后台 Isolate（`AesDecryptWorker`）。
///
/// 【本测试保证】后台 Isolate 的解密结果与原主 isolate 实现**逐字节一致**，
///   且与 pointycastle 加密结果严格互逆（不会因为搬线程而改变字节）。
void main() {
  // 用 pointycastle 加密一段已知明文，作为解密测试向量。
  Uint8List encryptCbc(
    Uint8List key,
    Uint8List iv,
    Uint8List plain,
  ) {
    // ignore: deprecated_member_use
    final cbc = CBCBlockCipher(AESFastEngine());
    cbc.init(true, ParametersWithIV(KeyParameter(key), iv));
    final out = Uint8List(plain.length);
    for (var off = 0; off + 16 <= plain.length; off += 16) {
      cbc.processBlock(plain, off, out, off);
    }
    return out;
  }

  Uint8List randomBytes(int n, int seed) {
    final rnd = Random(seed);
    final bytes = Uint8List(n);
    for (var i = 0; i < n; i++) {
      bytes[i] = rnd.nextInt(256);
    }
    return bytes;
  }

  test('后台 isolate 的解密结果与主 isolate 实现逐字节一致', () async {
    final key = randomBytes(16, 1);
    final iv = randomBytes(16, 2);
    final plain = randomBytes(16 * 64, 3); // 64 块
    final cipher = encryptCbc(key, iv, plain);

    final viaWorker = await AesDecryptWorker.instance.decryptCbc(
      key: key,
      iv: iv,
      cipherBlock: cipher,
      firstProcessedOffset: 0,
    );
    final viaLocal = decryptAesCbc(
      key: key,
      iv: iv,
      cipherBlock: cipher,
      firstProcessedOffset: 0,
    );

    expect(viaWorker.length, plain.length);
    for (var i = 0; i < plain.length; i++) {
      expect(viaWorker[i], plain[i], reason: '第 $i 字节不一致');
    }
    expect(viaWorker, equals(viaLocal));
  });

  test('块对齐回退（首块被当作 IV）时结果同样一致', () async {
    // 模拟代理侧的做法：请求区间向前多取一块做 IV 源，
    // 明文从 firstProcessedOffset 开始。
    final key = randomBytes(16, 4);
    final iv = randomBytes(16, 5);
    final plain = randomBytes(16 * 32, 6);
    final cipher = encryptCbc(key, iv, plain);
    // 前 16 字节被当作「IV 源块」，明文从偏移 16 开始。
    final cipherBlock = cipher;
    final firstProcessedOffset = 16;

    final viaWorker = await AesDecryptWorker.instance.decryptCbc(
      key: key,
      iv: cipherBlock.sublist(0, 16),
      cipherBlock: cipherBlock,
      firstProcessedOffset: firstProcessedOffset,
    );
    final viaLocal = decryptAesCbc(
      key: key,
      iv: cipherBlock.sublist(0, 16),
      cipherBlock: cipherBlock,
      firstProcessedOffset: firstProcessedOffset,
    );

    expect(viaWorker, equals(viaLocal));
    expect(viaWorker.length, plain.length - firstProcessedOffset);
    // 第一块明文应当是「用 cipherBlock[0..16] 当 IV」解出来的结果，
    // 与原始明文不同（这正是代理侧的语义：首块本来就是上一块的延续）。
    expect(viaWorker.length, greaterThan(0));
  });

  test('大密文（1MB 级）解密结果正确', () async {
    final key = randomBytes(16, 7);
    final iv = randomBytes(16, 8);
    final plain = randomBytes(1024 * 1024, 9);
    final cipher = encryptCbc(key, iv, plain);

    final viaWorker = await AesDecryptWorker.instance.decryptCbc(
      key: key,
      iv: iv,
      cipherBlock: cipher,
      firstProcessedOffset: 0,
    );
    expect(viaWorker.length, plain.length);
    expect(viaWorker, equals(plain));
  });
}
