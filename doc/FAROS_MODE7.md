# Faros mode 7 — DCES V0

The SDK provides the fixed mode-7 parser, Windows COM transport, session,
WearableManager.connectFaros, ECG SensorManager and optional Recorder metadata.
No device settings or clocks are written; BLE connection routing is unchanged.

## Verified reference configuration

Source: DCES R2 handoff (2026-12-07) and the user's faros_live.py
(SHA-256: 10efdc433be786f0ee0b57e80bf0482b92bf54b165675cb3001ba62635696881).
Protocol reference: https://github.com/bwrc/faros-streamer-2
(original MIT notice in lib/src/models/devices/faros/LICENSE.faros-streamer-2).

Only settings wba14101110 are supported: 248 bytes per packet, MEP signature,
little-endian uint32 counter at offset 4, 50 little-endian signed int16 ECG
counts at offset 8, little-endian CRC16-XMODEM at offset 246. ECG has one
channel, nominal 250 Hz, 1 microvolt/count. Other fields remain undecoded.
The transport must verify settings before passing bytes to this parser.
No commands are sent by the parser.

A new parser and sequence tracker are required for every session. The
packet counter and sample index are not an absolute device timestamp.
A future transport must retain host receive time separately and document
its measurement point. No clock synchronization is implied by this code.
Forward gaps are estimated using the reference modulo-counter heuristic;
duplicates and backward counters are marked as discontinuities. The counter
alone cannot distinguish loss, reorder and device reset unambiguously.

## Testing

From the SDK root:

    flutter pub get
    flutter test test/faros_protocol_test.dart

All fixtures are synthetic; no physiological data or device identifiers
are committed. The known CRC check and synthetic frame CRC were calculated
independently using Python binascii.crc_hqx. Dart tests still require
execution in a Flutter environment. Native Windows transport, application build, Recorder export and hardware coexistence must still be verified.

## Native Windows path and exported data

Pair the Faros in Windows and select its **outgoing** SPP COM port. Close any
other program using the port first. WearableManager.connectFaros('COM5') uses
a bundled Windows-only C++ DLL in a dedicated Dart isolate. Win32 errors are
captured before crossing FFI and pending overlapped I/O completes before buffers
are freed. Serial settings: 115200 8N1 with no flow control,
200 ms read timeout and 2 s write timeout. No BLE factory or Python process is
used. No USB connection or firmware changes are required.

The session checks wbagds, then wbaoms, then wbaom7, and requires a valid MEP
packet before reporting connected. It stops on request or after 10 s without
a valid frame, sends wbaoms, looks for the ACK and a quiet stream, and closes
the port. Windows driver open time and native I/O behavior remain to be tested.
Disconnect explicitly before closing the app; forced termination cannot guarantee
the standby handshake.

ECG values are raw signed counts scaled by 1 µV/count. The sensor timestamp
is **nominal relative microseconds**, beginning at the first accepted packet
of each connection, not epoch time and not the Faros clock. Forward gaps
advance by the estimated missing sample count; backward/duplicate counters
create a new continuity segment without inventing their actual time gap.
The Recorder can append optional Faros-specific metadata columns:

- session_start_unix_us: host wall-clock identifier captured at session setup.
- host_received_unix_us: wall clock after native overlapped read completes.
- host_received_monotonic_us: elapsed stopwatch time from COM worker open.
- packet_counter, sample_index_in_packet, continuity_segment: device counter,
  sample offset and local segment.
- raw_ecg_count, nominal_sample_rate_hz, microvolts_per_count: raw measurement
  and configuration.
- crc_invalid_candidates_total, estimated_missing_packets_total,
  discontinuities_total: cumulative observations (CRC count as of read end).

Samples in the same read share its receive timestamp. No absolute acquisition
timestamp, clock offset, drift or transport delay is asserted. Reconnecting
starts a new session and resets relative time. ACC/RR and EDF coexistence are
out of scope of this increment. Tests use synthetic data only.

Run all SDK Faros tests:
    flutter test test/faros_protocol_test.dart test/faros_session_test.dart test/faros_recorder_test.dart
