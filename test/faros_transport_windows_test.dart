import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/src/models/devices/faros/faros_transport_windows.dart';

void main() {
  final library = Platform.environment['FAROS_NATIVE_TEST_DLL'];
  test('Missing native device reports a nonzero Win32 error', () async {
    // The low-level transport is used directly to guarantee a nonexistent
    // device path, not a COM number that could belong to real hardware.
    final name = 'OpenEarableMissingDevice_${DateTime.now().microsecondsSinceEpoch}';
    await expectLater(
      openFarosTransport(name, nativeLibraryPath: library),
      throwsA(predicate<Object>((error) =>
          error.toString().contains('Open $name failed') &&
          RegExp(r'Win32 error [1-9][0-9]*').hasMatch(error.toString()))),
    );
  }, skip: !Platform.isWindows || library == null);
}
