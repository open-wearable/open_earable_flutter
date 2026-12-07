import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'faros_transport_types.dart';

bool get farosWindowsSupported => Platform.isWindows;

Future<FarosTransport> openFarosTransport(String port) async {
  if (!Platform.isWindows) {
    throw UnsupportedError('Faros SPP is supported on native Windows only.');
  }
  final responses = ReceivePort();
  final iterator = StreamIterator<dynamic>(responses);
  try {
    await Isolate.spawn(
      _serialWorker,
      <Object>[responses.sendPort, port],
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
    port = _NativeCom.open(name);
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

// Win32 ABI: HANDLE is pointer-sized; BOOL is a signed 32-bit integer.
// DCB and COMMTIMEOUTS layouts are specified by winbase.h.
// https://learn.microsoft.com/windows/win32/api/winbase/ns-winbase-dcb
// https://learn.microsoft.com/windows/win32/api/winbase/ns-winbase-commtimeouts
typedef _CreateFileNative = IntPtr Function(
    Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr);
typedef _CreateFileDart = int Function(
    Pointer<Utf16>, int, int, Pointer<Void>, int, int, int);
typedef _ConfigNative = Int32 Function(IntPtr, Pointer<Uint8>);
typedef _ConfigDart = int Function(int, Pointer<Uint8>);
typedef _IoNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>);
typedef _IoDart = int Function(
    int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>);
typedef _HandleNative = Int32 Function(IntPtr);
typedef _HandleDart = int Function(int);
typedef _LastErrorNative = Uint32 Function();
typedef _LastErrorDart = int Function();
typedef _PurgeNative = Int32 Function(IntPtr, Uint32);
typedef _PurgeDart = int Function(int, int);

final class _NativeCom {
  _NativeCom._();

  final DynamicLibrary _kernel = DynamicLibrary.open('kernel32.dll');
  late final _CreateFileDart _createFile =
      _kernel.lookupFunction<_CreateFileNative, _CreateFileDart>('CreateFileW');
  late final _ConfigDart _getCommState =
      _kernel.lookupFunction<_ConfigNative, _ConfigDart>('GetCommState');
  late final _ConfigDart _setCommState =
      _kernel.lookupFunction<_ConfigNative, _ConfigDart>('SetCommState');
  late final _ConfigDart _setCommTimeouts =
      _kernel.lookupFunction<_ConfigNative, _ConfigDart>('SetCommTimeouts');
  late final _IoDart _readFile =
      _kernel.lookupFunction<_IoNative, _IoDart>('ReadFile');
  late final _IoDart _writeFile =
      _kernel.lookupFunction<_IoNative, _IoDart>('WriteFile');
  late final _HandleDart _closeHandle =
      _kernel.lookupFunction<_HandleNative, _HandleDart>('CloseHandle');
  late final _LastErrorDart _lastError =
      _kernel.lookupFunction<_LastErrorNative, _LastErrorDart>('GetLastError');
  late final _PurgeDart _purge =
      _kernel.lookupFunction<_PurgeNative, _PurgeDart>('PurgeComm');

  int _handle = -1;

  static _NativeCom open(String name) {
    final port = _NativeCom._();
    // Extended path also supports COM10 and higher.
    final path = (r'\\.\' + name).toNativeUtf16(allocator: calloc);
    try {
      port._handle = port._createFile(
        path, 0xc0000000, 0, nullptr, 3, 0, 0,
      );
      if (port._handle == -1) port._fail('Open $name');
      port._configure();
      return port;
    } catch (_) {
      port.close();
      rethrow;
    } finally {
      calloc.free(path);
    }
  }

  Never _fail(String operation) {
    final error = _lastError();
    throw StateError('$operation failed (Win32 error $error).');
  }

  void _configure() {
    // Fixed Windows DCB layout: 28 bytes, little endian.
    final dcb = calloc<Uint8>(28);
    final timeouts = calloc<Uint8>(20);
    try {
      final settings = ByteData.sublistView(dcb.asTypedList(28));
      settings.setUint32(0, 28, Endian.little);
      if (_getCommState(_handle, dcb) == 0) _fail('GetCommState');
      settings.setUint32(4, 115200, Endian.little);
      // Binary mode; DTR and RTS enabled; no hardware/software flow control.
      settings.setUint32(8, 0x1011, Endian.little);
      settings.setUint8(18, 8); // data bits
      settings.setUint8(19, 0); // no parity
      settings.setUint8(20, 0); // one stop bit
      settings.setUint8(21, 0x11); // distinct XON/XOFF characters
      settings.setUint8(22, 0x13);
      if (_setCommState(_handle, dcb) == 0) _fail('SetCommState');

      final times = ByteData.sublistView(timeouts.asTypedList(20));
      // ReadTotalTimeoutConstant=200 ms, WriteTotalTimeoutConstant=2000 ms.
      // Other timeout fields are zero, as allocated by calloc.
      times.setUint32(8, 200, Endian.little);
      times.setUint32(16, 2000, Endian.little);
      if (_setCommTimeouts(_handle, timeouts) == 0) {
        _fail('SetCommTimeouts');
      }
      // Discard stale host buffers at initial open, not device storage.
      _purge(_handle, 0x0f);
    } finally {
      calloc.free(dcb);
      calloc.free(timeouts);
    }
  }

  Uint8List read(int maxBytes) {
    final buffer = calloc<Uint8>(maxBytes);
    final count = calloc<Uint32>();
    try {
      if (_readFile(_handle, buffer, maxBytes, count, nullptr) == 0) {
        _fail('ReadFile');
      }
      return Uint8List.fromList(buffer.asTypedList(count.value));
    } finally {
      calloc.free(buffer);
      calloc.free(count);
    }
  }

  void write(Uint8List bytes) {
    final buffer = calloc<Uint8>(bytes.length);
    final count = calloc<Uint32>();
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      if (_writeFile(_handle, buffer, bytes.length, count, nullptr) == 0) {
        _fail('WriteFile');
      }
      if (count.value != bytes.length) {
        throw StateError('Incomplete COM write: ${count.value} bytes.');
      }
    } finally {
      calloc.free(buffer);
      calloc.free(count);
    }
  }

  void close() {
    if (_handle == -1) return;
    final handle = _handle;
    _handle = -1;
    if (_closeHandle(handle) == 0) _fail('CloseHandle');
  }
}
