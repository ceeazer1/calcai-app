import 'dart:async';
import 'dart:convert';

import 'package:calcai_app/models/calcai_device.dart';
import 'package:calcai_app/services/ble_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// Exercise the locked Darwin bridge without contacting native hardware.
// ignore: depend_on_referenced_packages
import 'package:flutter_blue_plus_darwin/flutter_blue_plus_darwin.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('flutter_blue_plus/methods');
const _codec = StandardMethodCodec();
const _id = '00000000-0000-0000-0000-00000000C62E';
const _service = '021a9004-0382-4aea-bff4-6b3f1c5adfb4';
const _command = '021a9006-0382-4aea-bff4-6b3f1c5adfb4';
const _status = '021a9008-0382-4aea-bff4-6b3f1c5adfb4';
final _calls = <MethodCall>[];
final _commands = <String>[];
bool _nativeConnected = false;
bool _includeStatus = true;
bool _statusCanNotify = true;
int? _notifyError;
Completer<void>? _disconnectGate;

Future<void> _emit(String method, Map<String, Object?> arguments) async {
  final delivered = Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _channel.name,
        _codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) => delivered.complete(),
      );
  await delivered.future;
}

Map<String, Object?> _identity(String uuid) => {
  'remote_id': _id,
  'service_uuid': _service,
  'characteristic_uuid': uuid,
  'instance_id': 0,
};

Map<String, Object?> _characteristic(String uuid, {bool notify = false}) => {
  ..._identity(uuid),
  'properties': {
    'broadcast': 0,
    'read': 1,
    'write_without_response': uuid == _command ? 1 : 0,
    'write': uuid == _command ? 1 : 0,
    'notify': notify ? 1 : 0,
    'indicate': 0,
    'authenticated_signed_writes': 0,
    'extended_properties': 0,
    'notify_encryption_required': 0,
    'indicate_encryption_required': 0,
  },
  'descriptors': [
    if (notify) {..._identity(uuid), 'descriptor_uuid': '2902'},
  ],
};

Future<void> _connectionEvent(bool connected) async {
  _nativeConnected = connected;
  await _emit('OnConnectionStateChanged', {
    'remote_id': _id,
    'connection_state': connected ? 1 : 0,
    'disconnect_reason_code': connected ? null : 23789258,
    'disconnect_reason_string': connected ? null : 'connection canceled',
  });
}

Future<void> _characteristicEvent(String event, String uuid, Object value) =>
    _emit(event, {
      ..._identity(uuid),
      'value': Uint8List.fromList(utf8.encode(jsonEncode(value))),
      'success': 1,
      'error_code': 0,
      'error_string': 'success',
    });

Future<Object?> _native(MethodCall call) async {
  _calls.add(call);
  switch (call.method) {
    case 'flutterRestart':
    case 'connectedCount':
      return 0;
    case 'getAdapterState':
      return {'adapter_state': 4};
    case 'setLogLevel':
    case 'setOptions':
    case 'isSupported':
    case 'stopScan':
      return true;
    case 'connect':
      unawaited(_connectionEvent(true));
      return true;
    case 'discoverServices':
      unawaited(
        _emit('OnDiscoveredServices', {
          'remote_id': _id,
          'services': [
            {
              'remote_id': _id,
              'service_uuid': _service,
              'characteristics': [
                _characteristic(_command),
                if (_includeStatus)
                  _characteristic(_status, notify: _statusCanNotify),
              ],
            },
          ],
          'success': 1,
          'error_code': 0,
          'error_string': 'success',
        }),
      );
      return true;
    case 'setNotifyValue':
      unawaited(
        _emit('OnDescriptorWritten', {
          ..._identity(_status),
          'descriptor_uuid': '2902',
          'value': Uint8List.fromList([_notifyError == null ? 1 : 0, 0]),
          'success': _notifyError == null ? 1 : 0,
          'error_code': _notifyError ?? 0,
          'error_string': _notifyError == null
              ? 'success'
              : 'Encrypted notification subscription rejected',
        }),
      );
      return true;
    case 'disconnect':
      if (!_nativeConnected) return false;
      unawaited(() async {
        await _disconnectGate?.future;
        await _connectionEvent(false);
      }());
      return true;
    case 'writeCharacteristic':
      final data = call.arguments as Map;
      final value = jsonDecode(utf8.decode(data['value'] as Uint8List));
      _commands.add((value as Map)['cmd'] as String);
      unawaited(
        _characteristicEvent('OnCharacteristicWritten', _command, value),
      );
      return true;
    case 'readCharacteristic':
      unawaited(
        _characteristicEvent('OnCharacteristicReceived', _command, {
          'cmd': 'capabilities',
          'pairingApprovalVersion': 2,
        }),
      );
      return true;
    default:
      throw StateError('Unapproved native operation: ${call.method}');
  }
}

int _count(String method) => _calls.where((c) => c.method == method).length;

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 500 && !predicate(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  expect(
    predicate(),
    isTrue,
    reason: 'Intercepted native operation did not finish',
  );
}

CalcAiDevice _device() => CalcAiDevice(
  device: BluetoothDevice.fromId(_id),
  advertisementName: 'CALCAI-C62E',
  rssi: -40,
);

BleService _serviceUnderTest() {
  final ble = BleService();
  addTearDown(() async {
    if (_disconnectGate?.isCompleted == false) _disconnectGate!.complete();
    await ble.disconnect();
    ble.dispose();
  });
  return ble;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    FlutterBluePlusDarwin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, _native);
    await FlutterBluePlus.setLogLevel(LogLevel.none);
  });
  setUp(() {
    _calls.clear();
    _commands.clear();
    _nativeConnected = false;
    _includeStatus = true;
    _statusCanNotify = true;
    _notifyError = null;
    _disconnectGate = null;
    SharedPreferences.setMockInitialValues({});
  });

  for (final code in [5, 15, 133]) {
    test(
      'failed Darwin CCCD callback $code stops setup until disconnect',
      () async {
        _notifyError = code;
        _disconnectGate = Completer<void>();
        final ble = _serviceUnderTest();
        final readyStates = <DeviceConnectionState>[];
        Future<int>? negotiation;
        ble.addListener(() {
          if (ble.connectionState == DeviceConnectionState.ready &&
              negotiation == null) {
            readyStates.add(ble.connectionState);
            negotiation = ble.negotiatePairing().catchError((_) => 0);
          }
        });
        addTearDown(() async => await negotiation);

        var completed = false;
        final connect = ble
            .connectToDevice(_device())
            .then((_) => completed = true);
        await _until(() => _count('disconnect') > 0 || completed);
        expect(_count('setNotifyValue'), 1);
        expect(_count('disconnect'), 1);
        expect(
          completed,
          isFalse,
          reason: 'Wait for the native disconnect callback',
        );
        expect(_nativeConnected, isTrue);
        expect(readyStates, isEmpty);
        expect(
          _commands,
          isEmpty,
          reason: 'Cancel must not start capabilities or claim',
        );

        _disconnectGate!.complete();
        await connect;
        expect(_nativeConnected, isFalse);
        expect(ble.connectionState, DeviceConnectionState.disconnected);
        expect(ble.connectedDevice, isNull);
        expect(ble.error, contains('Leave Bluetooth open'));
      },
    );
  }

  test('same peripheral can reconnect after CCCD rejection', () async {
    _notifyError = 5;
    final ble = _serviceUnderTest();
    await ble.connectToDevice(_device());
    expect(_nativeConnected, isFalse);
    expect(_commands, isEmpty);

    _notifyError = null;
    await ble.connectToDevice(_device());
    expect(ble.connectionState, DeviceConnectionState.ready);
    expect(await ble.negotiatePairing(), 2);
    expect(_count('connect'), 2);
    expect(_commands, ['capabilities']);
    final write = _calls.singleWhere((c) => c.method == 'writeCharacteristic');
    expect((write.arguments as Map)['write_type'], 0);
    expect(_commands, isNot(contains('uimode')));
  });

  test(
    'successful subscription still receives normal Wi-Fi notifications',
    () async {
      final ble = _serviceUnderTest();
      await ble.connectToDevice(_device());
      expect(ble.connectionState, DeviceConnectionState.ready);
      await _characteristicEvent('OnCharacteristicReceived', _status, {
        'status': 'connected',
        'ssid': 'Fixture Wi-Fi',
      });
      await _until(() => ble.provisioningState == ProvisioningState.success);
      expect(ble.connectedSsid, 'Fixture Wi-Fi');
      expect(_count('setNotifyValue'), 1);
      expect(_count('disconnect'), 0);
    },
  );

  for (final hasStatus in [false, true]) {
    test(
      'older ${hasStatus ? 'read-only' : 'absent'} status stays compatible',
      () async {
        _includeStatus = hasStatus;
        _statusCanNotify = false;
        final ble = _serviceUnderTest();
        await ble.connectToDevice(_device());
        expect(ble.connectionState, DeviceConnectionState.ready);
        expect(_count('setNotifyValue'), 0);
        expect(await ble.negotiatePairing(), 2);
      },
    );
  }
}
