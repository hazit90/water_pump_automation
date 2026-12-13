import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

/// Separate Keychain entry per controller. Never export credentials to preferences.
class Enrollment {
  static const channel = MethodChannel('waterpump/enrollment');
  static final _hex = RegExp(r'^[0-9a-f]{64}$');
  String? id;
  Uint8List? _secret;
  bool get enrolled => _secret != null;

  Future<void> load(String? board) async {
    if (board == null || board == id && enrolled) return;
    id = board;
    _secret = null;
    final value = await channel.invokeMethod<String>('load', {'id': board});
    if (value != null && _hex.hasMatch(value)) _secret = decode(value);
  }

  Future<void> save(String board, String value) async {
    if (!_hex.hasMatch(value) ||
        await channel.invokeMethod<bool>('save', {'id': board, 'key': value}) !=
            true) {
      throw StateError('Unable to save enrollment');
    }
    id = board;
    _secret = decode(value);
  }

  /// Removes this phone's key for the pump, from Keychain and from memory.
  Future<void> forget() async {
    final board = id;
    if (board != null &&
        await channel.invokeMethod<bool>('delete', {'id': board}) == false) {
      throw StateError('Unable to remove enrollment');
    }
    id = null;
    _secret = null;
  }

  Uint8List decode(String hex) => Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
  Digest sign(String transport, String nonce, [String? request]) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(nonce) || !enrolled) {
      throw StateError('Invalid challenge');
    }
    final message =
        '$transport:$id:$nonce${request == null ? "" : ":$request"}';
    return Hmac(sha256, _secret!).convert(utf8.encode(message));
  }
}
