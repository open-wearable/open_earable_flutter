import 'dart:async';

import 'package:universal_ble/universal_ble.dart';

import '../../../open_earable_flutter.dart' show logger;
import '../../managers/ble_gatt_manager.dart';
import '../capabilities/battery_level.dart';
import '../capabilities/sensor.dart';
import '../capabilities/sensor_configuration.dart';
import '../capabilities/sensor_configuration_specializations/configurable_sensor_configuration.dart';
import '../capabilities/sensor_configuration_specializations/sensor_frequency_configuration.dart';
import '../capabilities/sensor_configuration_specializations/streamable_sensor_configuration.dart';
import '../capabilities/sensor_configuration_manager.dart';
import '../capabilities/sensor_manager.dart';
import '../wearable_factory.dart';
import 'discovered_device.dart';
import 'galaxy_watch_protocol.dart';
import 'wearable.dart';

// An option overrides equality, so Dart forbids it in a const Set literal.
// Share an immutable runtime set, as the existing OpenRing factory does.
final Set<SensorConfigurationOption> _watchStreamTarget =
    Set<SensorConfigurationOption>.unmodifiable({const StreamSensorConfigOption()});

/// Matches the custom research bridge, never an arbitrary Galaxy Watch name.
/// The standard Heart Rate factory remains the fallback for Heart for Bluetooth.
class GalaxyWatchFactory extends WearableFactory {
  static final service = galaxyWatchUuid('0001');
  static final control = galaxyWatchUuid('0006');
  static final status = galaxyWatchUuid('0007');

  // Use the service tree already discovered by the common BleManager.
  // A fresh match replaces any previous snapshot for the rotating device ID.
  final _matchedCharacteristics = <String, Set<String>>{};

  @override
  Set<String> get usedServiceUuids => {service};

  @override
  Future<bool> matches(DiscoveredDevice device, List<BleService> services) async {
    _matchedCharacteristics.remove(device.id);
    for (final discovered in services) {
      if (discovered.uuid.toLowerCase() != service) continue;
      final writable = discovered.characteristics.any((c) =>
          c.uuid.toLowerCase() == control &&
          c.properties.contains(CharacteristicProperty.write));
      final notifying = discovered.characteristics
          .where((c) => c.properties.contains(CharacteristicProperty.notify))
          .map((c) => c.uuid.toLowerCase()).toSet();
      if (writable && notifying.contains(status)) {
        _matchedCharacteristics[device.id] = notifying;
        return true;
      }
    }
    return false;
  }

  @override
  Future<Wearable> createFromDevice(DiscoveredDevice device, {
    Set<ConnectionOption> options = const {},
  }) async {
    final manager = bleManager;
    final notifier = disconnectNotifier;
    if (manager == null || notifier == null) {
      throw StateError('Galaxy Watch factory not initialized');
    }
    GalaxyWatchWearable? wearable;
    try {
      final channels = <GalaxyWatchChannel>[];
      final discovered = _matchedCharacteristics.remove(device.id);
      final available = <String, bool>{};
      for (final channel in GalaxyWatchChannel.values) {
        final present = discovered != null
            ? discovered.contains(channel.uuid)
            : (available[channel.uuid] ??= await manager.hasCharacteristic(
                deviceId: device.id, serviceId: service,
                characteristicId: channel.uuid));
        if (present) channels.add(channel);
      }
      wearable = GalaxyWatchWearable(
        name: device.name, deviceId: device.id, manager: manager,
        disconnectNotifier: notifier, channels: channels,
      );
      // The subscription itself must succeed: a rejected CCCD is not a
      // usable connection. Only the subsequent status/battery reply is optional.
      await wearable.initialize();
      return wearable;
    } catch (error, stack) {
      logger.w('Galaxy Watch initialization failed for ${device.id}: $error');
      logger.t(stack);
      // Do not leave a native connection behind when the factory fails
      // before WearableManager can register the wearable.
      try {
        await manager.disconnect(device.id);
      } catch (cleanupError) {
        logger.w('Galaxy Watch failed-connection cleanup: $cleanupError');
      } finally {
        await wearable?._dispose();
      }
      rethrow;
    }
  }
}

class GalaxyWatchWearable extends Wearable
    implements SensorManager, SensorConfigurationManager, BatteryLevelStatus {
  GalaxyWatchWearable({
    required super.name, required super.disconnectNotifier,
    required this.deviceId, required BleGattManager manager,
    required List<GalaxyWatchChannel> channels,
  }) : _manager = manager, _channels = List.unmodifiable(channels) {
    _ecg = _WatchConfiguration('ECG (on demand)', _send, 0x10, 0x1f);
    addDisconnectListener(() { unawaited(_dispose()); });
  }

  final BleGattManager _manager;
  final List<GalaxyWatchChannel> _channels;
  final Map<int, _WatchOutputConfiguration> _routing = {};
  @override
  final String deviceId;
  late final _WatchConfiguration _ecg;
  late final List<Sensor> _sensors;
  late final List<SensorConfiguration> _configurations;
  final _statuses = StreamController<GalaxyWatchStatus>.broadcast();
  StreamSubscription<List<int>>? _statusSubscription;
  GalaxyWatchStatus? _latest;
  Future<void> _commands = Future.value();
  bool _closed = false;

  Future<void> initialize() async {
    final stream = await _manager.subscribe(
      deviceId: deviceId, serviceId: GalaxyWatchFactory.service,
      characteristicId: GalaxyWatchFactory.status,
    );
    _statusSubscription = stream.listen((bytes) {
      final value = GalaxyWatchStatus.decode(bytes);
      if (value != null && !_closed) {
        _latest = value;
        _statuses.add(value);
      }
    }, onError: (Object error, StackTrace stack) {
      if (!_closed) _statuses.addError(error, stack);
    });
    try {
      final first = _latest == null
          ? _statuses.stream.first.timeout(const Duration(seconds: 5))
          : Future.value(_latest!);
      // Start waiting before requesting status, so a fast reply cannot be lost.
      await Future.wait<void>([
        first.then<void>((_) {}),
        _send(0x20),
      ]);
    } catch (error) {
      logger.w('Galaxy Watch initial status request failed: $error');
    }
    // The research companion reports the per-sensor routing extension.
    // Without it an old companion still needs the hidden group switch:
    // never claim the new per-sensor UX works against that firmware.
    if (_latest?.routingMask == null) {
      throw StateError(
        'Galaxy Watch companion does not support per-sensor controls. '
        'Install the current OpenWearables DCES Wear OS companion.',
      );
    }
    for (final channel in _channels) {
      final bit = channel.routingBit;
      if (bit == null || _routing.containsKey(bit)) continue;
      final name = bit == 1 ? 'HR / IBI' : channel.title;
      // Fixed native Samsung tracker rates from the Health Sensor SDK
      // data specifications. Android sensors are sampled by the OS at
      // its requested delay; do not manufacture a guaranteed rate.
      final double? nominalHz = switch (bit) {
        0 || 2 => 25.0,
        1 => 1.0,
        _ => null,
      };
      _routing[bit] = _WatchOutputConfiguration(
        name: name,
        send: _send,
        bit: bit,
        nominalFrequencyHz: nominalHz,
      );
    }
    _sensors = List.unmodifiable(_channels.map((c) => _WatchSensor(
      channel: c, manager: _manager, deviceId: deviceId,
      configurations: [
        if (c == GalaxyWatchChannel.ecg) _ecg
        else if (_routing.containsKey(c.routingBit)) _routing[c.routingBit]!,
      ],
    )));
    _configurations = List.unmodifiable([
      ..._routing.values,
      if (_channels.contains(GalaxyWatchChannel.ecg)) _ecg,
    ]);
  }

  // Serialise writes; the next command still runs after an earlier failure.
  Future<void> _send(int command) {
    final result = _commands.then((_) {
      if (_closed) throw StateError('Galaxy Watch disconnected');
      return _manager.write(deviceId: deviceId, serviceId: GalaxyWatchFactory.service,
        characteristicId: GalaxyWatchFactory.control, byteData: [command]);
    });
    _commands = result.then<void>((_) {}, onError: (Object e, StackTrace s) {});
    return result;
  }

  @override
  String? getWearableIconPath({
    bool darkmode = false,
    WearableIconVariant variant = WearableIconVariant.single,
  }) => 'packages/open_earable_flutter/assets/wearable_icons/galaxy_watch/watch.webp';

  @override
  List<Sensor> get sensors => _sensors;
  @override
  List<SensorConfiguration> get sensorConfigurations => _configurations;

  Map<SensorConfiguration, SensorConfigurationValue> _configurationState(GalaxyWatchStatus s) => {
    if (_configurations.contains(_ecg))
      _ecg: s.ecgActive ? _ecg.on : _ecg.offValue!,
    if (s.routingMask != null)
      for (final entry in _routing.entries)
        entry.value: s.streaming && (s.routingMask! & (1 << entry.key)) != 0
            ? entry.value.on : entry.value.offValue!,
  };

  @override
  Stream<Map<SensorConfiguration, SensorConfigurationValue>> get sensorConfigurationStream async* {
    final initial = _latest;
    if (initial != null) yield _configurationState(initial);
    yield* _statuses.stream.map(_configurationState);
  }

  @override
  Future<int> readBatteryPercentage() async {
    final initial = _latest?.battery;
    if (initial != null) return initial;
    final value = _statuses.stream.where((s) => s.battery != null).first
        .timeout(const Duration(seconds: 5));
    // Periodic status notifications are sent by the bridge every 2 seconds.
    return (await value).battery!;
  }

  @override
  Stream<int> get batteryPercentageStream async* {
    final initial = _latest?.battery;
    if (initial != null) yield initial;
    yield* _statuses.stream.where((s) => s.battery != null).map((s) => s.battery!).distinct();
  }

  Future<void> _dispose() async {
    if (_closed) return;
    _closed = true;
    await _statusSubscription?.cancel();
    await _statuses.close();
  }

  @override
  Future<void> disconnect() async {
    try {
      if (_manager.isConnected(deviceId)) {
        // Stop both acquisition groups before closing a deliberate connection.
        try {
          await _send(0x02);
          await _send(0x1f);
        } catch (error) {
          logger.w('Galaxy Watch stop before disconnect failed: $error');
        }
      }
    } finally {
      try { await _manager.disconnect(deviceId); } finally { await _dispose(); }
    }
  }
}

/// Ring-compatible per-stream settings. Enabling the BLE target is sufficient:
/// the Wear OS companion starts the continuous Samsung/Android group on demand.
/// Fixed rates are *nominal*, not arbitrary commands sent to Samsung.
class _WatchOutputConfiguration extends SensorConfiguration<_WatchOutputValue>
    implements ConfigurableSensorConfiguration<_WatchOutputValue> {
  _WatchOutputConfiguration({
    required String name,
    required Future<void> Function(int) send,
    required int bit,
    required double? nominalFrequencyHz,
  }) : this._(
          name,
          send,
          bit,
          nominalFrequencyHz == null
              ? _WatchOutputValue(const {})
              : _WatchRateValue(nominalFrequencyHz, const {}),
          nominalFrequencyHz == null
              ? _WatchOutputValue(_watchStreamTarget)
              : _WatchRateValue(nominalFrequencyHz, _watchStreamTarget),
        );

  _WatchOutputConfiguration._(
    String name, this.send, this.bit, _WatchOutputValue off, this.on,
  ) : super(name: name, values: [off, on], offValue: off);

  final Future<void> Function(int) send;
  final int bit;
  final _WatchOutputValue on;

  @override
  Set<SensorConfigurationOption> get availableOptions =>
      _watchStreamTarget;

  @override
  void setConfiguration(_WatchOutputValue configuration) {
    if (!values.contains(configuration)) {
      throw ArgumentError.value(configuration, 'configuration');
    }
    final enabled = configuration.options.any((o) => o is StreamSensorConfigOption);
    unawaited(send((enabled ? 0x30 : 0x40) + bit).catchError((Object error) {
      logger.w('Galaxy Watch $name route update failed: $error');
    }));
  }
}

class _WatchOutputValue extends SensorConfigurationValue
    implements ConfigurableSensorConfigurationValue {
  _WatchOutputValue(this.options)
      : super(key: options.any((o) => o is StreamSensorConfigOption) ? 'On' : 'Off');

  @override
  final Set<SensorConfigurationOption> options;

  @override
  _WatchOutputValue withoutOptions() => _WatchOutputValue(const {});

  @override
  bool operator ==(Object other) =>
      other is _WatchOutputValue &&
      other.key == key &&
      other.options.length == options.length &&
      other.options.containsAll(options);

  @override
  int get hashCode => Object.hash(key, Object.hashAllUnordered(options));
}

/// Two variants at the one hardware-supported frequency, exactly as with
/// OpenRing: no user-selectable Samsung tracker sample rate is invented.
class _WatchRateValue extends SensorFrequencyConfigurationValue
    implements _WatchOutputValue {
  _WatchRateValue(double hz, this.options)
      : super(frequencyHz: hz, key: '${hz}Hz ${options.isEmpty ? "off" : "stream"}');

  @override
  final Set<SensorConfigurationOption> options;

  @override
  _WatchRateValue withoutOptions() => _WatchRateValue(frequencyHz, const {});

  @override
  bool operator ==(Object other) =>
      other is _WatchRateValue &&
      other.frequencyHz == frequencyHz &&
      other.options.length == options.length &&
      other.options.containsAll(options);

  @override
  int get hashCode => Object.hash(frequencyHz, Object.hashAllUnordered(options));
}

class _WatchConfiguration extends SensorConfiguration<SensorConfigurationValue> {
  _WatchConfiguration(String name, Future<void> Function(int) send, int start, int stop)
      : this._(name, send, start, stop,
          SensorConfigurationValue(key: 'Off'), SensorConfigurationValue(key: 'On'));
  _WatchConfiguration._(String name, this.send, this.start, this.stop,
      SensorConfigurationValue off, this.on)
      : super(name: name, values: [off, on], offValue: off);

  final Future<void> Function(int) send;
  final int start, stop;
  final SensorConfigurationValue on;

  @override
  void setConfiguration(SensorConfigurationValue configuration) {
    if (configuration.key != on.key && configuration.key != offValue!.key) {
      throw ArgumentError.value(configuration, 'configuration');
    }
    unawaited(send(configuration.key == on.key ? start : stop).catchError((Object error) {
      logger.w('Galaxy Watch command failed: $error');
    }));
  }
}

class _WatchSensor extends Sensor<SensorDoubleValue> {
  _WatchSensor({
    required this.channel, required this.manager, required this.deviceId,
    required List<SensorConfiguration> configurations,
  }) : super(sensorName: channel.title, chartTitle: channel.title,
    shortChartTitle: channel.title, relatedConfigurations: configurations);

  final GalaxyWatchChannel channel;
  final BleGattManager manager;
  final String deviceId;
  @override
  List<String> get axisNames => channel.axes;
  @override
  List<String> get axisUnits => channel.units;

  @override
  Stream<SensorDoubleValue> get sensorStream async* {
    final stream = await manager.subscribe(
      deviceId: deviceId, serviceId: GalaxyWatchFactory.service,
      characteristicId: channel.uuid,
    );
    await for (final packet in stream) {
      final sample = decodeGalaxyWatchSample(channel, packet);
      if (sample != null) {
        yield SensorDoubleValue(values: sample.values, timestamp: sample.uptimeMs);
      }
    }
  }
}
