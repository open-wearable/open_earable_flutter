import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:open_earable_flutter/open_earable_flutter.dart';

class Recorder {
  // Shared monotonic clock for all recorders in the same app process.
  // Its origin is process-local, not an absolute device timestamp.
  static final Stopwatch _observationClock = Stopwatch()..start();

  final List<String> _columns;
  final List<String> Function(SensorValue)? _extraValues;
  final bool _includeRecorderReceiptTimestamp;
  IOSink? _sink;
  StreamSubscription<SensorValue>? _subscription;
  Future<void> _operations = Future<void>.value();
  bool _isRecording = false;

  Recorder({
    required List<String> columns,
    List<String> extraColumns = const [],
    List<String> Function(SensorValue)? extraValues,
    bool includeRecorderReceiptTimestamp = false,
  })  : _columns = [
          'timestamp', ...columns, ...extraColumns,
          if (includeRecorderReceiptTimestamp) ...[
            'recorder_received_unix_us',
            'recorder_observed_monotonic_us',
          ],
        ],
        _extraValues = extraValues,
        _includeRecorderReceiptTimestamp = includeRecorderReceiptTimestamp {
    if (extraColumns.isNotEmpty && extraValues == null) {
      throw ArgumentError('Extra recording columns require a value extractor.');
    }
  }

  // Serialize starts and stops so a late stop cannot close a new file.
  Future<T> _serialize<T>(Future<T> Function() operation) {
    final next = _operations.then((_) => operation());
    _operations = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<File> start({
    required String filepath,
    required Stream<SensorValue> inputStream,
    bool append = false,
  }) =>
      _serialize(() async {
        if (_isRecording) throw StateError('Recording is already in progress.');
        final file = File(filepath);
        await file.parent.create(recursive: true);
        final exists = await file.exists();
        final sink = file.openWrite(
          mode: append && exists ? FileMode.append : FileMode.write,
        );
        try {
          if (!append || !exists) sink.writeln(_columns.join(','));
          _sink = sink;
          _isRecording = true;
          _subscription = inputStream.listen(
            (value) => sink.writeln(_formatSensorValue(value)),
            onDone: () => _stopFromStream(sink),
            onError: (Object error, StackTrace stack) {
              debugPrint('Recording error: $error');
              _stopFromStream(sink);
            },
          );
          // Observe asynchronous sink errors as well as flush errors.
          unawaited(sink.done.then<void>((_) {}, onError: (Object error, StackTrace stack) {
            debugPrint('Recording sink error: $error');
            _stopFromStream(sink);
          }));
          return file;
        } catch (_) {
          _isRecording = false;
          _sink = null;
          await sink.close();
          rethrow;
        }
      });

  void _stopFromStream(IOSink completedSink) {
    // An event from a previous file must not stop a newly opened recording.
    unawaited(_serialize(() async {
      if (identical(_sink, completedSink)) await _stopInternal();
    }).catchError((Object error, StackTrace stack) {
      debugPrint('Recording stop error: $error');
    }));
  }

  /// Completes after cancellation, flushing and closing the file.
  Future<void> stop() => _serialize(_stopInternal);

  Future<void> _stopInternal() async {
    if (!_isRecording) return;
    _isRecording = false;
    final subscription = _subscription;
    final sink = _sink;
    _subscription = null;
    _sink = null;
    try {
      await subscription?.cancel();
    } finally {
      if (sink != null) {
        try {
          await sink.flush();
        } finally {
          await sink.close();
        }
      }
    }
  }

  String _formatSensorValue(SensorValue value) {
    final values = <String>[
      value.timestamp.toString(),
      ...value.valueStrings,
      ...?_extraValues?.call(value),
      // Host observation at Recorder stream callback, not device sample time.
      if (_includeRecorderReceiptTimestamp) ...[
        DateTime.now().microsecondsSinceEpoch.toString(),
        _observationClock.elapsedMicroseconds.toString(),
      ],
    ];
    return values.join(',');
  }
}
