import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import 'models.dart';
import 'enrollment.dart';
import 'home_wifi.dart';
import 'ios_hotspot.dart';
import 'pump_link.dart';

const _service = 'cf397500-c85f-4f3c-9134-fd84f7ab5611';
const _command = 'cf397501-c85f-4f3c-9134-fd84f7ab5611';
const _result = 'cf397502-c85f-4f3c-9134-fd84f7ab5611';

const _timeout = Duration(seconds: 3);

/// What a controller may call itself, e.g. `pump-s3`.
final _pumpName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9 ._-]{0,25}$');

/// Discover only our GATT service. A previously linked pump has priority:
/// [rememberedName] is what it called itself when the app last connected.
/// Without a name (a pump not connected to yet, or one known only by the id
/// kept in the Keychain) every pump in range is a candidate, and
/// [BlePumpLink.authenticate] turns away one that is not [rememberedId].
/// An explicit name is useful at a desk with both development boards.
Future<PumpLink?> discoverPump(
  String? rememberedId, {
  required Enrollment enrollment,
  String? rememberedName,
  void Function(String?)? progress,
  Future<String> Function(List<String>)? choose,
  void Function(Object error)? failed,
  void Function(String id, String name)? named,
}) async {
  const target = String.fromEnvironment('PUMP_BLE_NAME');
  final wanted = target.isNotEmpty ? target : rememberedName ?? '';
  if (defaultTargetPlatform == TargetPlatform.iOS &&
      await UniversalBle.getBluetoothAvailabilityState().timeout(_timeout) !=
          AvailabilityState.poweredOn) {
    return null;
  }
  if (kDebugMode) {
    debugPrint(
      'Pump Bluetooth: ${await UniversalBle.getBluetoothAvailabilityState()}',
    );
  }
  final found = Completer<void>();
  // By device, so that a pump first reported under a name the system had
  // cached and then under the one it advertises is listed once.
  final names = <String, String>{};
  final pickFirst = wanted.isEmpty && choose != null;
  final subscription = UniversalBle.scanStream.listen((device) {
    final name = device.name ?? '';
    if (wanted.isNotEmpty ? name != wanted : !_pumpName.hasMatch(name)) return;
    names[device.deviceId] = name;
    if (!found.isCompleted) found.complete();
  });
  try {
    await UniversalBle.startScan(
      scanFilter: ScanFilter(withServices: [_service]),
    );
    await found.future.timeout(const Duration(seconds: 3));
    if (pickFirst) {
      await Future<void>.delayed(const Duration(milliseconds: 850));
    }
  } finally {
    await subscription.cancel();
    await UniversalBle.stopScan();
  }
  final candidates = {
    for (final entry in names.entries) entry.value: entry.key,
  };
  final name = pickFirst && candidates.length > 1
      ? await choose(candidates.keys.toList()..sort())
      : candidates.keys.first;
  final id = candidates[name]!;
  try {
    await UniversalBle.connect(id, timeout: const Duration(seconds: 6));
    await UniversalBle.discoverServices(
      id,
      timeout: const Duration(seconds: 6),
    );
    if (kDebugMode) debugPrint("Pump connected, checking pairing");
    // Trigger the OS pairing sheet with a harmless protected read. Never
    // leave a Start queued behind a pairing sheet.
    await UniversalBle.read(
      id,
      _service,
      _result,
      timeout: const Duration(seconds: 60),
    );
    if (kDebugMode) debugPrint("Pump protected read succeeded");
    final link = BlePumpLink(
      address: 'ble://$id',
      write: (packet) =>
          UniversalBle.write(id, _service, _command, packet, timeout: _timeout),
      read: () => UniversalBle.read(id, _service, _result, timeout: _timeout),
      disconnect: () async {
        await UniversalBle.disconnect(id);
      },
    );
    await link.authenticate(enrollment, rememberedId, progress);
    // Kept for finding this pump again and for joining its Wi-Fi network.
    final board = link.pumpId;
    if (board != null) named?.call(board, name);
    return link;
  } catch (error) {
    await UniversalBle.disconnect(id);
    // A controller whose settings were erased has lost its half of the
    // Bluetooth pairing. iOS keeps the other half and will not pair again
    // until the person removes it, so say so instead of failing silently.
    if (staleBluetoothPairing(error)) progress?.call('forget:$name');
    failed?.call(error);
    rethrow;
  }
}

/// Whether [error] is the system reporting that the controller no longer has
/// the Bluetooth pairing this device remembers.
bool staleBluetoothPairing(Object error) =>
    error.toString().toLowerCase().contains('removed pairing information');

class BlePumpLink implements PumpLink, WifiKeySource, WifiSetupLink {
  BlePumpLink({
    required this.address,
    required this.write,
    required this.read,
    required this.disconnect,
    this.pairingPoll = const Duration(milliseconds: 350),
    this.pairingTimeout = const Duration(seconds: 45),
    this.scanPoll = const Duration(milliseconds: 300),
    this.scanTimeout = const Duration(seconds: 12),
  });

  @override
  final String address;
  final Future<void> Function(Uint8List) write;
  final Future<Uint8List> Function() read;
  final Future<void> Function() disconnect;

  /// How often a phone without a key asks an idle controller whether its next
  /// enrollment window has opened.
  final Duration pairingPoll;

  /// How long an unregistered phone keeps trying, across several pairing
  /// cycles, before it asks the person to move closer.
  final Duration pairingTimeout;

  /// How often the controller is asked whether its look around for Wi-Fi
  /// networks is done, and how long that may take.
  final Duration scanPoll;
  final Duration scanTimeout;
  @override
  Future<String> readWifiKey() async => (await _request(8))['wifi'] as String;

  Future<void> authenticate(
    Enrollment keys,
    String? expected,
    void Function(String?)? progress,
  ) async {
    var hello = await _request(5);
    final id = hello['id'];
    if (id is! String ||
        !RegExp(r'^[0-9a-f]{12}$').hasMatch(id) ||
        expected != null && expected != id) {
      throw const PumpRefused('wrong board');
    }
    await keys.load(id);
    _keys = keys;

    Future<void> prove() async {
      final digest = keys.sign('ble', hello['nonce'] as String);
      final accepted = await _request(7, 0, 0, 0, digest.bytes);
      if (accepted['ok'] != true) throw const PumpRefused('locked');
      progress?.call(null);
    }

    if (keys.enrolled) {
      try {
        await prove();
        return;
      } on PumpRefused {
        // The controller does not know this key: an interrupted first claim
        // left it on the phone, or the controller's registry was erased. A
        // challenge is good for one proof only, so ask for a new one and
        // carry on like a new phone.
        hello = await _hello(id);
        progress?.call(hello['open'] == true ? 'near' : 'waiting');
        hello = await _waitForWindow(id, hello, progress);
      }
    } else {
      progress?.call(hello['open'] == true ? 'near' : 'waiting');
      hello = await _waitForWindow(id, hello, progress);
    }

    // The controller offers short windows while it is idle. A window can be
    // missed, or a proximity check can fail because the phone is too far
    // away; either way the app stays connected and tries the next one.
    final deadline = DateTime.now().add(pairingTimeout);
    var tooFar = false;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final secret = await _proximity(progress);
        if (secret != null) {
          await keys.save(id, secret);
          await prove();
          return;
        }
      } on PumpRefused catch (error) {
        if (error.reason != 'far' && error.reason != 'locked') rethrow;
        tooFar = error.reason == 'far';
      }
      if (!DateTime.now().isBefore(deadline)) break;
      // The old answer still says "open" although the controller has closed
      // the window after a failed attempt, so ask again before waiting.
      hello = await _hello(id);
      // The controller pauses for a moment after a failed closeness check.
      // What helps then is moving the phone closer, not waiting.
      final step = tooFar ? 'near' : 'waiting';
      if (hello['open'] != true) progress?.call(step);
      hello = await _waitForWindow(
        id,
        hello,
        progress,
        until: deadline,
        waiting: step,
      );
    }
    progress?.call('near');
    throw const PumpRefused('closer');
  }

  /// A fresh challenge, with the controller's current pairing state.
  Future<Map<String, dynamic>> _hello(String id) async {
    final hello = await _request(5);
    if (hello['id'] != id) throw const PumpRefused('wrong board');
    return hello;
  }

  /// Asks for a fresh challenge until the controller says a new phone may
  /// enroll. The nonce changes with every answer, so the latest one is kept.
  Future<Map<String, dynamic>> _waitForWindow(
    String id,
    Map<String, dynamic> hello,
    void Function(String?)? progress, {
    DateTime? until,
    String waiting = 'waiting',
  }) async {
    final deadline = until ?? DateTime.now().add(pairingTimeout);
    while (hello['open'] != true) {
      // Only an idle controller that is cycling is worth holding the BLE
      // link for. A fill, an active registered session, a full registry or a
      // cooldown after a stop must not be blocked by a phone that is only
      // waiting to enroll.
      final state = hello['pairing'];
      if (state != 'discovery' && state != 'cooldown') {
        progress?.call('locked');
        throw const PumpRefused('locked');
      }
      if (!DateTime.now().isBefore(deadline)) {
        if (waiting == 'near') throw const PumpRefused('closer');
        progress?.call('locked');
        throw const PumpRefused('locked');
      }
      await Future<void>.delayed(pairingPoll);
      hello = await _hello(id);
      if (hello['open'] != true) progress?.call(waiting);
    }
    return hello;
  }

  /// Holds the phone still while the controller checks the signal strength.
  /// Returns the one-time secret when the phone is close enough.
  Future<String?> _proximity(void Function(String?)? progress) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      final sample = await _request(6);
      if (sample['secret'] case final String key) {
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
          throw const FormatException('unexpected pairing secret');
        }
        return key;
      }
      progress?.call((sample['samples'] as int? ?? 0) > 0 ? 'hold' : 'near');
      await Future<void>.delayed(pairingPoll);
    }
    return null;
  }

  /// The key this link proved when it connected. Needed to ask the controller
  /// to drop it again when the phone unpairs.
  Enrollment? _keys;

  /// The id of the controller at the other end, once it has been proven.
  String? get pumpId => _keys?.id;

  bool _closed = false;
  int _tag = Random.secure().nextInt(1 << 31);
  Future<void> _tail = Future.value();

  // One outstanding transaction at a time. Queue a page at a time so that
  // a Stop can pass a history download between pages.
  Future<Map<String, dynamic>> _request(
    int op, [
    int a = 0,
    int b = 0,
    int c = 0,
    List<int> proof = const [],
  ]) {
    final fields = ByteData(12)
      ..setUint32(0, a, Endian.little)
      ..setUint32(4, b, Endian.little)
      ..setUint32(8, c, Endian.little);
    return _send(op, [...fields.buffer.asUint8List(), ...proof]);
  }

  /// Sends request [op] with [payload] after its number and tag, and waits
  /// for the answer that carries the same tag.
  Future<Map<String, dynamic>> _send(int op, List<int> payload) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    final clock = Stopwatch()..start();
    return previous
        .then((_) async {
          if (_closed || clock.elapsed >= _timeout) {
            throw TimeoutException('BLE queue');
          }
          final tag = _tag = (_tag + 1) & 0xffffffff;
          final packet = ByteData(5 + payload.length)
            ..setUint8(0, op)
            ..setUint32(1, tag, Endian.little);
          packet.buffer.asUint8List().setAll(5, payload);
          await write(packet.buffer.asUint8List())
              .timeout(_timeout - clock.elapsed);
          while (!_closed && clock.elapsed < _timeout) {
            final bytes = await read().timeout(_timeout - clock.elapsed);
            final reply = jsonDecode(utf8.decode(bytes));
            if (reply is Map && reply['tag'] == tag) {
              final body = reply['body'];
              if (body is! Map<String, dynamic>) {
                throw const FormatException('BLE response');
              }
              if (body['error'] != null) {
                throw PumpRefused(body['error'].toString());
              }
              return body;
            }
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
          throw TimeoutException('No matching BLE reply');
        })
        .whenComplete(done.complete);
  }

  @override
  Future<PumpStatus> status() async => PumpStatus.fromJson(await _request(0));

  @override
  Future<PumpStatus> start({
    required DateTime now,
    required Duration limit,
    Duration? uptime,
  }) async {
    if (uptime == null) throw const PumpRefused('missing uptime');
    return PumpStatus.fromJson(
      await _request(
        1,
        now.millisecondsSinceEpoch ~/ 1000,
        limit.inSeconds,
        uptime.inSeconds,
      ),
    );
  }

  @override
  Future<PumpStatus> stop({int? fillId}) async {
    final id = fillId ?? (await status()).fillId;
    if (id == null) return status();
    return PumpStatus.fromJson(await _request(2, id));
  }

  @override
  Future<List<FillSession>> sessionsAfter(
    int id, {
    required String deviceId,
  }) async {
    final all = <FillSession>[];
    while (all.length < 48) {
      final entries = (await _request(3, id))['sessions'];
      if (entries is! List || entries.length > 4) {
        throw const FormatException('BLE history');
      }
      for (final item in entries) {
        final session = FillSession.fromDevice(deviceId, item);
        if (session.id <= id) {
          throw const FormatException('Out of order history');
        }
        all.add(session);
        id = session.id;
      }
      if (entries.length < 4) break;
    }
    return all;
  }

  @override
  Future<void> unpair() async {
    final keys = _keys;
    if (keys == null || !keys.enrolled) throw const PumpRefused('locked');
    final hello = await _request(5);
    final id = hello['id'];
    final nonce = hello['nonce'];
    if (id is! String || nonce is! String || id != keys.id) {
      throw const PumpRefused('wrong board');
    }
    final proof = keys.sign('ble', nonce);
    final reply = await _request(9, 0, 0, 0, proof.bytes);
    if (reply['ok'] != true) throw const PumpRefused('locked');
  }

  @override
  Future<PumpWifi> wifi() async => PumpWifi.fromJson(await _request(10));

  @override
  Future<List<WifiNetwork>> networks() async {
    await _request(11);
    final found = <WifiNetwork>[];
    final clock = Stopwatch()..start();
    while (true) {
      final page = await _request(12, found.length);
      if (page['busy'] == true) {
        if (clock.elapsed > scanTimeout) throw TimeoutException('Wi-Fi scan');
        await Future<void>.delayed(scanPoll);
        continue;
      }
      final entries = page['aps'];
      final total = page['n'];
      if (entries is! List || entries.length > 4 || total is! int) {
        throw const FormatException('BLE network list');
      }
      found.addAll(entries.map(WifiNetwork.fromDevice));
      if (entries.isEmpty || found.length >= total) return found;
    }
  }

  @override
  Future<PumpWifi> joinWifi(List<int> ssid, String password) async {
    final key = utf8.encode(password);
    if (ssid.isEmpty || ssid.length > 32 || key.length > 64) {
      throw const PumpRefused('refused');
    }
    return PumpWifi.fromJson(
      await _send(13, [ssid.length, ...ssid, key.length, ...key]),
    );
  }

  @override
  Future<PumpWifi> forgetWifi() async => PumpWifi.fromJson(await _request(14));

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(disconnect().catchError((Object _) {}));
  }
}
