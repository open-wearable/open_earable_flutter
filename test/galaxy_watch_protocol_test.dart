import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/src/models/devices/galaxy_watch_protocol.dart';

void main() {
  test('PPG wire order, signed samples and unsigned uptime', () {
    final packet = ByteData(20)
      ..setUint32(0, 0x80000001, Endian.little)
      ..setInt32(4, 123, Endian.little)
      ..setInt32(8, -4, Endian.little)
      ..setInt32(12, 789, Endian.little);
    final sample = decodeGalaxyWatchSample(
      GalaxyWatchChannel.ppg, packet.buffer.asUint8List())!;
    expect(sample.uptimeMs, 0x80000001);
    expect(sample.values, [123, -4, 789]);
  });

  test('Motion and temperature use little-endian floats', () {
    final packet = ByteData(16)
      ..setUint32(0, 500, Endian.little)
      ..setFloat32(4, 1.5, Endian.little)
      ..setFloat32(8, -2.25, Endian.little)
      ..setFloat32(12, 3.75, Endian.little);
    for (final channel in [GalaxyWatchChannel.acc, GalaxyWatchChannel.gyro,
        GalaxyWatchChannel.mag]) {
      expect(decodeGalaxyWatchSample(channel, packet.buffer.asUint8List())!.values,
        [1.5, -2.25, 3.75]);
    }
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.temp,
      packet.buffer.asUint8List().sublist(0, 12))!.values, [1.5, -2.25]);
    packet.setFloat32(4, double.nan, Endian.little);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.acc,
      packet.buffer.asUint8List()), isNull);
  });

  test('HR and IBI are separate quantities, invalid values omitted', () {
    final packet = ByteData(8)
      ..setInt16(4, 75, Endian.little)
      ..setInt16(6, 800, Endian.little);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.hr,
      packet.buffer.asUint8List())!.values, [75]);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.ibi,
      packet.buffer.asUint8List())!.values, [800]);
    packet.setInt16(6, 0, Endian.little);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.ibi,
      packet.buffer.asUint8List()), isNull);
  });

  test('ECG uses corrected 28 byte packet and rejects lead off', () {
    final packet = ByteData(28)..setFloat32(4, 0.125, Endian.little);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.ecg,
      packet.buffer.asUint8List())!.values, [0.125]);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.ecg,
      packet.buffer.asUint8List().sublist(0, 24)), isNull);
    packet.setInt32(16, 1, Endian.little);
    expect(decodeGalaxyWatchSample(GalaxyWatchChannel.ecg,
      packet.buffer.asUint8List()), isNull);
  });

  test('Reject truncated or oversized payloads for all channels', () {
    for (final channel in GalaxyWatchChannel.values) {
      expect(decodeGalaxyWatchSample(channel, List.filled(channel.size - 1, 0)), isNull);
      expect(decodeGalaxyWatchSample(channel, List.filled(channel.size + 1, 0)), isNull);
    }
  });

  test('Status decodes battery and active measurement without guessing', () {
    final packet = ByteData(16)
      ..setUint32(0, 7, Endian.little)
      ..setUint16(4, 2, Endian.little)
      ..setUint8(6, 82)
      ..setUint8(7, 1)
      ..setUint8(9, 1);
    final status = GalaxyWatchStatus.decode(packet.buffer.asUint8List())!;
    expect(status.session, 7);
    expect(status.dropped, 2);
    expect(status.battery, 82);
    expect(status.streaming, isTrue);
    expect(status.ecgActive, isTrue);
    packet.setUint8(6, 255);
    expect(GalaxyWatchStatus.decode(packet.buffer.asUint8List())!.battery, isNull);
    packet.setUint8(7, 3);
    expect(GalaxyWatchStatus.decode(packet.buffer.asUint8List()), isNull);
  });
}
