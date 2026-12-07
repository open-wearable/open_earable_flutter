import 'faros_transport_stub.dart'
    if (dart.library.io) 'faros_transport_windows.dart' as platform;
import 'faros_transport_types.dart';

export 'faros_transport_types.dart';

bool get farosWindowsSupported => platform.farosWindowsSupported;

String normalizeFarosPort(String value) {
  final port = value.trim().toUpperCase();
  if (!RegExp(r'^COM[1-9][0-9]{0,3}$').hasMatch(port)) {
    throw ArgumentError('Enter the outgoing Windows COM port, e.g. COM5.');
  }
  return port;
}

Future<FarosTransport> openFarosTransport(String port) =>
    platform.openFarosTransport(normalizeFarosPort(port));
