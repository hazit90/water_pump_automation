/// How a fill came to an end.
enum FillEnd {
  /// Someone pressed stop.
  user,

  /// The pump's own run limit cut it off.
  limit,

  /// The pump lost power or restarted mid-fill.
  power;

  static FillEnd parse(String? name) => values.asNameMap()[name] ?? user;
}

/// Reads a whole number the pump keeps as an unsigned 32-bit count.
///
/// Anything else is a [FormatException], so a responder that is not the pump
/// (or a newer one that changed its answers) is turned away in one place.
int _count(Object? value, String name) {
  if (value is num && value >= 0 && value <= 0xFFFFFFFF) return value.toInt();
  throw FormatException('unexpected "$name" in the pump\'s answer');
}

/// One finished fill, as recorded by the pump.
class FillSession {
  const FillSession({
    required this.deviceId,
    required this.id,
    required this.startedAt,
    required this.duration,
    required this.end,
    this.seenAt,
  });

  /// Reads a fill from the pump's own JSON; [deviceId] says which pump.
  ///
  /// Throws a [FormatException] when [json] is not shaped like a fill.
  factory FillSession.fromDevice(
    String deviceId,
    Object? json, {
    DateTime? seenAt,
  }) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('a fill in the pump\'s answer is not a map');
    }
    final start = json['start'] == null ? 0 : _count(json['start'], 'start');
    final end = json['end'];
    if (end != null && end is! String) {
      throw const FormatException('unexpected "end" in the pump\'s answer');
    }
    return FillSession(
      deviceId: deviceId,
      id: _count(json['id'], 'id'),
      startedAt: start == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(start * 1000),
      duration: Duration(seconds: _count(json['duration_s'], 'duration_s')),
      end: FillEnd.parse(end as String?),
      seenAt: seenAt,
    );
  }

  /// Reads a fill the app saved earlier with [toJson].
  ///
  /// Throws a [FormatException] when [json] is not one.
  factory FillSession.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('a saved fill is not a map');
    }
    final device = json['device'];
    if (device is! String) {
      throw const FormatException('a saved fill does not say which pump');
    }
    final seen = json['seen'] == null ? 0 : _count(json['seen'], 'seen');
    return FillSession.fromDevice(
      device,
      json,
      seenAt: seen == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(seen * 1000),
    );
  }

  final String deviceId;

  /// The pump's counter for this fill.
  final int id;

  /// Null when the pump was never told the time.
  final DateTime? startedAt;
  final Duration duration;
  final FillEnd end;

  /// When the app first learned of this fill. Only kept for fills with no
  /// [startedAt], so they still have a place in the order.
  final DateTime? seenAt;

  /// Identifies this fill across pumps, and across a pump whose log restarted.
  String get key => '$deviceId:$id:${startedAt?.millisecondsSinceEpoch ?? 0}';

  /// What the history is ordered by: when the fill began, or failing that,
  /// when the app first saw it.
  DateTime? get orderedBy => startedAt ?? seenAt;

  /// This fill, marked as first seen at [time].
  FillSession seen(DateTime time) => FillSession(
    deviceId: deviceId,
    id: id,
    startedAt: startedAt,
    duration: duration,
    end: end,
    seenAt: time,
  );

  Map<String, dynamic> toJson() => {
    'device': deviceId,
    'id': id,
    'start': startedAt == null ? 0 : startedAt!.millisecondsSinceEpoch ~/ 1000,
    'duration_s': duration.inSeconds,
    'end': end.name,
    if (seenAt != null) 'seen': seenAt!.millisecondsSinceEpoch ~/ 1000,
  };
}

/// What the pump says it is doing right now.
class PumpStatus {
  const PumpStatus({
    required this.deviceId,
    required this.firmware,
    required this.running,
    required this.elapsed,
    required this.limit,
    required this.fillId,
    required this.last,
    required this.rssi,
    required this.uptime,
  });

  /// Reads the pump's status answer.
  ///
  /// Throws a [FormatException] when [json] is not one: a different kind of
  /// device, or fields of the wrong type.
  factory PumpStatus.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('the pump\'s answer is not a map');
    }
    if (json['device'] != 'waterpump') {
      throw const FormatException('not a water pump');
    }
    final deviceId = json['id'];
    if (deviceId is! String || deviceId.isEmpty) {
      throw const FormatException('unexpected "id" in the pump\'s answer');
    }
    final running = json['running'];
    if (running is! bool) {
      throw const FormatException('unexpected "running" in the pump\'s answer');
    }
    final firmware = json['fw'];
    final session = json['session'];
    final last = json['last'];
    final rssi = json['rssi'];
    final uptime = json['uptime_s'];
    return PumpStatus(
      deviceId: deviceId,
      firmware: firmware is String ? firmware : '',
      running: running,
      elapsed: Duration(seconds: _count(json['elapsed_s'], 'elapsed_s')),
      limit: Duration(seconds: _count(json['limit_s'], 'limit_s')),
      fillId: running && session != null ? _count(session, 'session') : null,
      last: last == null ? null : FillSession.fromDevice(deviceId, last),
      // Zero or above is what a board with no real reading reports.
      rssi: rssi is num && rssi < 0 ? rssi.toInt() : null,
      uptime: uptime == null
          ? null
          : Duration(seconds: _count(uptime, 'uptime_s')),
    );
  }

  final String deviceId;
  final String firmware;
  final bool running;

  /// How long the current fill has been going.
  final Duration elapsed;

  /// When the pump will stop the current fill by itself.
  final Duration limit;

  /// The pump's counter for the fill that is running, when it says.
  final int? fillId;

  /// The most recent finished fill.
  final FillSession? last;

  /// Wi-Fi signal at the pump, in dBm, when it has a reading.
  final int? rssi;

  /// How long the pump's controller has been up, when it says.
  final Duration? uptime;
}
