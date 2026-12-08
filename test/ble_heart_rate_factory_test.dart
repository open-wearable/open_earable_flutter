import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/open_earable_flutter.dart';
import 'package:open_earable_flutter/src/models/devices/ble_heart_rate_factory.dart';
import 'package:universal_ble/universal_ble.dart';

class FakeGatt extends Fake implements BleGattManager {
  final values = StreamController<List<int>>.broadcast();
  final subscribed = Completer<void>();
  String? disconnected;
  bool batteryAvailable = false;
  bool batteryDiscoveryFails = false;
  List<int> batteryData = [65];

  @override
  Future<bool> hasCharacteristic({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
  }) async {
    expect(deviceId, 'test-watch');
    expect(serviceId, BleHeartRateFactory.batteryServiceUuid);
    expect(characteristicId, BleHeartRateFactory.batteryLevelUuid);
    if (batteryDiscoveryFails) throw StateError('Discovery failed');
    return batteryAvailable;
  }

  @override
  Future<List<int>> read({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
  }) async {
    expect(deviceId, 'test-watch');
    expect(serviceId, BleHeartRateFactory.batteryServiceUuid);
    expect(characteristicId, BleHeartRateFactory.batteryLevelUuid);
    return batteryData;
  }

  @override
  Future<Stream<List<int>>> subscribe({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
  }) async {
    expect(deviceId, 'test-watch');
    expect(serviceId, BleHeartRateFactory.serviceUuid);
    expect(characteristicId, BleHeartRateFactory.measurementUuid);
    subscribed.complete();
    return values.stream;
  }

  @override
  Future<void> disconnect(String deviceId) async {
    disconnected = deviceId;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final device = DiscoveredDevice(
    id: 'test-watch',
    name: 'Test Watch',
    manufacturerData: Uint8List(0),
    rssi: -50,
    serviceUuids: const [],
  );

  test('HRS decoder handles formats, optional fields and invalid contact', () {
    expect(decodeHeartRateBpm([0, 72]), 72);
    expect(decodeHeartRateBpm([1, 0x2c, 1]), 300);
    expect(decodeHeartRateBpm([0x16, 85, 0, 4]), 85);
    expect(decodeHeartRateBpm([8, 80, 0, 0]), 80);
    for (final invalid in <List<int>>[
      [], [0], [1, 72], [4, 80], [0, 0], [8, 80], [16, 80, 0],
    ]) {
      expect(decodeHeartRateBpm(invalid), isNull);
    }
  });

  test('Factory requires a notifying HRS measurement characteristic', () async {
    final factory = BleHeartRateFactory();
    expect(await factory.matches(device, []), isFalse);
    expect(await factory.matches(device, [
      BleService(BleHeartRateFactory.serviceUuid, []),
    ]), isFalse);
    expect(await factory.matches(device, [
      BleService(BleHeartRateFactory.serviceUuid, [
        BleCharacteristic(BleHeartRateFactory.measurementUuid,
            [CharacteristicProperty.read], []),
      ]),
    ]), isFalse);
    expect(await factory.matches(device, [
      BleService(BleHeartRateFactory.serviceUuid, [
        BleCharacteristic(BleHeartRateFactory.measurementUuid,
            [CharacteristicProperty.notify], []),
      ]),
    ]), isTrue);
    expect(WearableManager().wearableFactories.last, isA<BleHeartRateFactory>());
  });

  test('Battery capability is conditional and validates percentage', () async {
    final gatt = FakeGatt()..batteryAvailable = true;
    addTearDown(gatt.values.close);
    final factory = BleHeartRateFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    final wearable = await factory.createFromDevice(device);
    final battery = wearable.requireCapability<BatteryLevelStatus>();
    expect(await battery.readBatteryPercentage(), 65);
    for (final invalid in <List<int>>[[], [101], [1, 2]]) {
      gatt.batteryData = invalid;
      await expectLater(battery.readBatteryPercentage(), throwsFormatException);
    }
    expect(wearable.requireCapability<SensorManager>().sensors.single,
        isA<HeartRateSensor>());
  });

  test('Missing or failing battery discovery does not block HR', () async {
    final gatt = FakeGatt();
    addTearDown(gatt.values.close);
    final factory = BleHeartRateFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    for (final fail in [false, true]) {
      gatt.batteryDiscoveryFails = fail;
      final wearable = await factory.createFromDevice(device);
      expect(wearable.hasCapability<BatteryLevelStatus>(), isFalse);
      expect(wearable.requireCapability<SensorManager>().sensors.single,
          isA<HeartRateSensor>());
    }
  });

  test('Factory exposes live BPM and uses the existing GATT disconnect', () async {
    final gatt = FakeGatt();
    addTearDown(gatt.values.close);
    final factory = BleHeartRateFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    final wearable = await factory.createFromDevice(device);
    final sensor = wearable.requireCapability<SensorManager>().sensors.single;
    expect(sensor, isA<HeartRateSensor>());
    expect(sensor.axisUnits, ['BPM']);
    final before = DateTime.now().millisecondsSinceEpoch;
    final result = sensor.sensorStream.first;
    await gatt.subscribed.future;
    await Future<void>.delayed(Duration.zero);
    gatt.values.add([1]);
    gatt.values.add([0, 88]);
    final value = await result.timeout(const Duration(seconds: 2))
        as HeartRateSensorValue;
    expect(value.heartRateBpm, 88);
    expect(value.timestamp, greaterThanOrEqualTo(before));
    await wearable.disconnect();
    expect(gatt.disconnected, device.id);
  });
}
