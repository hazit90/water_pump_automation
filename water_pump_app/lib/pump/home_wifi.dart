import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Putting the pump controller on the home Wi-Fi network.
///
/// The controller always has Bluetooth and its own small network. On the
/// home network as well, it can be reached from anywhere the home Wi-Fi
/// reaches. The phone hands over the network's name and password once, over
/// the encrypted Bluetooth link.

/// A network name is up to 32 bytes that need not be text, so it is carried
/// as bytes and only turned into text to be shown.
String wifiName(List<int> ssid) => utf8.decode(ssid, allowMalformed: true);

Uint8List _bytes(Object? hex, String field) {
  if (hex is! String ||
      hex.length.isOdd ||
      hex.length > 64 ||
      !RegExp(r'^[0-9a-f]*$').hasMatch(hex)) {
    throw FormatException('unexpected "$field" in the pump\'s answer');
  }
  return Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

/// A Wi-Fi network the pump controller can hear from where it sits.
class WifiNetwork {
  const WifiNetwork({
    required this.ssid,
    required this.rssi,
    this.open = false,
  });

  /// Reads one entry of the controller's list: `[name as hex, dBm, open]`.
  factory WifiNetwork.fromDevice(Object? json) {
    if (json is! List || json.length != 3) {
      throw const FormatException('unexpected network in the pump\'s answer');
    }
    final ssid = _bytes(json[0], 'network');
    final rssi = json[1];
    if (ssid.isEmpty || rssi is! num) {
      throw const FormatException('unexpected network in the pump\'s answer');
    }
    return WifiNetwork(ssid: ssid, rssi: rssi.toInt(), open: json[2] == 1);
  }

  final Uint8List ssid;

  /// Signal strength at the controller, in dBm.
  final int rssi;

  /// True for a network that takes no password.
  final bool open;

  String get name => wifiName(ssid);

  /// Signal strength in three steps, 1 (weak) to 3 (strong).
  int get bars => rssi >= -62
      ? 3
      : rssi >= -74
      ? 2
      : 1;

  bool isNamed(List<int> other) => listEquals(ssid, other);
}

/// Where the pump controller stands with the home network.
class PumpWifi {
  const PumpWifi({
    required this.state,
    required this.ssid,
    this.address,
    this.rssi,
    this.failure = 0,
  });

  factory PumpWifi.fromJson(Map<String, dynamic> json) {
    final state = json['wifi'];
    final address = json['ip'];
    final rssi = json['rssi'];
    final failure = json['fail'];
    if (state is! String) {
      throw const FormatException('unexpected "wifi" in the pump\'s answer');
    }
    return PumpWifi(
      state: state,
      ssid: _bytes(json['ssid'], 'ssid'),
      address: address is String && address.isNotEmpty ? address : null,
      rssi: rssi is num && rssi < 0 ? rssi.toInt() : null,
      failure: failure is int ? failure : 0,
    );
  }

  /// `idle` (no network set up), `joining` or `online`.
  final String state;

  /// The network the controller belongs to or is trying to join. Empty when
  /// none is set up.
  final Uint8List ssid;

  /// The controller's address on that network, while it is on it.
  final String? address;
  final int? rssi;

  /// Why the last attempt to join a new network came to nothing: the Wi-Fi
  /// driver's reason, or 0 if it has not failed. See [WifiJoin.from].
  final int failure;

  /// Whether a home network is set up, reachable right now or not.
  bool get configured => ssid.isNotEmpty;
  bool get online => state == 'online' && address != null;
  String get name => wifiName(ssid);
}

/// How an attempt to put the controller on a network ended.
enum WifiJoin {
  joined,

  /// The network turned the controller away: almost always the password.
  wrongPassword,

  /// The controller could not find the network: out of reach, or one that
  /// only exists on 5 GHz, which the controller's radio does not have.
  notFound,

  /// It did not work, and the controller cannot say more.
  failed,

  /// The Bluetooth link to the controller went away before the answer came.
  lostContact;

  /// What the Wi-Fi driver's reason for a failed attempt means.
  static WifiJoin from(int reason) => switch (reason) {
    // A wrong password shows as a handshake that never completes, or as the
    // access point refusing the controller outright.
    14 || 15 || 202 || 204 => wrongPassword,
    201 || 210 || 211 || 212 => notFound,
    _ => failed,
  };
}

/// A link that can change the controller's home network. Only the encrypted
/// Bluetooth link does: a Wi-Fi password is not sent over Wi-Fi.
abstract interface class WifiSetupLink {
  Future<PumpWifi> wifi();

  /// The networks the controller can hear, strongest first. Takes a few
  /// seconds: the controller listens on every channel.
  Future<List<WifiNetwork>> networks();

  /// Asks the controller to join a network. It answers at once; [wifi] then
  /// tells how the attempt is going.
  Future<PumpWifi> joinWifi(List<int> ssid, String password);

  /// Takes the controller off the home network and makes it forget it.
  Future<PumpWifi> forgetWifi();
}

/// The name of the Wi-Fi network this device is on, or null when the system
/// will not say. Apple's systems only tell an app that may use the location,
/// so the first call can bring up that question; a "no" just means the
/// person picks the network from a list instead.
typedef WifiNameLookup = Future<List<int>?> Function();

const _wifiChannel = MethodChannel('waterpump/wifi');

Future<List<int>?> currentWifiName() async {
  try {
    final name = await _wifiChannel.invokeMethod<String>('current');
    return name == null || name.isEmpty ? null : utf8.encode(name);
  } catch (_) {
    // Not offered on this platform, or not allowed.
    return null;
  }
}
