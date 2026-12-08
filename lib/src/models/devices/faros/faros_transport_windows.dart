import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'faros_transport_types.dart';

bool get farosWindowsSupported => Platform.isWindows;

Future<FarosTransport> openFarosTransport(String port, {String? nativeLibraryPath}) async {
  if (!Platform.isWindows) {
    throw UnsupportedError('Faros SPP is supported on native Windows only.');
  }
  final responses = ReceivePort();
  final iterator = StreamIterator<dynamic>(responses);
  try {
    await Isolate.spawn(
      _serialWorker,
      <Object>[
        responses.sendPort,
        port,
        nativeLibraryPath ??
            '${File(Platform.resolvedExecutable).parent.path}\\open_earable_faros_native.dll',
      ],
      onError: responses.sendPort,
      onExit: responses.sendPort,
      errorsAreFatal: true,
    );
    final message = await _nextResponse(iterator);
    if (message.first != 'ready') {
      throw StateError('Unexpected COM worker response.');
    }
    return _WindowsTransport(responses, iterator, message[1] as SendPort);
  } catch (_) {
    await iterator.cancel();
    responses.close();
    rethrow;
  }
}

final class _ComWorkerTerminated implements Exception {
  const _ComWorkerTerminated(this.message);
  final String message;
  @override
  String toString() => message;
}

Future<List<dynamic>> _nextResponse(StreamIterator<dynamic> iterator) async {
  if (!await iterator.moveNext()) {
    throw const _ComWorkerTerminated('COM worker terminated.');
  }
  final message = iterator.current;
  if (message is! List || message.isEmpty) {
    throw const _ComWorkerTerminated('COM worker terminated.');
  }
  if (message.first == 'error') {
    throw StateError(message[1].toString());
  }
  if (message.first != 'ready' &&
      message.first != 'ok' &&
      message.first != 'read') {
    throw _ComWorkerTerminated('COM worker failed: $message');
  }
  return message;
}

final class _WindowsTransport implements FarosTransport {
  _WindowsTransport(this._responses, this._iterator, this._commands);

  final ReceivePort _responses;
  final StreamIterator<dynamic> _iterator;
  final SendPort _commands;
  bool _closed = false;
  bool _busy = false;
  bool _terminated = false;

  Future<List<dynamic>> _request(String command, [Object? argument]) async {
    if (_closed || _terminated) {
      throw StateError('COM transport is closed.');
    }
    if (_busy) throw StateError('Concurrent COM operations are not supported.');
    _busy = true;
    try {
      _commands.send([command, argument]);
      return await _nextResponse(_iterator);
    } on _ComWorkerTerminated {
      _terminated = true;
      rethrow;
    } finally {
      _busy = false;
    }
  }

  @override
  Future<FarosReadChunk> read(int maxBytes) async {
    if (maxBytes < 1 || maxBytes > 8192) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }
    final result = await _request('read', maxBytes);
    return FarosReadChunk(
      result[1] as Uint8List,
      result[2] as int,
      result[3] as int,
    );
  }

  @override
  Future<void> write(Uint8List bytes) async {
    await _request('write', bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    try {
      if (!_terminated) await _request('close');
    } finally {
      _closed = true;
      await _iterator.cancel();
      _responses.close();
    }
  }
}

/// All blocking Win32 calls run on this isolate, never the Flutter UI isolate.
Future<void> _serialWorker(List<Object> args) async {
  final responses = args[0] as SendPort;
  final name = args[1] as String;
  final commands = ReceivePort();
  _NativeCom? port;
  try {
    port = _NativeCom.open(name, args[2] as String);
    final clock = Stopwatch()..start();
    responses.send(['ready', commands.sendPort]);
    await for (final dynamic request in commands) {
      final command = request[0] as String;
      try {
        switch (command) {
          case 'read':
            final bytes = port.read(request[1] as int);
            final unixUs = DateTime.now().microsecondsSinceEpoch;
            final monotonicUs = clock.elapsedMicroseconds;
            responses.send(['read', bytes, unixUs, monotonicUs]);
            break;
          case 'write':
            port.write(request[1] as Uint8List);
            responses.send(['ok']);
            break;
          case 'close':
            port.close();
            responses.send(['ok']);
            return;
          default:
            throw StateError('Unknown COM worker command.');
        }
      } catch (error) {
        responses.send(['error', error.toString()]);
        if (command == 'close') return;
      }
    }
  } catch (error) {
    responses.send(['error', error.toString()]);
  } finally {
    try {
      port?.close();
    } finally {
      commands.close();
    }
  }
}

// The C++ boundary owns each Win32 operation and captures its error before
// returning to Dart. No pending OVERLAPPED or buffer crosses this boundary.
typedef _OpenNative = Uint32 Function(
    Pointer<Utf16>, Pointer<IntPtr>, Pointer<Uint32>);
typedef _OpenDart = int Function(
    Pointer<Utf16>, Pointer<IntPtr>, Pointer<Uint32>);
typedef _IoNative = Uint32 Function(
    IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>);
typedef _IoDart = int Function(int, Pointer<Uint8>, int, Pointer<Uint32>);
typedef _CloseNative = Uint32 Function(IntPtr);
typedef _CloseDart = int Function(int);

final class _NativeCom {
  _NativeCom._(this._library);
  final DynamicLibrary _library;

  late final _OpenDart _open =
      _library.lookupFunction<_OpenNative, _OpenDart>('faros_com_open');
  late final _IoDart _read =
      _library.lookupFunction<_IoNative, _IoDart>('faros_com_read');
  late final _IoDart _write =
      _library.lookupFunction<_IoNative, _IoDart>('faros_com_write');
  late final _CloseDart _close =
      _library.lookupFunction<_CloseNative, _CloseDart>('faros_com_close');

  int _handle = -1;

  static _NativeCom open(String name, String libraryPath) {
    final port = _NativeCom._(DynamicLibrary.open(libraryPath));
    final path = (r'\\.\' + name).toNativeUtf16(allocator: calloc);
    final handle = calloc<IntPtr>();
    final stage = calloc<Uint32>();
    try {
      final error = port._open(path, handle, stage);
      if (error != 0) {
        final operation = switch (stage.value) {
          1 => 'Open $name',
          2 => 'GetCommState',
          3 => 'SetCommState',
          4 => 'SetCommTimeouts',
          _ => 'Initialize $name',
        };
        _fail(operation, error);
      }
      port._handle = handle.value;
      return port;
    } finally {
      calloc.free(stage);
      calloc.free(handle);
      calloc.free(path);
    }
  }

  static Never _fail(String operation, int error) {
    throw StateError('$operation failed (Win32 error $error).');
  }

  Uint8List read(int maxBytes) {
    final buffer = calloc<Uint8>(maxBytes);
    final count = calloc<Uint32>();
    try {
      final error = _read(_handle, buffer, maxBytes, count);
      if (error != 0) _fail('ReadFile', error);
      if (count.value > maxBytes) throw StateError('Invalid COM read length.');
      return Uint8List.fromList(buffer.asTypedList(count.value));
    } finally {
      calloc.free(count);
      calloc.free(buffer);
    }
  }

  void write(Uint8List bytes) {
    if (bytes.isEmpty) return;
    final buffer = calloc<Uint8>(bytes.length);
    final count = calloc<Uint32>();
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final error = _write(_handle, buffer, bytes.length, count);
      if (error != 0) _fail('WriteFile', error);
      if (count.value != bytes.length) {
        throw StateError('Incomplete COM write: ${count.value} bytes.');
      }
    } finally {
      calloc.free(count);
      calloc.free(buffer);
    }
  }

  void close() {
    if (_handle == -1) return;
    final handle = _handle;
    _handle = -1;
    final error = _close(handle);
    if (error != 0) _fail('CloseHandle', error);
  }
}
