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
  int mask = 0x17;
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

  test('Negotiates real battery, ten sensor graphs and independent routing commands', () async {
    final gatt = _WatchGatt();
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    final deviceModel = await factory.createFromDevice(device);
    final battery = deviceModel.requireCapability<BatteryLevelStatus>();
    expect(await battery.readBatteryPercentage(), 73);
    final sensors = deviceModel.requireCapability<SensorManager>().sensors;
    expect(sensors.length, 10);
    final ppg = sensors.singleWhere((s) => s.sensorName == 'PPG');
    expect(ppg.axisNames, ['Green', 'Red', 'Infrared']);
    expect(ppg.relatedConfigurations.map((c) => c.name), [
      'Continuous sensors (group)', 'PPG (BLE output)',
    ]);
    final result = ppg.sensorStream.first;
    await Future<void>.delayed(Duration.zero);
    final bytes = ByteData(20)
      ..setUint32(0, 1000, Endian.little)
      ..setInt32(4, 12, Endian.little)
      ..setInt32(8, 34, Endian.little)
      ..setInt32(12, 56, Endian.little);
    gatt.controller(GalaxyWatchChannel.ppg.uuid).add(bytes.buffer.asUint8List());
    expect((await result.timeout(const Duration(seconds: 2))).valueStrings,
        ['12.0', '34.0', '56.0']);

    final configs = deviceModel.requireCapability<SensorConfigurationManager>();
    final initial = await configs.sensorConfigurationStream.first;
    final group = configs.sensorConfigurations.singleWhere(
      (c) => c.name == 'Continuous sensors (group)');
    expect(initial[group]?.key, 'Off');
    final ppgRoute = configs.sensorConfigurations.singleWhere(
      (c) => c.name == 'PPG (BLE output)');
    expect(initial[ppgRoute]?.key, 'On');
    final disabled = configs.sensorConfigurationStream.firstWhere(
      (state) => state[ppgRoute]?.key == 'Off');
    ppgRoute.setConfiguration(ppgRoute.offValue!);
    await disabled.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(0x40));

    final enabled = configs.sensorConfigurationStream.firstWhere(
      (state) => state[group]?.key == 'On');
    group.setConfiguration(group.values.singleWhere((v) => v.key == 'On'));
    await enabled.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(1));

    final ecgConfig = configs.sensorConfigurations.singleWhere(
      (c) => c.name == 'ECG (on demand)');
    final measuring = configs.sensorConfigurationStream.firstWhere(
      (state) => state[ecgConfig]?.key == 'On');
    ecgConfig.setConfiguration(ecgConfig.values.singleWhere((v) => v.key == 'On'));
    await measuring.timeout(const Duration(seconds: 2));
    expect(gatt.commands, contains(0x10));
    await deviceModel.disconnect();
    expect(gatt.commands.sublist(gatt.commands.length - 2), [2, 0x1f]);
    expect(gatt.connected, isFalse);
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

  test('Unmodified bridge exposes only the two actual acquisition controls', () async {
    final gatt = _WatchGatt()..extended = false;
    addTearDown(gatt.close);
    final factory = GalaxyWatchFactory()
      ..bleManager = gatt
      ..disconnectNotifier = WearableDisconnectNotifier();
    final watch = await factory.createFromDevice(device);
    expect(watch.requireCapability<SensorConfigurationManager>()
        .sensorConfigurations.map((c) => c.name),
        ['Continuous sensors (group)', 'ECG (on demand)']);
    await watch.disconnect();
  });
}
