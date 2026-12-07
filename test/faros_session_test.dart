import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/src/models/devices/faros/faros_protocol.dart';
import 'package:open_earable_flutter/src/models/devices/faros/faros_session.dart';
import 'package:open_earable_flutter/src/models/devices/faros/faros_transport_types.dart';

Uint8List frame(int counter) {
  final bytes = Uint8List(FarosMode7.packetSize);
  bytes.setRange(0, 3, ascii.encode('MEP'));
  final data = ByteData.sublistView(bytes);
  data.setUint32(4, counter, Endian.little);
  data.setInt16(8, -123, Endian.little);
  data.setUint16(246, FarosMode7.crc16Xmodem(bytes.take(246)), Endian.little);
  return bytes;
}

class FakeTransport implements FarosTransport {
  FakeTransport({this.settings = 'wba14101110', this.sendFrames = true});
  final String settings;
  final bool sendFrames;
  final commands = <String>[];
  final queue = <int>[];
  bool closed = false;
  int reads = 0;

  @override
  Future<void> write(Uint8List bytes) async {
    final command = ascii.decode(bytes);
    commands.add(command);
    switch (command) {
      case 'wbagds\r':
        queue.addAll(ascii.encode('$settings\r'));
        break;
      case 'wbaoms\r':
        queue.addAll(ascii.encode('wbaack\r'));
        break;
      case 'wbaom7\r':
        queue.addAll(ascii.encode('wbav10\r'));
        if (sendFrames) queue.addAll([...frame(1), ...frame(3)]);
        break;
      default:
        throw StateError('Unexpected command');
    }
  }

  @override
  Future<FarosReadChunk> read(int maxBytes) async {
    if (queue.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final size = [maxBytes, queue.length, 17].reduce((a, b) => a < b ? a : b);
    final bytes = Uint8List.fromList(queue.sublist(0, size));
    queue.removeRange(0, size);
    reads++;
    return FarosReadChunk(bytes, 1000000 + reads, reads * 1000);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

FarosSession session(FakeTransport transport, List<FarosReceivedPacket> packets,
        void Function() closed) =>
    FarosSession(
      transport: transport,
      onPacket: packets.add,
      onClosed: closed,
      commandTimeout: const Duration(milliseconds: 500),
      streamTimeout: Duration(milliseconds: transport.sendFrames ? 2000 : 100),
      stopTimeout: const Duration(milliseconds: 100),
      stopQuietPeriod: const Duration(milliseconds: 10),
    );

void main() {
  test('verified handshake, fragmentation, gap and confirmed stop', () async {
    final transport = FakeTransport();
    final packets = <FarosReceivedPacket>[];
    var closed = 0;
    final s = session(transport, packets, () => closed++);
    await s.start();
    final deadline = Stopwatch()..start();
    while (packets.length < 2 && deadline.elapsedMilliseconds < 1000) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await s.stop();
    await s.stop();
    expect(packets.length, 2);
    expect(packets.first.packet.ecg.first, -123);
    expect(packets.last.firstSampleIndex, 100);
    expect(packets.last.segment, 1);
    expect(packets.last.lost, 1);
    expect(packets.last.chunk.receivedMonotonicUs,
        greaterThan(packets.first.chunk.receivedMonotonicUs));
    expect(transport.commands,
        ['wbagds\r', 'wbaoms\r', 'wbaom7\r', 'wbaoms\r']);
    expect(s.stopWarning, isNull);
    expect(transport.closed, isTrue);
    expect(closed, 1);
  });

  test('unsupported settings abort without start or settings writes', () async {
    final transport = FakeTransport(settings: 'wba00000000');
    final s = session(transport, [], () {});
    await expectLater(s.start(), throwsStateError);
    expect(transport.commands, ['wbagds\r']);
    expect(transport.closed, isTrue);
  });

  test('ACK alone does not count as a successful connection', () async {
    final transport = FakeTransport(sendFrames: false);
    final s = session(transport, [], () {});
    await expectLater(s.start(), throwsA(isA<TimeoutException>()));
    expect(transport.commands.last, 'wbaoms\r');
    expect(transport.closed, isTrue);
  });
}
