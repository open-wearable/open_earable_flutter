import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_earable_flutter/open_earable_flutter.dart';
import 'package:open_earable_flutter/src/models/devices/galaxy_watch_factory.dart';
import 'package:open_earable_flutter/src/models/devices/galaxy_watch_protocol.dart';
import 'package:universal_ble/universal_ble.dart';

class _WatchGatt extends Fake implements BleGattManager {
  final streams = <String, StreamController<List<int>>>{};
  final commands = <int>[];
  final subscribes = <String>[];
  bool connected = true;
  int mask = 0;
  bool running = false;
  bool ecg = false;
  bool extended = true;
  bool rejectSubscription = false;
  int discoveryCalls = 0;
  int disconnectCalls = 0;

  StreamController<List<int>> controller(String uuid) =>
      streams.putIfAbsent(uuid, () => StreamController<List<int>>.broadcast());

  @override
  bool isConnected(String deviceId) => connected;

  @override
  Future<bool> hasCharacteristic({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
  }) async {
    discoveryCalls++;
    return GalaxyWatchChannel.values.any((c) => c.uuid == characteristicId);
  }

  @override
  Future<Stream<List<int>>> subscribe({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
  }) async {
    expect(serviceId, GalaxyWatchFactory.service);
    subscribes.add(characteristicId);
    if (rejectSubscription) throw StateError('CCCD refused');
    return controller(characteristicId).stream;
  }

  @override
  Future<void> write({
    required String deviceId,
    required String serviceId,
    required String characteristicId,
    required List<int> byteData,
    bool withoutResponse = false,
  }) async {
    expect(characteristicId, GalaxyWatchFactory.control);
    final command = byteData.single;
    commands.add(command);
    if (command == 1) running = true;
    if (command == 2) running = false;
    if (command == 0x10) ecg = true;
    if (command == 0x1f) ecg = false;
    if (command >= 0x30 && command <= 0x37) mask |= 1 << (command - 0x30);
    if (command >= 0x40 && command <= 0x47) mask &= ~(1 << (command - 0x40));
    if (command >= 0x30 && command <= 0x47) running = mask != 0;
    final status = ByteData(16)
      ..setUint8(6, 73)
      ..setUint8(7, running ? 1 : 0)
      ..setUint8(9, ecg ? 1 : 0)
      ..setUint8(12, mask)
      ..setUint16(14, extended ? 0x4443 : 0, Endian.little);
    controller(GalaxyWatchFactory.status).add(status.buffer.asUint8List());
  }

  @override
  Future<void> disconnect(String deviceId) async {
    disconnectCalls++;
    connected = false;
  }

  Future<void> close() async {
    for (final stream in streams.values) {
      await stream.close();
    }
  }
}

void main() {
  final device = DiscoveredDevice(
    id: 'watch-test', name: 'Galaxy Watch5 Pro (test)',
    manufacturerData: Uint8List(0), rssi: -42, serviceUuids: const [],
  );

  test('Factory requires a writable control and notifying status in custom service', () async {
    final factory = GalaxyWatchFactory();
    expect(await factory.matches(device, []), isFalse);
    expect(await factory.matches(device, [
      BleService(GalaxyWatchFactory.service, [
        BleCharacteristic(GalaxyWatchFactory.control, [CharacteristicProperty.write], []),
        BleCharacteristic(GalaxyWatchFactory.status, [CharacteristicProperty.notify], []),
      ]),
    ]), isTrue);
    expect(await factory.matches(device, [
      BleService(GalaxyWatchFactory.service, [
        BleCharacteristic(GalaxyWatchFactory.control, [CharacteristicProperty.write], []),
      ]),
    ]), isFalse);
  });

  test('Watch exposes Ring-style BLE targets without a redundant group switch', () async {
    final gatt = _WatchGatt();
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    final deviceModel = await factory.createFromDevice(device);
    expect(await deviceModel.requireCapability<BatteryLevelStatus>()
        .readBatteryPercentage(), 73);
    final sensors = deviceModel.requireCapability<SensorManager>().sensors;
    expect(sensors.length, 10);
    final ppg = sensors.singleWhere((s) => s.sensorName == 'PPG');
    expect(ppg.axisNames, ['Green', 'Red', 'Infrared']);
    expect(ppg.relatedConfigurations.map((c) => c.name), ['PPG']);
    final result = ppg.sensorStream.first;
    await Future<void>.delayed(Duration.zero);
    final bytes = ByteData(24)
      ..setInt64(0, 1797465600123, Endian.little)
      ..setInt32(8, 12, Endian.little)
      ..setInt32(12, 34, Endian.little)
      ..setInt32(16, 56, Endian.little);
    gatt.controller(GalaxyWatchChannel.ppg.uuid).add(bytes.buffer.asUint8List());
    expect((await result.timeout(const Duration(seconds: 2))).valueStrings,
        ['12.0', '34.0', '56.0']);

    final configs = deviceModel.requireCapability<SensorConfigurationManager>();
    final all = configs.sensorConfigurations;
    expect(all.map((c) => c.name), isNot(contains('Continuous sensors (group)')));
    expect(all.where((c) => c.name == 'HR / IBI').length, 1);
    expect(all.where((c) => c.name == 'ECG (on demand)').length, 1);
    final route = all.singleWhere((c) => c.name == 'PPG');
    expect(route, isA<ConfigurableSensorConfiguration>());
    final values = route.values.whereType<SensorFrequencyConfigurationValue>();
    expect(values.map((v) => v.frequencyHz).toSet(), {25.0});
    expect(route.offValue, isA<ConfigurableSensorConfigurationValue>());
    expect((route.offValue! as ConfigurableSensorConfigurationValue).options, isEmpty);
    final on = route.values.singleWhere((v) =>
        v is ConfigurableSensorConfigurationValue && v.options.isNotEmpty);
    final initial = await configs.sensorConfigurationStream.first;
    expect(initial[route], route.offValue);

    final enabled = configs.sensorConfigurationStream.firstWhere((m) =>
        m[route] == on);
    route.setConfiguration(on);
    await enabled.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(0x30));
    expect(gatt.commands, isNot(contains(0x01)));
    expect(gatt.running, isTrue);

    final hr = all.singleWhere((c) => c.name == 'HR / IBI');
    final hrHz = hr.values.whereType<SensorFrequencyConfigurationValue>();
    expect(hrHz.map((v) => v.frequencyHz).toSet(), {1.0});
    final hrOn = hr.values.singleWhere((v) =>
        v is ConfigurableSensorConfigurationValue && v.options.isNotEmpty);
    final both = configs.sensorConfigurationStream.firstWhere((m) =>
        m[hr] == hrOn && m[route] == on);
    hr.setConfiguration(hrOn);
    await both.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(0x31));

    final ppgOff = configs.sensorConfigurationStream.firstWhere((m) =>
        m[route] == route.offValue);
    route.setConfiguration(route.offValue!);
    await ppgOff.timeout(const Duration(seconds: 2));
    expect(gatt.running, isTrue); // HR stays on.

    final allOff = configs.sensorConfigurationStream.firstWhere((m) =>
        m[hr] == hr.offValue);
    hr.setConfiguration(hr.offValue!);
    await allOff.timeout(const Duration(seconds: 2));
    expect(gatt.running, isFalse);
    expect(gatt.commands, containsAll([0x40, 0x41]));

    final ecgConfig = all.singleWhere((c) => c.name == 'ECG (on demand)');
    final measuring = configs.sensorConfigurationStream.firstWhere((m) =>
        m[ecgConfig]?.key == 'On');
    ecgConfig.setConfiguration(ecgConfig.values.singleWhere((v) => v.key == 'On'));
    await measuring.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(0x10));
    await deviceModel.disconnect();
    expect(gatt.commands.sublist(gatt.commands.length - 2), [2, 0x1f]);
  });

  test('Uses the common discovery result instead of rediscovering every sensor', () async {
    final gatt = _WatchGatt();
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    expect(await factory.matches(device, [
      BleService(GalaxyWatchFactory.service, [
        BleCharacteristic(GalaxyWatchFactory.control, [CharacteristicProperty.write], []),
        BleCharacteristic(GalaxyWatchFactory.status, [CharacteristicProperty.notify], []),
        BleCharacteristic(GalaxyWatchChannel.ppg.uuid, [CharacteristicProperty.notify], []),
      ]),
    ]), isTrue);
    final watch = await factory.createFromDevice(device);
    expect(gatt.discoveryCalls, 0);
    expect(watch.requireCapability<SensorManager>().sensors.map((s) => s.sensorName), ['PPG']);
    await watch.disconnect();
  });

  test('A refused status subscription closes the failed link and permits a fresh attempt', () async {
    final gatt = _WatchGatt()..rejectSubscription = true;
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    await expectLater(factory.createFromDevice(device), throwsStateError);
    expect(gatt.disconnectCalls, 1);
    expect(gatt.connected, isFalse);
    gatt.connected = true;
    gatt.rejectSubscription = false;
    final watch = await factory.createFromDevice(device);
    expect(await watch.requireCapability<BatteryLevelStatus>().readBatteryPercentage(), 73);
    await watch.disconnect();
  });

  test('Outdated companion is rejected instead of showing nonfunctional controls', () async {
    final gatt = _WatchGatt()..extended = false;
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    await expectLater(factory.createFromDevice(device),
        throwsA(isA<StateError>().having(
          (e) => e.message, 'message', contains('Install the current'),
        )));
    expect(gatt.disconnectCalls, 1);
  });

}
