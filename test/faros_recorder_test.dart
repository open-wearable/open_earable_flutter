import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/open_earable_flutter.dart';

void main() {
  test('Recorder exports ECG with separate reception and counter metadata', () async {
    final folder = await Directory.systemTemp.createTemp('faros_test_');
    final stream = StreamController<SensorValue>();
    final recorder = Recorder(
      columns: ['ECG_uV'],
      extraColumns: FarosEcgSensor.recordingColumns,
      extraValues: FarosEcgSensor.recordingMetadata,
    );
    try {
      final file = await recorder.start(
        filepath: '${folder.path}/ecg.csv',
        inputStream: stream.stream,
      );
      stream.add(FarosEcgValue(
        rawCount: -42,
        nominalSampleIndex: 2,
        sessionStartUnixUs: 1000000,
        packetCounter: 1,
        sampleIndexInPacket: 2,
        continuitySegment: 0,
        receivedUnixUs: 1200000,
        receivedMonotonicUs: 200000,
        badCrc: 0,
        lostPackets: 0,
        discontinuities: 0,
      ));
      await stream.close();
      await recorder.stop();
      final lines = await file.readAsLines();
      expect(lines.first.split(','),
          ['timestamp', 'ECG_uV', ...FarosEcgSensor.recordingColumns]);
      expect(lines.last,
          '8000,-42,1000000,1200000,200000,1,2,0,-42,250,1,0,0,0');
    } finally {
      await recorder.stop();
      await folder.delete(recursive: true);
    }
  });
}
