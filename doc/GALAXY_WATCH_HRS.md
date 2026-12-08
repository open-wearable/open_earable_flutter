# Galaxy Watch / standard BLE Heart Rate — DCES

The fallback BLE Heart Rate factory accepts the Heart Rate Service (0x180D)
with a notifying Heart Rate Measurement characteristic (0x2A37). Existing
device-specific factories retain priority. No serial number or MAC address
is hardcoded, and no Samsung proprietary service is assumed.

## Galaxy Watch5 Pro (SM-R920)

The watch must broadcast the standard BLE Heart Rate profile. An ordinary
Samsung Health heart-rate screen or Bluetooth pairing is not sufficient.
Install a compatible broadcaster on the watch, for example Heart for
Bluetooth (https://play.google.com/store/apps/details?id=lukas.the.coder.heartforbluetooth),
grant sensor/Bluetooth permissions and start broadcasting. This is a
third-party app; its availability and behavior must be checked on the actual
watch and installed Wear OS version.

On Windows, open Connect Devices, disable the OpenEarable-only name filter,
scan and connect to the name advertised by the broadcaster. Wear the watch
and open Sensors > Live data, then use the existing Recorder for CSV export.
Stop the recording before disconnecting. No Windows pairing is required by
this integration itself; broadcaster-specific pairing requirements may differ.

## Data semantics

- HR: integer BPM from standard 8-bit or 16-bit Heart Rate Measurement.
- Invalid/truncated packets, zero and explicit no-contact readings are ignored.
- Timestamp: host notification reception Unix milliseconds, not a sensor
  acquisition timestamp. No synchronization or latency guarantee.
- This is processed optical HR, not raw PPG, ECG, IMU or RR interval data.
- The broadcaster determines sampling/update cadence and filtering.

## Qualification

The SDK tests use synthetic HRS packets and a fake GATT manager. Physical
watch interoperability, notification delivery, CSV recording, sampling cadence
and simultaneous operation with the Faros/ring/earbuds remain unverified.
Do not commit physiological data, device addresses or private logs.
