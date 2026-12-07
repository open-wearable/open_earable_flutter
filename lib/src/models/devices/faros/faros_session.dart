import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'faros_protocol.dart';
import 'faros_transport_types.dart';

/// Packet plus measured host read time and reconstructed nominal position.
final class FarosReceivedPacket {
  const FarosReceivedPacket({
    required this.packet,
    required this.chunk,
    required this.firstSampleIndex,
    required this.segment,
    required this.badCrc,
    required this.lost,
    required this.discontinuities,
  });

  final FarosEcgPacket packet;
  final FarosReadChunk chunk;
  final int firstSampleIndex;
  final int segment;
  final int badCrc;
  final int lost;
  final int discontinuities;
}

/// Owns the mode-7 session, its exclusive transport, and cleanup.
/// No settings writes or device-clock commands are used.
final class FarosSession {
  FarosSession({
    required this.transport,
    required this.onPacket,
    required this.onClosed,
    this.commandTimeout = const Duration(seconds: 4),
    this.streamTimeout = const Duration(seconds: 10),
    this.stopTimeout = const Duration(seconds: 5),
    this.stopQuietPeriod = const Duration(seconds: 1),
  });

  final FarosTransport transport;
  final void Function(FarosReceivedPacket) onPacket;
  final void Function() onClosed;
  final Duration commandTimeout;
  final Duration streamTimeout;
  final Duration stopTimeout;
  final Duration stopQuietPeriod;

  final _parser = FarosPacketParser();
  final _sequence = FarosSequenceTracker();
  final _ready = Completer<void>();
  Future<void>? _task;
  bool _stopRequested = false;
  bool _startSent = false;
  int _nextSampleIndex = 0;
  int _segment = 0;

  String? failure;
  String? stopWarning;
  int get packets => _sequence.packets;
  int get lost => _sequence.lost;
  int get badCrc => _parser.badCrc;
  int get discontinuities => _sequence.discontinuities;

  /// Resolves only after the first CRC-valid packet, not just a command ACK.
  Future<void> start() {
    if (_task != null) throw StateError('Session already started.');
    _task = _run();
    return _ready.future;
  }

  Future<void> stop() async {
    _stopRequested = true;
    final task = _task;
    if (task != null) await task;
  }

  Future<String> _command(String text, int length) async {
    await transport.write(Uint8List.fromList(ascii.encode('$text\r')));
    final clock = Stopwatch()..start();
    final reply = BytesBuilder(copy: false);
    while (reply.length < length && clock.elapsed < commandTimeout) {
      final chunk = await transport.read(length - reply.length);
      reply.add(chunk.bytes);
    }
    if (reply.length != length) {
      throw StateError('$text: incomplete reply.');
    }
    return ascii.decode(reply.takeBytes()).trim();
  }

  Future<void> _run() async {
    Object? error;
    StackTrace? stack;
    try {
      final settings = await _command('wbagds', 12);
      if (settings != FarosMode7.settings) {
        throw StateError('Unsupported Faros configuration. '
            'Expected ${FarosMode7.settings}; no settings were changed.');
      }
      if (await _command('wbaoms', 7) != 'wbaack') {
        throw StateError('Faros refused standby.');
      }
      if (_stopRequested) return;
      _startSent = true;
      if (await _command('wbaom7', 7) != 'wbav10') {
        throw StateError('Faros refused mode 7.');
      }

      final watchdog = Stopwatch()..start();
      while (!_stopRequested) {
        final chunk = await transport.read(8192);
        if (_stopRequested) break;
        final frames = _parser.feed(chunk.bytes);
        if (frames.isNotEmpty) {
          watchdog.reset();
          for (final frame in frames) {
            final lostBefore = _sequence.lost;
            if (_sequence.observe(frame)) _segment++;
            _nextSampleIndex +=
                (_sequence.lost - lostBefore) * FarosMode7.samplesPerPacket;
            onPacket(FarosReceivedPacket(
              packet: frame,
              chunk: chunk,
              firstSampleIndex: _nextSampleIndex,
              segment: _segment,
              badCrc: _parser.badCrc,
              lost: _sequence.lost,
              discontinuities: _sequence.discontinuities,
            ));
            _nextSampleIndex += FarosMode7.samplesPerPacket;
          }
          if (!_ready.isCompleted) _ready.complete();
        }
        if (watchdog.elapsed >= streamTimeout) {
          throw TimeoutException('No CRC-valid Faros packet received.',
              streamTimeout);
        }
      }
    } catch (e, st) {
      error = e;
      stack = st;
      failure = e.toString();
    } finally {
      if (_startSent) {
        try {
          await _stopStreaming();
        } catch (e) {
          stopWarning = 'Faros stop not confirmed: $e';
        }
      }
      try {
        await transport.close();
      } catch (e) {
        stopWarning = [stopWarning, 'COM close failed: $e']
            .whereType<String>()
            .join('; ');
      }
      if (!_ready.isCompleted) {
        _ready.completeError(
          error ?? StateError('Faros session stopped before first packet.'),
          stack,
        );
      }
      onClosed();
    }
  }

  Future<void> _stopStreaming() async {
    await transport.write(Uint8List.fromList(ascii.encode('wbaoms\r')));
    final deadline = Stopwatch()..start();
    final quiet = Stopwatch()..start();
    var acknowledged = false;
    var tail = <int>[];
    final ack = ascii.encode('wbaack');
    while (deadline.elapsed < stopTimeout) {
      final chunk = await transport.read(8192);
      if (chunk.bytes.isNotEmpty) {
        quiet.reset();
        final combined = [...tail, ...chunk.bytes];
        for (var i = 0; i + ack.length <= combined.length; i++) {
          var match = true;
          for (var j = 0; j < ack.length; j++) {
            if (combined[i + j] != ack[j]) {
              match = false;
              break;
            }
          }
          if (match) acknowledged = true;
        }
        tail = combined.length <= 6
            ? combined
            : combined.sublist(combined.length - 6);
      }
      if (quiet.elapsed >= stopQuietPeriod) break;
    }
    if (!acknowledged || quiet.elapsed < stopQuietPeriod) {
      stopWarning = 'Stop confirmation: ACK '
          '${acknowledged ? "observed" : "not observed"}, '
          'stream ${quiet.elapsed >= stopQuietPeriod ? "quiet" : "not confirmed quiet"}.';
    }
  }
}
