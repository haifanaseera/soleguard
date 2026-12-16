import 'dart:async';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'insole_source.dart';

/// Receives live readings from the real insole over Bluetooth Low Energy.
///
/// Details from Person A (firmware):
///  - The ESP32 is the BLE server, the phone is the client.
///  - Device name: SoleGuard-001
///  - One characteristic with NOTIFY and READ. Notifications must be switched
///    on by the app before any data arrives.
///  - One reading per second, as JSON text (UTF-8) ending with "\n".
///  - The firmware asks for MTU 247. If the phone agrees, a reading arrives in
///    one notification, otherwise in 20-byte chunks. ChunkedInsoleSource
///    handles both.
///  - Only ONE phone can be connected at a time.
///
/// Notes from the flutter_blue_plus documentation:
///  - Android allows only 5 scans per 30 seconds, so do not press Connect
///    again and again.
///  - Android asks for an MTU of 512 by itself when connecting.
///  - flutter_blue_plus 2.x needs a licence argument on connect(). Educational
///    and nonprofit projects use License.nonprofit (free).
class BleInsoleSource extends ChunkedInsoleSource {
  static const String deviceName = 'SoleGuard-001';
  static final Guid serviceUuid = Guid('5a3b0001-6f1e-4c1a-9a53-501e6a7d0001');
  static final Guid characteristicUuid =
      Guid('5a3b0002-6f1e-4c1a-9a53-501e6a7d0001');

  static bool _logsEnabled = false;

  BluetoothDevice? _device;
  StreamSubscription<List<int>>? _valueSub;
  StreamSubscription<BluetoothConnectionState>? _connectionSub;
  StreamSubscription<List<ScanResult>>? _scanSub;

  bool _active = false;

  /// True only once notifications are switched on. The connection listener
  /// reports "disconnected" at the very start (before we are connected), so
  /// it must be ignored until this is true.
  bool _reachedConnected = false;

  @override
  String get label => 'Bluetooth: $deviceName';

  @override
  Future<void> start() async {
    _active = true;
    _reachedConnected = false;
    resetBuffer();
    setStatus(LiveStatus.connecting);

    if (!_logsEnabled) {
      // Shows everything the plugin does in the debug console. Useful for the
      // first tests; harmless afterwards.
      FlutterBluePlus.setLogLevel(LogLevel.verbose, color: false);
      _logsEnabled = true;
    }

    try {
      if (await FlutterBluePlus.isSupported == false) {
        throw StateError('This phone does not support Bluetooth Low Energy.');
      }

      // 1. Bluetooth must be on, and the app must be allowed to use it.
      //    The first time, Android shows a permission pop-up: tap Allow.
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        try {
          await FlutterBluePlus.turnOn(); // Android only
        } catch (_) {}
      }
      final adapter = await FlutterBluePlus.adapterState
          .where(
            (s) =>
                s == BluetoothAdapterState.on ||
                s == BluetoothAdapterState.unauthorized,
          )
          .first
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw TimeoutException(
              'Bluetooth is off or was not allowed. Switch Bluetooth on, '
              'allow the permission pop-up, and try again.',
            ),
          );
      if (adapter == BluetoothAdapterState.unauthorized) {
        throw StateError(
          'Bluetooth permission was denied. In the phone settings, allow '
          '"Nearby devices" for this app, then try again.',
        );
      }
      if (!_active) return;

      // 2. Look for the insole. The two filters are "or": a device matching
      //    the name OR the service is accepted.
      final found = Completer<BluetoothDevice>();
      _scanSub = FlutterBluePlus.onScanResults.listen(
        (results) {
          for (final r in results) {
            final byName = r.advertisementData.advName == deviceName;
            final byService =
                r.advertisementData.serviceUuids.contains(serviceUuid);
            if ((byName || byService) && !found.isCompleted) {
              found.complete(r.device);
            }
          }
        },
        onError: (Object e) {
          if (!found.isCompleted) found.completeError(e);
        },
      );
      await FlutterBluePlus.startScan(
        withNames: [deviceName],
        withServices: [serviceUuid],
        timeout: const Duration(seconds: 15),
      );
      final device = await found.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw TimeoutException(
          'Could not find $deviceName. Is the insole powered on? Is no other '
          'phone connected to it? Is Location switched on in the phone?',
        ),
      );
      await FlutterBluePlus.stopScan();
      await _scanSub?.cancel();
      _scanSub = null;
      if (!_active) return;

      // 3. Connect (up to 3 tries: Android sometimes fails the first time).
      _device = device;
      _connectionSub = device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected &&
            _active &&
            _reachedConnected) {
          _reachedConnected = false;
          setError('The insole disconnected.');
        }
      });

      Object? lastError;
      for (var attempt = 1; attempt <= 3; attempt++) {
        try {
          await device.connect(license: License.nonprofit);
          lastError = null;
          break;
        } catch (e) {
          lastError = e;
          if (!_active) return;
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      if (lastError != null) throw lastError;
      if (!_active) return;

      // 4. Find the characteristic and switch notifications on.
      final services = await device.discoverServices();
      BluetoothCharacteristic? characteristic;
      for (final s in services) {
        if (s.uuid != serviceUuid) continue;
        for (final c in s.characteristics) {
          if (c.uuid == characteristicUuid) characteristic = c;
        }
      }
      if (characteristic == null) {
        throw StateError(
          'Connected, but the insole does not have the expected Bluetooth '
          'service. Check the UUIDs with the firmware.',
        );
      }

      _valueSub = characteristic.onValueReceived.listen(handleBytes);
      device.cancelWhenDisconnected(_valueSub!);
      await characteristic.setNotifyValue(true);

      _reachedConnected = true;
      if (_active) setStatus(LiveStatus.connected);
    } catch (e) {
      setError(_describe(e));
      await _cleanup();
    }
  }

  String _describe(Object e) {
    if (e is TimeoutException) return e.message ?? 'Timed out.';
    if (e is StateError) return e.message;
    return '$e';
  }

  Future<void> _cleanup() async {
    _reachedConnected = false;
    await _scanSub?.cancel();
    await _valueSub?.cancel();
    await _connectionSub?.cancel();
    _scanSub = null;
    _valueSub = null;
    _connectionSub = null;
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    try {
      // Always disconnect: the insole accepts only one phone at a time.
      await _device?.disconnect();
    } catch (_) {}
    _device = null;
  }

  @override
  Future<void> stop() async {
    _active = false;
    await _cleanup();
    setStatus(LiveStatus.idle);
  }
}
