import 'dart:async';

import '../../../managers/wearable_disconnect_notifier.dart';
import '../../capabilities/sensor.dart';
import '../../capabilities/sensor_manager.dart';
import '../wearable.dart';
import 'faros_protocol.dart';
import 'faros_session.dart';
import 'faros_transport.dart';

/// A manually selected, already-paired Windows Bluetooth SPP port.
/// The name/ID contains only the local port, not a hardware serial number.
final class FarosWearable extends Wearable implements SensorManager {
  FarosWearable._(this.port, this._notifier)
      : sessionStartUnixUs = DateTime.now().microsecondsSinceEpoch,
        super(name: 'Faros 360 ($port)', disconnectNotifier: _notifier) {
    _sensor = FarosEcgSensor._(_values.stream);
  }

  static bool get isSupported => farosWindowsSupported;

  final String port;
  final int sessionStartUnixUs;
  final WearableDisconnectNotifier _notifier;
  final _values = StreamController<FarosEcgValue>.broadcast();
  late final FarosEcgSensor _sensor;
  late final FarosSession _session;
  bool _closed = false;

  bool get isClosed => _closed;
  String? get failure => _session.failure;
  String? get stopWarning => _session.stopWarning;
  int get packets => _session.packets;
  int get badCrc => _session.badCrc;
  int get lostPackets => _session.lost;
  int get discontinuities => _session.discontinuities;

  static Future<FarosWearable> connect(String portName) async {
    final port = normalizeFarosPort(portName);
    final transport = await openFarosTransport(port);
    final wearable = FarosWearable._(port, WearableDisconnectNotifier());
    wearable._session = FarosSession(
      transport: transport,
      onPacket: wearable._onPacket,
      onClosed: wearable._onClosed,
    );
    await wearable._session.start();
    if (wearable._closed) {
      throw StateError(wearable.failure ?? 'Faros session closed.');
    }
    return wearable;
  }

  void _onPacket(FarosReceivedPacket received) {
    for (var i = 0; i < received.packet.ecg.length; i++) {
      _values.add(FarosEcgValue(
        rawCount: received.packet.ecg[i],
        nominalSampleIndex: received.firstSampleIndex + i,
        sessionStartUnixUs: sessionStartUnixUs,
        packetCounter: received.packet.number,
        sampleIndexInPacket: i,
        continuitySegment: received.segment,
        receivedUnixUs: received.chunk.receivedUnixUs,
        receivedMonotonicUs: received.chunk.receivedMonotonicUs,
        badCrc: received.badCrc,
        lostPackets: received.lost,
        discontinuities: received.discontinuities,
      ));
    }
  }

  void _onClosed() {
    if (_closed) return;
    _closed = true;
    unawaited(_values.close());
    _notifier.notifyListeners();
  }

  @override
  String get deviceId => 'faros:$port';

  @override
  List<Sensor> get sensors => [_sensor];

  @override
  Future<void> disconnect() => _session.stop();
}

/// Fixed configuration sensor. Streaming starts on connect, stops on disconnect.
/// Deliberately no TimeSynchronizable or configurable sensor capability.
final class FarosEcgSensor extends Sensor<FarosEcgValue> {
  const FarosEcgSensor._(this._stream)
      : super(
          sensorName: 'ECG',
          chartTitle: 'ECG (nominal relative time)',
          shortChartTitle: 'ECG',
          timestampExponent: -6,
        );

  final Stream<FarosEcgValue> _stream;

  @override
  List<String> get axisNames => const ['ECG_uV'];

  @override
  List<String> get axisUnits => const ['µV'];

  @override
  Stream<FarosEcgValue> get sensorStream => _stream;

  static const recordingColumns = [
    'session_start_unix_us',
    'host_received_unix_us',
    'host_received_monotonic_us',
    'packet_counter',
    'sample_index_in_packet',
    'continuity_segment',
    'raw_ecg_count',
    'nominal_sample_rate_hz',
    'microvolts_per_count',
    'crc_invalid_candidates_total',
    'estimated_missing_packets_total',
    'discontinuities_total',
  ];

  static List<String> recordingMetadata(SensorValue value) =>
      (value as FarosEcgValue).recordingMetadata;
}

/// SensorValue.timestamp is reconstructed nominal relative microseconds.
/// Host reception time is separate and shared by samples from the same read.
final class FarosEcgValue extends SensorIntValue {
  FarosEcgValue({
    required this.rawCount,
    required int nominalSampleIndex,
    required this.sessionStartUnixUs,
    required this.packetCounter,
    required this.sampleIndexInPacket,
    required this.continuitySegment,
    required this.receivedUnixUs,
    required this.receivedMonotonicUs,
    required this.badCrc,
    required this.lostPackets,
    required this.discontinuities,
  }) : super(
          values: List<int>.unmodifiable(
            [rawCount * FarosMode7.microvoltsPerCount],
          ),
          timestamp: nominalSampleIndex * 1000000 ~/ FarosMode7.sampleRate,
        );

  final int rawCount;
  final int sessionStartUnixUs;
  final int packetCounter;
  final int sampleIndexInPacket;
  final int continuitySegment;
  final int receivedUnixUs;
  final int receivedMonotonicUs;
  final int badCrc;
  final int lostPackets;
  final int discontinuities;

  List<String> get recordingMetadata => [
        sessionStartUnixUs,
        receivedUnixUs,
        receivedMonotonicUs,
        packetCounter,
        sampleIndexInPacket,
        continuitySegment,
        rawCount,
        FarosMode7.sampleRate,
        FarosMode7.microvoltsPerCount,
        badCrc,
        lostPackets,
        discontinuities,
      ].map((value) => value.toString()).toList(growable: false);
}
