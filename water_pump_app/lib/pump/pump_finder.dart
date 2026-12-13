import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'fill_store.dart';
import 'ios_hotspot.dart';
import 'pump_link.dart';

/// Tries paired Bluetooth first, then looks on the current Wi-Fi network,
/// and only then turns to the pump's own network.
///
/// The pump announces itself as `waterpump.local`. Looking that name up can
/// take a second or two, so the address it last answered at is tried at the
/// same time and whichever responds first wins.
///
/// Once the app belongs to a pump (see [FillStore.pumpId]) only that pump is
/// accepted. Another pump controller that answers is turned away and
/// reported in [otherPump].
class PumpFinder {
  PumpFinder({
    required this.store,
    this.fixedAddress,
    this.bluetooth,
    this.bleOnly = false,
    this.hotspot,
    this.includeAccessPoint = false,
    PumpLink Function(String address)? connect,
    Future<String?> Function(String host)? resolve,
  }) : _connect = connect ?? HttpPumpLink.new,
       _resolve = resolve ?? _lookUp;

  static const hostname = 'waterpump.local';

  final FillStore store;
  final Future<PumpLink?> Function(String? id)? bluetooth;
  final bool bleOnly;
  final IosHotspot? hotspot;
  final bool includeAccessPoint;
  static const directHost = '192.168.4.1';

  /// Skips the search and talks to this address only (for development).
  final String? fixedAddress;
  final PumpLink Function(String address) _connect;
  final Future<String?> Function(String host) _resolve;
  String? _otherPump;

  /// Set while the Bluetooth link in particular is needed, as it is for
  /// setting up Wi-Fi. A search that does not find the pump over Bluetooth
  /// then comes back empty instead of moving on to Wi-Fi, which on a phone
  /// could mean asking to change networks in the middle of that.
  bool holdToBluetooth = false;

  /// The id of a pump controller that answered the latest [find] but is not
  /// the one this app belongs to. Null if none did.
  String? get otherPump => _otherPump;

  /// A link to the pump, or null if it did not answer anywhere.
  Future<PumpLink?> find() async {
    _otherPump = null;
    if (fixedAddress == null && bluetooth != null) {
      PumpLink? direct;
      try {
        direct = await bluetooth!(store.pumpId);
        if (direct != null) {
          final status = await direct.status();
          if (store.pumpId == null || status.deviceId == store.pumpId) {
            if (hotspot != null) {
              if (store.pumpId == null) await store.setPumpId(status.deviceId);
              await hotspot!.remember(status.deviceId, direct);
            }
            return direct;
          }
          _otherPump = status.deviceId;
        }
      } catch (error) {
        if (kDebugMode) debugPrint("Pump discovery: $error");
        // Bluetooth may be off or unavailable. Keep looking on Wi-Fi.
      }
      direct?.close();
      if (bleOnly || holdToBluetooth) return null;
    }
    final lastAddress = store.lastAddress;
    if (hotspot != null && fixedAddress == null) {
      // A pump that has joined the home network is reached there, where the
      // phone already is. The pump's own network is the last resort: joining
      // it takes the phone off the home Wi-Fi.
      if (lastAddress != null) {
        final home = await _firstToAnswer({lastAddress, hostname}.toList());
        if (home != null) return home;
      }
      return hotspot!.fallback(
        store.pumpId,
        () => _connect(directHost),
        name: store.pumpName,
      );
    }
    final link = await _firstToAnswer(
      fixedAddress != null
          ? [fixedAddress!]
          : {
              ?lastAddress,
              hostname,
              if (includeAccessPoint) directHost,
            }.toList(),
    );
    if (link != null && link.address == hostname) unawaited(_remember());
    return link;
  }

  /// Asks at every one of [addresses] at once. The first of them at which
  /// our pump answers is the link; null if it answers at none.
  Future<PumpLink?> _firstToAnswer(List<String> addresses) {
    final winner = Completer<PumpLink?>();
    var unanswered = addresses.length;
    void giveUpOn(PumpLink link) {
      link.close();
      if (--unanswered == 0 && !winner.isCompleted) winner.complete(null);
    }

    for (final address in addresses) {
      final link = _connect(address);
      link.status().then((status) {
        if (winner.isCompleted) {
          link.close();
          return;
        }
        final ours = store.pumpId;
        if (ours != null && status.deviceId != ours) {
          _otherPump = status.deviceId;
          giveUpOn(link);
          return;
        }
        winner.complete(link);
      }, onError: (Object _) => giveUpOn(link));
    }
    return winner.future;
  }

  Future<void> _remember() async {
    try {
      final address = await _resolve(hostname);
      if (address != null) await store.setLastAddress(address);
    } on Exception {
      // Only a shortcut for next time; the name still works.
    }
  }

  static Future<String?> _lookUp(String host) async {
    try {
      final found = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      );
      return found.isEmpty ? null : found.first.address;
    } on SocketException {
      return null;
    }
  }
}
