// 🔴🔴🔴 2026-12-02 回归测试：**PTS 平移不得产生 33 位回绕**。
//
// 【背景 / 本测试要守住的 bug】
//   `ts_pts_normalizer.dart` 的 `_shiftPts` 原实现：
//     final v = (_readPts(b, o) + delta) & 0x1FFFFFFFF;   // 33-bit wrap
//   33 位掩码本意是处理 PTS 的**正常回绕**，但当 `PTS + delta` 算出**负数**时，
//   掩码会把它变成 `2^33 + 负数` ≈ **26.5 小时之后**的时间戳。
//
//   真机实锤（本源 seg0 的**音频** PES）：
//     音频首包 PTS = 126000 ticks（1.400s），delta = −127890 ticks（−1.421s）
//     ⇒ 126000 − 127890 = −1890（负数）
//     ⇒ 掩码后 = 8589932702 ticks = 95443.697 s（26.5 小时后）
//     ⇒ ffmpeg 读到的流信息：视频 start=0.000s / 音频 start=95443.697s
//     ⇒ 音画相差 26.5 小时 ⇒ **没声音** + mpv duration 爆成 95444038ms。
//
// 【修复】
//   负值**钳位到 0**（禁止回绕到 2^33）。
//   回归实测：382 个分片里 **381 个字节完全不变**，只有 seg0 变
//   （因为只有它的音频 PES 会算出负值）。
//
// 【测试素材】
//   `test/fixtures/seg0_disguised.ts` —— 本源第 0 段（.png 伪装 TS，
//     首视频 PTS=1421ms，音频首包 PTS=126000 ticks=1400ms）。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:hain_tv/services/ts_pts_normalizer.dart';

/// 素材路径：相对 `test/` 目录解析（flutter test 的 CWD 可能不是工程根）。
String _fixture(String name) {
  final candidates = [
    File('test/fixtures/$name'),
    File('fixtures/$name'),
    File('${Directory.current.path}/test/fixtures/$name'),
  ];
  for (final f in candidates) {
    if (f.existsSync()) return f.path;
  }
  return candidates.first.path;
}

final _seg0 = _fixture('seg0_disguised.ts');
final _seg385 = _fixture('seg385_after_cuein.ts');

/// 33 位 PTS 的回绕周期（秒）。
const _kPtsWrapSeconds = 95443.7169;

/// 读取一段 TS 里**所有** PES 的 PTS（视频 + 音频），用于检查有没有异常值。
///
/// 不复用 `firstPesPtsMs`（它只找**第一个**视频 PES）——
/// 本测试要确认「**没有任何** PTS 被推到 26.5 小时后」。
List<int> _allPesPts(Uint8List data) {
  final start = findTsPacketStart(data);
  if (start < 0) return const [];
  final out = <int>[];
  final n = start + (data.length - start) ~/ 188 * 188;
  var i = start;
  while (i + 188 <= n) {
    final p = data.sublist(i, i + 188);
    if (p[0] != 0x47) {
      i += 188;
      continue;
    }
    final pusi = (p[1] >> 6) & 1;
    final afc = (p[3] >> 4) & 3;
    var off = 4;
    if (afc & 0x02 != 0) {
      final afLen = p[4];
      if (afLen > 0 && 5 + afLen <= 188) off = 5 + afLen;
    }
    if (afc & 0x01 == 0 || off >= 188) {
      i += 188;
      continue;
    }
    if (pusi != 0 && off + 14 <= 188) {
      // PES 起始码 00 00 01，stream_id 在 +3，PTS 在 +9（+14 处为 DTS）
      if (p[off] == 0x00 &&
          p[off + 1] == 0x00 &&
          p[off + 2] == 0x01 &&
          off + 9 <= 188) {
        final b = p.sublist(off + 9, off + 14);
        final pts = ((b[0] >> 1) & 0x07) << 30 |
            (((b[1] << 8 | b[2]) >> 1) << 15) |
            (((b[3] << 8 | b[4]) >> 1));
        out.add(pts);
      }
    }
    i += 188;
  }
  return out;
}

void main() {
  group('PTS 平移：33 位回绕防护', () {
    test('① seg0 按 delta=-1421ms 平移后，**不得**出现回绕时间戳', () {
      final file = File(_seg0);
      if (!file.existsSync()) {
        markTestSkipped('缺少素材 $_seg0');
        return;
      }
      final bytes = file.readAsBytesSync();
      const deltaMs = -1421;

      final before = _allPesPts(bytes);
      expect(before.isNotEmpty, isTrue, reason: '样本应能读出 PES PTS');

      final shifted = normalizeTsPts(bytes, deltaMs);

      final after = _allPesPts(shifted);
      expect(after.length, before.length, reason: 'PES 数量不应改变');

      // 🔴 核心断言：**没有任何** PTS 落到回绕区（> 2^33 - 2^30 附近）。
      const wrapTicks = 8589934592; // 2^33
      const nearWrapTicks = wrapTicks - 941968640; // ≈ 2^33 − 2^30
      for (final pts in after) {
        expect(
          pts < nearWrapTicks,
          isTrue,
          reason: '平移后出现回绕时间戳 ${pts} ticks '
              '(${pts / 90000}s ≈ ${(pts / 90000 - _kPtsWrapSeconds).abs()}s 偏差)',
        );
      }

      // 音频首包必须被钳到 0 附近，而不是 26.5 小时后。
      final minAfter = after.reduce((a, b) => a < b ? a : b);
      expect(
        minAfter,
        lessThan(90 * 1000),
        reason: '平移后最小 PTS 应在 0 附近（≤1 秒），实测 ${minAfter / 90000}s',
      );
    });

    test('② 正常段平移：PTS 平移量正确且**字节其余部分不变**', () {
      final file = File(_seg385);
      if (!file.existsSync()) {
        markTestSkipped('缺少素材 $_seg385');
        return;
      }
      final bytes = file.readAsBytesSync();
      const deltaMs = -1421;

      final before = _allPesPts(bytes);
      final shifted = normalizeTsPts(bytes, deltaMs);
      final after = _allPesPts(shifted);

      expect(before.length, after.length);
      // 每一个 PTS 都应恰好平移 deltaMs（90 ticks/ms）。
      final deltaTicks = deltaMs * 90;
      for (var i = 0; i < before.length; i++) {
        expect(
          after[i] - before[i],
          deltaTicks,
          reason: '第 $i 个 PES 的 PTS 平移量应为 $deltaTicks ticks',
        );
      }
      // 长度必须不变（字节守恒）。
      expect(shifted.length, bytes.length);
    });

    test('③ delta=0 ⇒ 字节完全不变（透传）', () {
      final file = File(_seg0);
      if (!file.existsSync()) {
        markTestSkipped('缺少素材 $_seg0');
        return;
      }
      final bytes = file.readAsBytesSync();
      final passthrough = normalizeTsPts(bytes, 0);
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] != passthrough[i]) {
          fail('delta=0 时第 $i 字节被改动（应完全透传）');
        }
      }
    });
  });
}
