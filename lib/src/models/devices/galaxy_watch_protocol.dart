// Wire format: TbWatchSensors @ 6e796a8adbebf0dcecf774c296df8a746935c0dc.
// https://github.com/takyonxxx/TbWatchSensors (MIT).
// Independent decoder; timestamps are watch callback uptime, NOT UTC,
// hardware sampling times, or a synchronized reference clock.
import 'dart:typed_data';

enum GalaxyWatchChannel {
  ppg('0002', 20, 'PPG', ['Green', 'Red', 'Infrared'], ['raw', 'raw', 'raw']),
  hr('0003', 8, 'Heart Rate', ['Heart Rate'], ['BPM']),
  ibi('0003', 8, 'IBI', ['IBI'], ['ms']),
  acc('0004', 16, 'Accelerometer', ['X', 'Y', 'Z'], ['m/s²', 'm/s²', 'm/s²']),
  temp('0005', 12, 'Temperature', ['Skin', 'Ambient'], ['°C', '°C']),
  ecg('0009', 28, 'ECG', ['ECG'], ['mV']),
  gyro('000e', 16, 'Gyroscope', ['X', 'Y', 'Z'], ['rad/s', 'rad/s', 'rad/s']),
  mag('000f', 16, 'Magnetometer', ['X', 'Y', 'Z'], ['µT', 'µT', 'µT']),
  baro('0010', 12, 'Barometer', ['Pressure', 'Altitude'], ['hPa', 'm']),
  light('0011', 8, 'Light', ['Light'], ['lux']);

  const GalaxyWatchChannel(this.suffix, this.size, this.title, this.axes, this.units);
  final String suffix;
  final int size;
  final String title;
  final List<String> axes;
  final List<String> units;
  String get uuid => galaxyWatchUuid(suffix);

  /// DCES bridge extension: HR and IBI share a single wire stream.
  int? get routingBit => switch (this) {
    ppg => 0, hr || ibi => 1, acc => 2, temp => 3,
    gyro => 4, mag => 5, baro => 6, light => 7, ecg => null,
  };
}

String galaxyWatchUuid(String suffix) => '7b1d$suffix-1234-4567-8900-1a2b3c4d5e6f';

class GalaxyWatchSample {
  const GalaxyWatchSample(this.uptimeMs, this.values);
  final int uptimeMs;
  final List<double> values;
}

GalaxyWatchSample? decodeGalaxyWatchSample(GalaxyWatchChannel channel, List<int> packet) {
  if (packet.length != channel.size) return null;
  final data = ByteData.sublistView(Uint8List.fromList(packet));
  double f(int offset) => data.getFloat32(offset, Endian.little);
  double i(int offset) => data.getInt32(offset, Endian.little).toDouble();
  double s(int offset) => data.getInt16(offset, Endian.little).toDouble();
  final List<double> values;
  switch (channel) {
    case GalaxyWatchChannel.ppg:
      values = [i(4), i(8), i(12)];
      break;
    case GalaxyWatchChannel.hr:
      values = [s(4)];
      if (values.first <= 0) return null;
      break;
    case GalaxyWatchChannel.ibi:
      values = [s(6)];
      if (values.first <= 0) return null;
      break;
    case GalaxyWatchChannel.acc:
    case GalaxyWatchChannel.gyro:
    case GalaxyWatchChannel.mag:
      values = [f(4), f(8), f(12)];
      break;
    case GalaxyWatchChannel.temp:
    case GalaxyWatchChannel.baro:
      values = [f(4), f(8)];
      break;
    case GalaxyWatchChannel.ecg:
      // Reject lead-off reports, do not manufacture a waveform.
      if (data.getInt32(16, Endian.little) != 0) return null;
      values = [f(4)];
      break;
    case GalaxyWatchChannel.light:
      values = [f(4)];
      break;
  }
  if (values.any((v) => !v.isFinite)) return null;
  return GalaxyWatchSample(data.getUint32(0, Endian.little), values);
}

class GalaxyWatchStatus {
  const GalaxyWatchStatus({
    required this.session,
    required this.dropped,
    required this.battery,
    required this.streaming,
    required this.ecgActive,
    this.routingMask,
  });
  final int session;
  final int dropped;
  final int? battery;
  final bool streaming;
  final bool ecgActive;
  /// Null for the unmodified upstream bridge; otherwise 8-bit routing mask.
  final int? routingMask;

  static GalaxyWatchStatus? decode(List<int> packet) {
    if (packet.length != 16 || packet[7] > 1) return null;
    final data = ByteData.sublistView(Uint8List.fromList(packet));
    return GalaxyWatchStatus(
      session: data.getUint32(0, Endian.little),
      dropped: data.getUint16(4, Endian.little),
      battery: packet[6] <= 100 ? packet[6] : null,
      streaming: packet[7] == 1,
      ecgActive: packet[9] == 1,
      routingMask: data.getUint16(14, Endian.little) == 0x4443 ? packet[12] : null,
    );
  }
}
