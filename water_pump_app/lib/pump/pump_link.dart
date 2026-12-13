import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'models.dart';
import 'enrollment.dart';

/// The pump answered a request by declining it: nothing was started or
/// stopped. Different from getting no answer, where the outcome is unknown.
class PumpRefused implements Exception {
  const PumpRefused(this.reason);

  /// The pump's own word for why, e.g. `stale`.
  final String reason;

  @override
  String toString() => 'PumpRefused: $reason';
}

/// A way of talking to one pump. Today that is HTTP over the home network;
/// anything else that can carry these four requests can stand in for it.
///
/// Every request either completes, throws [PumpRefused], or throws some
/// other [Exception] when no usable answer came (out of reach, too slow, or
/// an answer that is not the pump's).
abstract interface class PumpLink {
  /// Where this link reaches the pump, e.g. `waterpump.local`.
  String get address;

  Future<PumpStatus> status();

  /// Asks for a fill to start. [now] gives the pump the time, which it has
  /// no way of knowing itself; [limit] is the longest the fill may run.
  ///
  /// [uptime] is how long the caller believes the pump's controller has been
  /// up at this moment. The pump compares it with its own count and throws
  /// the request away ([PumpRefused]) if they are far apart, which is what
  /// happens when the request is delivered late or the pump has restarted
  /// since the caller last heard from it.
  ///
  /// The answer says whether the pump is running; it may have declined
  /// without an error, for instance just after it was switched off.
  Future<PumpStatus> start({
    required DateTime now,
    required Duration limit,
    Duration? uptime,
  });

  /// Asks the pump to stop. With [fillId], only that fill is stopped: if a
  /// different one is running by the time the request arrives it is left
  /// alone.
  Future<PumpStatus> stop({int? fillId});

  /// Finished fills newer than [id], oldest first.
  Future<List<FillSession>> sessionsAfter(int id, {required String deviceId});

  /// Asks the pump controller to forget this phone's key, ending the pairing
  /// on both sides. Throws [PumpRefused] if it declines and some other
  /// [Exception] when it cannot be reached.
  Future<void> unpair();

  void close();
}

class HttpPumpLink implements PumpLink {
  final Enrollment? enrollment;
  HttpPumpLink(this.address, {http.Client? client, this.enrollment})
    : _client = client ?? IOClient(HttpClient()..connectionTimeout = _timeout);

  /// How long any one request may take, connecting included.
  static const _timeout = Duration(seconds: 3);

  @override
  final String address;
  final http.Client _client;

  @override
  Future<PumpStatus> status() async =>
      PumpStatus.fromJson(await _send('GET', '/status'));

  @override
  Future<PumpStatus> start({
    required DateTime now,
    required Duration limit,
    Duration? uptime,
  }) async => PumpStatus.fromJson(
    await _send('POST', '/start', {
      't': '${now.millisecondsSinceEpoch ~/ 1000}',
      'limit_s': '${limit.inSeconds}',
      if (uptime != null) 'up': '${uptime.inSeconds}',
    }),
  );

  @override
  Future<PumpStatus> stop({int? fillId}) async => PumpStatus.fromJson(
    await _send('POST', '/stop', {if (fillId != null) 'session': '$fillId'}),
  );

  @override
  Future<List<FillSession>> sessionsAfter(
    int id, {
    required String deviceId,
  }) async {
    final json = await _send('GET', '/sessions', {'after': '$id'});
    final sessions = json['sessions'];
    if (sessions is! List) {
      throw const FormatException('the pump\'s answer has no list of fills');
    }
    return [
      for (final entry in sessions) FillSession.fromDevice(deviceId, entry),
    ];
  }

  @override
  Future<void> unpair() async {
    final json = await _send('POST', '/unpair');
    if (json['ok'] != true) throw const PumpRefused('locked');
  }

  @override
  void close() => _client.close();

  Future<Map<String, dynamic>> _send(
    String method,
    String path, [
    Map<String, String>? query,
  ]) async {
    final uri = Uri.http(
      address,
      path,
      query == null || query.isEmpty ? null : query,
    );
    final keys = enrollment;
    if (keys != null && !keys.enrolled) throw const PumpRefused('locked');
    // When time is up the request is torn down, not merely given up on, so
    // that as little as possible is left on its way to the pump.
    final timeUp = Completer<void>();
    final timer = Timer(_timeout, timeUp.complete);
    final http.Response response;
    try {
      final headers = {'X-Pump': 'direct'};
      if (keys != null) {
        final challenge = await _exchange(
          http.AbortableRequest(
              'GET',
              Uri.http(address, '/challenge'),
              abortTrigger: timeUp.future,
            )
            ..followRedirects = false
            ..headers.addAll(headers),
        ).timeout(_timeout);
        if (challenge.statusCode != 200) throw const PumpRefused('locked');
        final nonce = (jsonDecode(challenge.body) as Map)['nonce'] as String;
        headers['X-Proof'] = keys
            .sign('http', nonce, uri.hasQuery ? '$path?${uri.query}' : path)
            .toString();
      }
      response = await _exchange(
        http.AbortableRequest(method, uri, abortTrigger: timeUp.future)
          ..followRedirects = false
          ..headers.addAll(headers),
      ).timeout(_timeout);
    } finally {
      timer.cancel();
    }
    if (response.statusCode == HttpStatus.conflict) {
      throw PumpRefused(_reason(response.body));
    }
    if (response.statusCode != HttpStatus.ok) {
      throw http.ClientException('HTTP ${response.statusCode}', uri);
    }
    final json = jsonDecode(response.body);
    if (json is! Map<String, dynamic>) {
      throw const FormatException('the pump\'s answer is not a map');
    }
    return json;
  }

  Future<http.Response> _exchange(http.BaseRequest request) async =>
      http.Response.fromStream(await _client.send(request));

  /// The `msg` of the pump's error answer, or a stand-in if it has none.
  static String _reason(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, dynamic> && json['msg'] is String) {
        return json['msg'] as String;
      }
    } on FormatException {
      // No readable reason given.
    }
    return 'refused';
  }
}
