import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// What the app remembers between launches: which pump it belongs to, every
/// fill it has seen, the fill it is watching, where it last found the pump,
/// and the chosen safety limit.
///
/// Everything is held in memory and written through to the device's
/// preferences. If those cannot be read or written the app still works; it
/// just starts from nothing next time.
class FillStore {
  FillStore._(this._prefs, this._namespace);

  static const _sessionsKey = 'sessions';
  static const _addressKey = 'last_address';
  static const _limitKey = 'safety_limit_s';
  static const _pumpKey = 'pump_id';
  static const _nameKey = 'pump_name';
  static const _watchedKey = 'watched_fill';
  static const _wifiAskedKey = 'wifi_asked';
  static const _maxSessions = 500;

  /// The choices offered for the safety limit.
  static const safetyLimits = [
    Duration(minutes: 15),
    Duration(minutes: 30),
    Duration(minutes: 45),
    Duration(minutes: 60),
    Duration(minutes: 90),
    Duration(minutes: 120),
  ];
  static const defaultSafetyLimit = Duration(minutes: 30);

  final SharedPreferences? _prefs;
  final String _namespace;
  final List<FillSession> _sessions = [];
  String? _lastAddress;
  String? _pumpId;
  String? _pumpName;
  String? _watchedFill;
  String? _wifiAsked;
  Duration _safetyLimit = defaultSafetyLimit;

  /// Opens the store. Never fails: saved data that cannot be read is left
  /// out, down to the single entry.
  ///
  /// [namespace] is put in front of every key, which gives a development
  /// build pointed at a simulator a store of its own.
  static Future<FillStore> open({String namespace = ''}) async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      // Nothing can be loaded or saved; run on memory alone.
    }
    return FillStore._(prefs, namespace).._load();
  }

  /// Every fill seen so far from any pump, newest first.
  List<FillSession> get sessions => List.unmodifiable(_sessions);

  /// The fills seen from the pump called [pumpId], newest first.
  List<FillSession> sessionsOf(String? pumpId) => [
    for (final session in _sessions)
      if (session.deviceId == pumpId) session,
  ];

  /// The pump this app belongs to: the first one it accepted. Null until
  /// then.
  String? get pumpId => _pumpId;

  /// What the pump this app belongs to calls itself over Bluetooth, which is
  /// also the name of its own Wi-Fi network. Null until the app has
  /// connected to that pump over Bluetooth.
  String? get pumpName {
    final id = _pumpId;
    final saved = _pumpName;
    if (id == null || saved == null || !saved.startsWith('$id ')) return null;
    return saved.substring(id.length + 1);
  }

  /// The fill last seen running, as `<pump id>:<fill number>`, until the app
  /// has seen how it ended.
  String? get watchedFill => _watchedFill;

  /// The address the pump last answered at.
  String? get lastAddress => _lastAddress;

  /// The pump whose owner has already been asked whether it should join the
  /// home Wi-Fi. The question is put once per pump, not every launch.
  String? get wifiAsked => _wifiAsked;

  /// The longest the user lets a fill run before the pump stops itself.
  Duration get safetyLimit => _safetyLimit;

  bool contains(FillSession session) =>
      _sessions.any((known) => known.key == session.key);

  /// Adds the fills not yet known. Those the pump has no start time for are
  /// marked as first seen [now], so they are listed as the newest.
  Future<void> addSessions(
    Iterable<FillSession> incoming, {
    required DateTime now,
  }) async {
    final fresh = <String, FillSession>{
      for (final session in incoming)
        if (!contains(session))
          session.key: session.startedAt == null ? session.seen(now) : session,
    };
    if (fresh.isEmpty) return;
    _sessions
      ..addAll(fresh.values)
      ..sort(_newestFirst);
    if (_sessions.length > _maxSessions) {
      _sessions.removeRange(_maxSessions, _sessions.length);
    }
    await _save(
      _sessionsKey,
      jsonEncode([for (final session in _sessions) session.toJson()]),
    );
  }

  Future<void> setPumpId(String? id) {
    _pumpId = id;
    return _save(_pumpKey, id);
  }

  /// Remembers the name the pump with this [id] goes by. Kept with the id,
  /// so the name of one pump is never taken for another's.
  Future<void> setPumpName(String id, String name) {
    _pumpName = '$id $name';
    return _save(_nameKey, _pumpName);
  }

  Future<void> setWatchedFill(String? fill) {
    _watchedFill = fill;
    return _save(_watchedKey, fill);
  }

  Future<void> setLastAddress(String? address) {
    _lastAddress = address;
    return _save(_addressKey, address);
  }

  Future<void> setWifiAsked(String? pumpId) {
    _wifiAsked = pumpId;
    return _save(_wifiAskedKey, pumpId);
  }

  Future<void> setSafetyLimit(Duration limit) {
    _safetyLimit = limit;
    return _save(_limitKey, limit.inSeconds);
  }

  void _load() {
    _lastAddress = _read<String>(_addressKey);
    _pumpId = _read<String>(_pumpKey);
    _pumpName = _read<String>(_nameKey);
    _watchedFill = _read<String>(_watchedKey);
    _wifiAsked = _read<String>(_wifiAskedKey);
    // Only a limit the app offers is taken back, so that what the screen
    // says is always what the pump will be asked for.
    final seconds = _read<int>(_limitKey);
    if (seconds != null && safetyLimits.contains(Duration(seconds: seconds))) {
      _safetyLimit = Duration(seconds: seconds);
    }
    _sessions
      ..addAll(_readSessions())
      ..sort(_newestFirst);
  }

  List<FillSession> _readSessions() {
    final saved = _read<String>(_sessionsKey);
    if (saved == null) return const [];
    final Object? entries;
    try {
      entries = jsonDecode(saved);
    } on FormatException {
      return const [];
    }
    if (entries is! List) return const [];
    final sessions = <FillSession>[];
    for (final entry in entries) {
      try {
        sessions.add(FillSession.fromJson(entry));
      } on FormatException {
        // One entry that cannot be read does not cost the others.
      }
    }
    return sessions;
  }

  /// The saved value under [key], or null if there is none of that type.
  T? _read<T>(String key) {
    try {
      final value = _prefs?.get('$_namespace$key');
      return value is T ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// Writes [value] under [key], or removes the key when it is null. What
  /// is in memory holds for this run even if the write fails.
  Future<void> _save(String key, Object? value) async {
    final prefs = _prefs;
    if (prefs == null) return;
    final name = '$_namespace$key';
    try {
      switch (value) {
        case final String text:
          await prefs.setString(name, text);
        case final int number:
          await prefs.setInt(name, number);
        default:
          await prefs.remove(name);
      }
    } catch (_) {
      // Not saved this time.
    }
  }

  // The pump's counter breaks ties; fills with no time at all sort as oldest.
  static int _newestFirst(FillSession a, FillSession b) {
    final byTime = (b.orderedBy?.millisecondsSinceEpoch ?? 0).compareTo(
      a.orderedBy?.millisecondsSinceEpoch ?? 0,
    );
    return byTime != 0 ? byTime : b.id.compareTo(a.id);
  }
}
