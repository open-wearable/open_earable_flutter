# Faros mode 7 — DCES V0

This first increment is a pure Dart parser and session-local packet counter,
not a device integration. It adds no dependencies and does not change BLE,
device configuration, clocks, Recorder, or application behavior.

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
execution in a Flutter environment. Hardware tests, native Windows serial
transport, WearableManager integration, timestamp export and Recorder
validation are subsequent increments.
