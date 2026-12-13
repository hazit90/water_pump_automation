import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'fill_store.dart';
import 'pump_link.dart';

enum HotspotState {
  idle,
  needsPairing,
  joining,
  verifying,
  connected,
  declined,
  failed,
}

/// An encrypted BLE link can supply a controller's credentials.
abstract interface class WifiKeySource {
  Future<String> readWifiKey();
}

/// One temporary Wi-Fi association per outage. iOS can show a consent sheet.
/// Keep the key in Keychain and never return it to Dart on a subsequent join.
class IosHotspot extends ValueNotifier<HotspotState> {
  IosHotspot({
    this.channel = const MethodChannel('waterpump/hotspot'),
    this.retryDelay = const Duration(milliseconds: 400),
  }) : super(HotspotState.idle);

  final MethodChannel channel;
  final Duration retryDelay;
  bool _attempted = false;
  String? step;
  void progress(String? next) {
    step = next;
    if (next != null) value = HotspotState.needsPairing;
    notifyListeners();
  }

  /// Removes the stored Wi-Fi key for a controller this phone no longer
  /// belongs to. The enrollment key is what grants access, so a failure here
  /// must not block the unpair.
  Future<void> forget(String id) async {
    try {
      await channel.invokeMethod<bool>('delete', {'id': id});
    } catch (_) {
      // The enrollment key is already gone; the old Wi-Fi key is unusable
      // without it.
    }
    if (backupId == id) backupId = null;
    backupIssue = null;
    retry();
  }

  Future<void> restore(FillStore store) async {
    if (store.pumpId != null) return;
    try {
      final id = await channel
          .invokeMethod<String>('restore')
          .timeout(const Duration(seconds: 2));
      if (id != null && RegExp(r'^[0-9a-f]{12}$').hasMatch(id)) {
        await store.setPumpId(id);
      }
    } catch (_) {
      // Bluetooth discovery and the private setup card remain available.
    }
  }

  List<String> choices = const [];
  Completer<String>? _selection;

  Future<String> choose(List<String> names) {
    choices = names;
    _selection = Completer<String>();
    notifyListeners();
    return _selection!.future;
  }

  /// The pump whose Bluetooth pairing in iOS Settings is out of date and has
  /// to be forgotten there before this phone can connect again.
  String? get stalePairing {
    final current = step;
    return current != null && current.startsWith('forget:')
        ? current.substring(7)
        : null;
  }

  /// Why the last attempt to connect to a chosen pump failed, in the
  /// system's words. Shown small under the pump list, so that a tap which
  /// leads nowhere at least says why.
  String? lastError;

  void report(Object error) {
    final text = error.toString();
    final message = RegExp(r'Message: ([^,]+)').firstMatch(text)?.group(1);
    final short = (message ?? text).trim();
    lastError = short.length > 140 ? short.substring(0, 140) : short;
    notifyListeners();
  }

  void select(String name) {
    if (!choices.contains(name)) return;
    // A new attempt; it reports again if the old pairing is still there.
    if (stalePairing != null) step = null;
    lastError = null;
    choices = const [];
    _selection!.complete(name);
    _selection = null;
    notifyListeners();
  }

  bool get canRetry =>
      value == HotspotState.declined || value == HotspotState.failed;

  void retry() {
    _attempted = false;
    value = HotspotState.idle;
  }

  String? backupId;
  String? backupIssue;
  Future<void> remember(String id, PumpLink link) async {
    retry();
    backupId = null;
    backupIssue = null;
    lastError = null;
    if (link is! WifiKeySource) return;
    String? key;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(retryDelay);
      try {
        key ??= await (link as WifiKeySource).readWifiKey().timeout(
          const Duration(seconds: 3),
        );
        if (!RegExp(r'^[A-HJ-NP-Z2-9]{16}$').hasMatch(key)) {
          key = null;
          backupIssue = 'Invalid Wi-Fi key';
          continue;
        }
        final saved = await channel
            .invokeMethod<bool>('save', {'id': id, 'key': key})
            .timeout(const Duration(seconds: 2));
        if (saved == true) {
          backupIssue = null;
          backupId = id;
          return;
        }
        backupIssue = 'Wi-Fi for this session only';
      } catch (_) {
        backupIssue = key == null
            ? 'Wi-Fi key read failed'
            : 'Wi-Fi save failed';
      }
    }
    value = HotspotState.needsPairing;
  }

  /// Joins the pump's own Wi-Fi network, which is called [name]. A pump
  /// whose name the app has not learned yet is assumed to use the old
  /// `Pump` + address form.
  Future<PumpLink?> fallback(
    String? id,
    PumpLink Function() open, {
    String? name,
  }) async {
    // Pairing over Bluetooth is under way. An out-of-date Bluetooth pairing
    // is no reason to skip Wi-Fi for a phone that is already enrolled.
    if (step != null && stalePairing == null) return null;
    if (id == null || !RegExp(r'^[0-9a-fA-F]{12}$').hasMatch(id)) {
      value = HotspotState.needsPairing;
      return null;
    }
    Future<PumpLink?> probe() async {
      final link = open();
      try {
        if ((await link.status()).deviceId == id) {
          value = HotspotState.connected;
          _attempted = false;
          return link;
        }
      } catch (_) {
        // Applying a configuration can finish before DHCP and routing.
      }
      link.close();
      return null;
    }

    final existing = await probe();
    if (existing != null || _attempted) return existing;
    _attempted = true;
    value = HotspotState.joining;
    try {
      final result = await channel
          .invokeMethod<String>('join', {'id': id, 'ssid': ?name})
          .timeout(const Duration(seconds: 45));
      switch (result) {
        case 'inactive':
          retry();
          return null;
        case 'declined':
          value = HotspotState.declined;
          return null;
        case 'missing':
          value = HotspotState.needsPairing;
          return null;
        case 'applied':
          value = HotspotState.verifying;
          final timer = Stopwatch()..start();
          for (
            int attempt = 0;
            attempt < 12 && timer.elapsed < const Duration(seconds: 8);
            attempt++
          ) {
            await Future<void>.delayed(retryDelay);
            final verified = await probe();
            if (verified != null) return verified;
          }
      }
    } catch (_) {
      // Keep BLE discovery running and offer an explicit retry.
    }
    value = HotspotState.failed;
    return null;
  }
}
