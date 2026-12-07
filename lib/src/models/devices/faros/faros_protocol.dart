import 'dart:typed_data';

/// Faros 360 mode 7, limited to the experimentally verified configuration.
/// Ported from the DCES reference faros_live.py, based on the protocol
/// documented by https://github.com/bwrc/faros-streamer-2.
/// See LICENSE.faros-streamer-2 for the original MIT notice.
abstract final class FarosMode7 {
  static const String settings = 'wba14101110';
  static const int packetSize = 248;
  static const int sampleRate = 250;
  static const int samplesPerPacket = 50;
  static const int microvoltsPerCount = 1;

  /// CRC16-XMODEM: polynomial 0x1021, initial value 0, no final XOR.
  static int crc16Xmodem(Iterable<int> bytes) {
    var crc = 0;
    for (final byte in bytes) {
      crc ^= byte << 8;
      for (var bit = 0; bit < 8; bit++) {
        crc = ((crc << 1) ^ ((crc & 0x8000) != 0 ? 0x1021 : 0)) & 0xffff;
      }
    }
    return crc;
  }
}

/// The device's packet counter and raw signed ECG counts, not timestamps.
final class FarosEcgPacket {
  FarosEcgPacket({required this.number, required List<int> ecg})
      : ecg = List<int>.unmodifiable(ecg);

  final int number;
  final List<int> ecg;
}

/// Incremental framing over arbitrary byte chunks. Instantiate once per session.
/// The caller must first verify [FarosMode7.settings] on the actual device.
final class FarosPacketParser {
  final List<int> _buffer = [];
  int _badCrc = 0;

  int get badCrc => _badCrc;

  List<FarosEcgPacket> feed(Uint8List chunk) {
    _buffer.addAll(chunk);
    final packets = <FarosEcgPacket>[];

    while (true) {
      final index = _findSignature();
      if (index < 0) {
        // Preserve the longest possible incomplete signature across reads.
        if (_buffer.length > 2) {
          _buffer.removeRange(0, _buffer.length - 2);
        }
        break;
      }
      if (index > 0) {
        _buffer.removeRange(0, index);
      }
      if (_buffer.length < FarosMode7.packetSize) {
        break;
      }

      final bytes = Uint8List.fromList(
        _buffer.sublist(0, FarosMode7.packetSize),
      );
      final data = ByteData.sublistView(bytes);
      const crcOffset = FarosMode7.packetSize - 2;
      if (FarosMode7.crc16Xmodem(bytes.take(crcOffset)) !=
          data.getUint16(crcOffset, Endian.little)) {
        _badCrc++;
        // Advance only one byte: a new MEP may start inside this candidate.
        _buffer.removeAt(0);
        continue;
      }

      final number = data.getUint32(4, Endian.little);
      final ecg = List<int>.generate(
        FarosMode7.samplesPerPacket,
        (index) => data.getInt16(8 + 2 * index, Endian.little),
        growable: false,
      );
      _buffer.removeRange(0, FarosMode7.packetSize);
      packets.add(FarosEcgPacket(number: number, ecg: ecg));
    }

    return packets;
  }

  int _findSignature() {
    for (var i = 0; i + 2 < _buffer.length; i++) {
      if (_buffer[i] == 0x4d &&
          _buffer[i + 1] == 0x45 &&
          _buffer[i + 2] == 0x50) {
        return i;
      }
    }
    return -1;
  }
}

/// Session-local packet accounting, mirroring faros_live.py.
/// Missing packets are estimates, not proof of device-side data loss.
final class FarosSequenceTracker {
  int? _lastNumber;
  int _packets = 0;
  int _lost = 0;
  int _discontinuities = 0;

  int get packets => _packets;
  int get lost => _lost;
  int get discontinuities => _discontinuities;

  /// Returns true for gaps, duplicates, reordered packets or counter resets.
  /// A normal unsigned 32-bit wraparound is not a discontinuity.
  bool observe(FarosEcgPacket packet) {
    final previous = _lastNumber;
    _lastNumber = packet.number;
    _packets++;
    if (previous == null) {
      return false;
    }

    // Modulo arithmetic also avoids signed 32-bit bitwise truncation on web.
    final delta = (packet.number - previous) % 0x100000000;
    if (delta == 1) {
      return false;
    }

    _discontinuities++;
    if (delta > 1 && delta < 0x80000000) {
      _lost += delta - 1;
    }
    return true;
  }
}
