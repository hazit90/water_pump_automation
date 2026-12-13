import 'dart:io';

import 'package:water_pump_app/pump/models.dart';
import 'package:water_pump_app/pump/pump_link.dart';

/// An in-memory pump that behaves like the firmware, for tests.
///
/// It keeps time by [clock], so a test moves the pump's uptime along by
/// moving its own clock. How long a fill has run is not derived from that;
/// tests set [elapsed] to whatever they want the pump to report.
class FakePump implements PumpLink {
  FakePump({
    this.deviceId = 'pump-a',
    this.address = 'fake',
    DateTime Function()? clock,
  }) : _clock = clock ?? _fixedTime {
    _bootedAt = _clock().subtract(const Duration(minutes: 15));
  }

  static DateTime _fixedTime() => DateTime(2026, 12, 13, 18);

  /// The pump does not start this soon after it went off, or after it booted.
  static const minOffTime = Duration(seconds: 2);

  /// A start whose idea of the uptime is further off than this is refused.
  static const staleAfter = Duration(seconds: 5);

  final String deviceId;

  @override
  final String address;
  final DateTime Function() _clock;
  late DateTime _bootedAt;
  DateTime? _offAt;

  /// Set false to make every request fail before it arrives, as if the pump
  /// were out of reach.
  bool reachable = true;

  /// How many of the next start and stop requests are carried out without
  /// their answer getting back.
  int loseReplies = 0;

  /// Thrown, once, by the next request in place of anything else.
  Object? failNextWith;

  bool running = false;
  Duration elapsed = Duration.zero;
  Duration limit = const Duration(minutes: 30);
  DateTime? startedAt;
  int nextId = 1;

  /// The number of the fill that is running.
  int? runId;
  bool closed = false;
  final sessions = <FillSession>[];

  /// Every request made, in order, e.g. `start up=900`, `stop session=3`.
  final requests = <String>[];

  /// True once the controller has been asked to forget this phone.
  bool unpaired = false;

  /// How long the pump's controller has been up.
  Duration get uptime => _clock().difference(_bootedAt);

  /// Ends the current fill the way the firmware would.
  void finish(FillEnd end) {
    running = false;
    _offAt = _clock();
    sessions.add(
      FillSession(
        deviceId: deviceId,
        id: runId ?? nextId++,
        startedAt: startedAt,
        duration: end == FillEnd.limit ? limit : elapsed,
        end: end,
      ),
    );
    runId = null;
    elapsed = Duration.zero;
  }

  /// Cuts the power and brings it back: a running fill is closed as lost
  /// to a power cut and the uptime starts again from nothing.
  void reboot() {
    if (running) finish(FillEnd.power);
    _bootedAt = _clock();
    _offAt = null;
  }

  /// Adds a finished fill to the pump's log. With [untimed], one the pump
  /// was never told the time for.
  void addPast(
    Duration duration, {
    FillEnd end = FillEnd.user,
    DateTime? at,
    bool untimed = false,
  }) {
    final id = nextId++;
    sessions.add(
      FillSession(
        deviceId: deviceId,
        id: id,
        startedAt: untimed ? null : at ?? DateTime(2026, 12, id + 1),
        duration: duration,
        end: end,
      ),
    );
  }

  /// What every request goes through on its way in.
  void _arrive(String request) {
    requests.add(request);
    final failure = failNextWith;
    if (failure != null) {
      failNextWith = null;
      throw failure;
    }
    if (!reachable) throw const SocketException('pump out of reach');
  }

  PumpStatus _answer({bool toCommand = false}) {
    if (toCommand && loseReplies > 0) {
      loseReplies--;
      throw const SocketException('answer lost on the way back');
    }
    return PumpStatus(
      deviceId: deviceId,
      firmware: 'pump/2',
      running: running,
      elapsed: elapsed,
      limit: limit,
      fillId: running ? runId : null,
      last: sessions.isEmpty ? null : sessions.last,
      rssi: -60,
      uptime: uptime,
    );
  }

  @override
  Future<PumpStatus> status() async {
    _arrive('status');
    return _answer();
  }

  @override
  Future<PumpStatus> start({
    required DateTime now,
    required Duration limit,
    Duration? uptime,
  }) async {
    _arrive('start${uptime == null ? '' : ' up=${uptime.inSeconds}'}');
    if (uptime != null &&
        (this.uptime.inSeconds - uptime.inSeconds).abs() >
            staleAfter.inSeconds) {
      throw const PumpRefused('stale');
    }
    final offAt = _offAt;
    final rested = offAt == null || _clock().difference(offAt) >= minOffTime;
    if (!running && rested && this.uptime >= minOffTime) {
      running = true;
      runId = nextId++;
      elapsed = Duration.zero;
      startedAt = now;
      this.limit = limit;
    }
    return _answer(toCommand: true);
  }

  @override
  Future<PumpStatus> stop({int? fillId}) async {
    _arrive('stop${fillId == null ? '' : ' session=$fillId'}');
    if (running && (fillId == null || fillId == runId)) finish(FillEnd.user);
    return _answer(toCommand: true);
  }

  @override
  Future<List<FillSession>> sessionsAfter(
    int id, {
    required String deviceId,
  }) async {
    _arrive('sessions after=$id');
    return sessions.where((session) => session.id > id).toList();
  }

  @override
  Future<void> unpair() async {
    _arrive('unpair');
    unpaired = true;
  }

  @override
  void close() => closed = true;
}
