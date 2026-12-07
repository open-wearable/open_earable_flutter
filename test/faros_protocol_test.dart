import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/src/models/devices/faros/faros_protocol.dart';

// Synthetic data only. No human ECG or hardware identifier is included.
final List<int> _samples = [
  -32768,
  32767,
  for (var i = -24; i < 24; i++) i,
];

Uint8List _frame(int number) {
  final bytes = Uint8List(FarosMode7.packetSize);
  bytes.setRange(0, 4, [0x4d, 0x45, 0x50, 0xc0]);
  final data = ByteData.sublistView(bytes);
  data.setUint32(4, number, Endian.little);
  for (var i = 0; i < _samples.length; i++) {
    data.setInt16(8 + 2 * i, _samples[i], Endian.little);
  }
  const crcOffset = FarosMode7.packetSize - 2;
  data.setUint16(
    crcOffset,
    FarosMode7.crc16Xmodem(bytes.take(crcOffset)),
    Endian.little,
  );
  return bytes;
}

FarosEcgPacket _packet(int number) =>
    FarosEcgPacket(number: number, ecg: _samples);

void main() {
  test('CRC16-XMODEM known check vector', () {
    expect(FarosMode7.crc16Xmodem(ascii.encode('123456789')), 0x31c3);
  });

  test('synthetic frame matches independent Python binascii CRC', () {
    final frame = _frame(0x12345678);
    // binascii.crc_hqx(frame[:-2], 0), independently calculated: 0xbfcb.
    expect(frame.sublist(246), [0xcb, 0xbf]);
    final packet = FarosPacketParser().feed(frame).single;
    expect(packet.number, 0x12345678);
    expect(packet.ecg, _samples);
  });

  test('all possible two-chunk splits including partial signature', () {
    final frame = _frame(17);
    for (var cut = 1; cut < frame.length; cut++) {
      final parser = FarosPacketParser();
      expect(parser.feed(Uint8List.sublistView(frame, 0, cut)), isEmpty);
      final packets = parser.feed(Uint8List.sublistView(frame, cut));
      expect(packets.single.number, 17, reason: 'cut=$cut');
      expect(packets.single.ecg, _samples);
      expect(parser.badCrc, 0);
    }
  });

  test('byte by byte with noise and multiple packets', () {
    final parser = FarosPacketParser();
    final packets = <FarosEcgPacket>[];
    for (final byte in [0x11, 0x4d, ..._frame(1), ..._frame(2)]) {
      packets.addAll(parser.feed(Uint8List.fromList([byte])));
    }
    expect(packets.map((packet) => packet.number), [1, 2]);
  });

  test('concatenated packets with a trailing partial packet', () {
    final parser = FarosPacketParser();
    final third = _frame(3);
    final packets = parser.feed(
      Uint8List.fromList([..._frame(1), ..._frame(2), ...third.take(9)]),
    );
    expect(packets.map((packet) => packet.number), [1, 2]);
    expect(parser.feed(Uint8List.sublistView(third, 9)).single.number, 3);
  });

  test('CRC failure is rejected and next valid packet is recovered', () {
    final parser = FarosPacketParser();
    final corrupt = _frame(1);
    corrupt[8] ^= 1;
    final packets = parser.feed(Uint8List.fromList([...corrupt, ..._frame(2)]));
    expect(packets.single.number, 2);
    expect(parser.badCrc, 1);
  });

  test('false MEP candidate cannot hide a valid frame', () {
    final parser = FarosPacketParser();
    final packets = parser.feed(
      Uint8List.fromList([0x4d, 0x45, 0x50, 0, ..._frame(9)]),
    );
    expect(packets.single.number, 9);
    expect(parser.badCrc, 1);
  });

  test('counter wrap and forward gap', () {
    final tracker = FarosSequenceTracker();
    expect(tracker.observe(_packet(0xffffffff)), isFalse);
    expect(tracker.observe(_packet(0)), isFalse);
    expect(tracker.observe(_packet(4)), isTrue);
    expect(tracker.packets, 3);
    expect(tracker.lost, 3);
    expect(tracker.discontinuities, 1);
  });

  test('duplicate and backward counter are not huge missing counts', () {
    final tracker = FarosSequenceTracker();
    expect(tracker.observe(_packet(20)), isFalse);
    expect(tracker.observe(_packet(20)), isTrue);
    expect(tracker.observe(_packet(19)), isTrue);
    expect(tracker.lost, 0);
    expect(tracker.discontinuities, 2);
  });
}
