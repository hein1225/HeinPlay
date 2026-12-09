import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hain_tv/services/ts_pts_normalizer.dart';

/// 伪装容器前缀剥离的回归用例。
///
/// 背景（Windows 真机日志 2026-12-03，源 `play.ly166.com:65`）：
///   分片 URL 是 `.png`、上游 `content-type: image/png`，
///   内容是「181 字节完整 PNG + 188 对齐的 TS 栅格」。
///   ffmpeg 的 hls demuxer 按**内容探测**选 demuxer ⇒ 判成 PNG
///   ⇒ mpv 用 png 解码器解 TS ⇒ 把 position 写成 duration
///   ⇒ 报 `dur=95444038`（≈ 2^33/90000，MPEG-TS 33 位 PTS 回绕周期）。
void main() {
  /// 构造一个合法的 188 字节 TS 包（sync byte 0x47 + PID 占位）。
  void putPacket(Uint8List buf, int offset, int pidLow, int pidHigh) {
    buf[offset] = 0x47;
    buf[offset + 1] = pidHigh;
    buf[offset + 2] = pidLow;
    for (var i = 3; i < 188; i++) {
      buf[offset + i] = 0x00;
    }
  }

  /// 构造「PNG 头 + N 个 TS 包」的分片，模拟该源的真实结构。
  Uint8List buildDisguised({required int prefixLen, required int packets}) {
    final buf = Uint8List(prefixLen + packets * 188);
    // PNG 签名 89 50 4E 47 0D 0A 1A 0A
    const pngSig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    for (var i = 0; i < pngSig.length; i++) {
      buf[i] = pngSig[i];
    }
    for (var p = 0; p < packets; p++) {
      putPacket(buf, prefixLen + p * 188, 0x01, 0x00);
    }
    return buf;
  }

  test('PNG 头 + TS 栅格 ⇒ 剥掉前缀，只剩 188 对齐的 TS', () {
    final data = buildDisguised(prefixLen: 181, packets: 20);
    final out = stripDisguisedContainerPrefix(data);

    expect(out.length, 20 * 188);
    expect(out.length % 188, 0);
    // 剥完第一字节必须是 sync byte。
    expect(out[0], 0x47);
    // 逐包校验 188 栅格对齐。
    for (var p = 0; p < 20; p++) {
      expect(out[p * 188], 0x47, reason: '第 $p 包栅格错位');
    }
  });

  test('纯 TS（无图片签名）⇒ 原样返回，不误伤', () {
    final buf = Uint8List(30 * 188);
    for (var p = 0; p < 30; p++) {
      putPacket(buf, p * 188, 0x01, 0x00);
    }
    final out = stripDisguisedContainerPrefix(buf);
    expect(identical(out, buf), isTrue, reason: '应原样返回同一对象');
  });

  test('真 PNG（无 TS 栅格）⇒ 原样返回，不破坏图片流', () {
    final buf = Uint8List(4096);
    const pngSig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    for (var i = 0; i < pngSig.length; i++) {
      buf[i] = pngSig[i];
    }
    // 填充随机内容，不构成 188 对齐的 0x47 栅格。
    for (var i = 8; i < buf.length; i++) {
      buf[i] = 0x11;
    }
    final out = stripDisguisedContainerPrefix(buf);
    expect(out.length, buf.length);
  });

  test('TS 包数不足 8 个 ⇒ 不剥（守住最小栅格门槛）', () {
    final data = buildDisguised(prefixLen: 181, packets: 4);
    final out = stripDisguisedContainerPrefix(data);
    expect(out.length, data.length, reason: '包数不足，应原样返回');
  });

  test('剥完仍有 >=188 字节残尾 ⇒ 不剥（不是「前缀+TS」结构）', () {
    final data = buildDisguised(prefixLen: 181, packets: 20);
    // 末尾追加 300 字节垃圾（> 一个包）。
    final withTail = Uint8List(data.length + 300);
    withTail.setRange(0, data.length, data);
    for (var i = data.length; i < withTail.length; i++) {
      withTail[i] = 0x22;
    }
    final out = stripDisguisedContainerPrefix(withTail);
    expect(out.length, withTail.length, reason: '残尾过大，应原样返回');
  });

  test('JPEG 头 + TS 栅格 ⇒ 同样剥离', () {
    final buf = Uint8List(60 + 12 * 188);
    buf[0] = 0xFF;
    buf[1] = 0xD8;
    buf[2] = 0xFF;
    for (var p = 0; p < 12; p++) {
      putPacket(buf, 60 + p * 188, 0x01, 0x00);
    }
    final out = stripDisguisedContainerPrefix(buf);
    expect(out.length, 12 * 188);
    expect(out[0], 0x47);
  });
}
