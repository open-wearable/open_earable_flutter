import 'faros_transport_types.dart';

bool get farosWindowsSupported => false;

Future<FarosTransport> openFarosTransport(String port) async {
  throw UnsupportedError('Faros SPP is supported on native Windows only.');
}
