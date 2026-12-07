import 'dart:typed_data';

/// Time of the native read completion, not the time of ECG acquisition.
final class FarosReadChunk {
  const FarosReadChunk(this.bytes, this.receivedUnixUs, this.receivedMonotonicUs);
  final Uint8List bytes;
  final int receivedUnixUs;
  final int receivedMonotonicUs;
}

/// One session owns the transport and serializes all operations.
abstract interface class FarosTransport {
  Future<FarosReadChunk> read(int maxBytes);
  Future<void> write(Uint8List bytes);
  Future<void> close();
}
