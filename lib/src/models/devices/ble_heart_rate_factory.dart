import 'package:universal_ble/universal_ble.dart';

import '../../../open_earable_flutter.dart' show logger;
import '../../managers/ble_gatt_manager.dart';
import '../capabilities/battery_level.dart';
import '../capabilities/sensor.dart';
import '../capabilities/sensor_manager.dart';
import '../capabilities/sensor_specializations/heart_rate_sensor.dart';
import '../wearable_factory.dart';
import 'discovered_device.dart';
import 'wearable.dart';

/// Fallback for standard Bluetooth SIG Heart Rate Service peripherals.
/// Device-specific factories take priority; a name alone is not sufficient.
class BleHeartRateFactory extends WearableFactory {
  static const serviceUuid = '0000180d-0000-1000-8000-00805f9b34fb';
  static const measurementUuid = '00002a37-0000-1000-8000-00805f9b34fb';

  static const batteryServiceUuid = '0000180f-0000-1000-8000-00805f9b34fb';
  static const batteryLevelUuid = '00002a19-0000-1000-8000-00805f9b34fb';

  @override
  Set<String> get usedServiceUuids => const {serviceUuid, batteryServiceUuid};

  @override
  Future<bool> matches(
    DiscoveredDevice device,
    List<BleService> services,
  ) async =>
      services.any((service) =>
          service.uuid.toLowerCase() == serviceUuid &&
          service.characteristics.any((characteristic) =>
              characteristic.uuid.toLowerCase() == measurementUuid &&
              characteristic.properties.contains(CharacteristicProperty.notify)));

  @override
  Future<Wearable> createFromDevice(
    DiscoveredDevice device, {
    Set<ConnectionOption> options = const {},
  }) async {
    final manager = bleManager;
    final notifier = disconnectNotifier;
    if (manager == null || notifier == null) {
      throw StateError('Heart Rate factory is not initialized.');
    }
    final wearable = _BleHeartRateWearable(
      name: device.name,
      disconnectNotifier: notifier,
      deviceId: device.id,
      manager: manager,
    );
    // Battery is optional in the Heart Rate Profile. Do not fail an otherwise
    // valid heart-rate connection if this service is unavailable.
    try {
      if (await manager.hasCharacteristic(
        deviceId: device.id,
        serviceId: batteryServiceUuid,
        characteristicId: batteryLevelUuid,
      )) {
        wearable.registerCapability<BatteryLevelStatus>(
          _BleHeartRateBattery(manager, device.id),
        );
      }
    } catch (error) {
      logger.w('Optional BLE battery discovery failed: $error');
    }
    return wearable;
  }
}

class _BleHeartRateWearable extends Wearable implements SensorManager {
  _BleHeartRateWearable({
    required super.name,
    required super.disconnectNotifier,
    required this.deviceId,
    required BleGattManager manager,
  }) : _manager = manager,
       _sensor = _BleHeartRateSensor(manager, deviceId);

  final BleGattManager _manager;
  final _BleHeartRateSensor _sensor;

  @override
  final String deviceId;

  @override
  String? getWearableIconPath({
    bool darkmode = false,
    WearableIconVariant variant = WearableIconVariant.single,
  }) => name.trim().toLowerCase().startsWith('galaxy watch5')
      ? 'packages/open_earable_flutter/assets/wearable_icons/galaxy_watch/watch.webp'
      : null;

  @override
  List<Sensor> get sensors => List.unmodifiable([_sensor]);

  @override
  Future<void> disconnect() => _manager.disconnect(deviceId);
}

/// Standard Battery Service, independent of the heart-rate notifications.
class _BleHeartRateBattery implements BatteryLevelStatus {
  _BleHeartRateBattery(this._manager, this._deviceId);

  final BleGattManager _manager;
  final String _deviceId;

  @override
  Future<int> readBatteryPercentage() async {
    final data = await _manager.read(
      deviceId: _deviceId,
      serviceId: BleHeartRateFactory.batteryServiceUuid,
      characteristicId: BleHeartRateFactory.batteryLevelUuid,
    );
    if (data.length != 1 || data[0] < 0 || data[0] > 100) {
      throw const FormatException('Invalid BLE battery level');
    }
    return data[0];
  }

  @override
  Stream<int> get batteryPercentageStream async* {
    // Sequential reads avoid overlapping polls. Cancel the subscription or
    // disconnect to stop polling.
    while (_manager.isConnected(_deviceId)) {
      yield await readBatteryPercentage();
      await Future<void>.delayed(const Duration(seconds: 5));
    }
  }
}

class _BleHeartRateSensor extends HeartRateSensor {
  _BleHeartRateSensor(this._manager, this._deviceId);

  final BleGattManager _manager;
  final String _deviceId;

  @override
  Stream<HeartRateSensorValue> get sensorStream async* {
    final notifications = await _manager.subscribe(
      deviceId: _deviceId,
      serviceId: BleHeartRateFactory.serviceUuid,
      characteristicId: BleHeartRateFactory.measurementUuid,
    );
    await for (final data in notifications) {
      // HRS carries no device timestamp; this is host notification reception
      // time (Unix milliseconds), not optical measurement time.
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final bpm = decodeHeartRateBpm(data);
      if (bpm != null) {
        yield HeartRateSensorValue(heartRateBpm: bpm, timestamp: timestamp);
      }
    }
  }
}

/// Parse the SIG Heart Rate Measurement format (8- or 16-bit BPM).
/// Ignore truncated packets, explicit no-contact reports and zero readings.
/// RR intervals and energy expenditure are not exposed as measured ECG.
int? decodeHeartRateBpm(List<int> data) {
  if (data.length < 2) return null;
  final flags = data[0];
  final wide = (flags & 1) != 0;
  var offset = wide ? 3 : 2;
  if (data.length < offset) return null;
  if ((flags & 0x04) != 0 && (flags & 0x02) == 0) return null;
  final bpm = wide ? data[1] | (data[2] << 8) : data[1];
  if ((flags & 0x08) != 0) offset += 2;
  if (data.length < offset) return null;
  if ((flags & 0x10) != 0 &&
      (data.length - offset < 2 || (data.length - offset).isOdd)) {
    return null;
  }
  return bpm > 0 ? bpm : null;
}
