import 'dart:async';

import 'package:flutter/foundation.dart';

import 'enrollment.dart';
import 'fill_stats.dart';
import 'fill_store.dart';
import 'home_wifi.dart';
import 'models.dart';
import 'pump_finder.dart';
import 'pump_link.dart';

enum PumpPhase {
  /// The pump has not answered yet, or has stopped answering.
  searching,

  /// Connected, pump off.
  ready,

  /// The pump is running, as far as the app knows.
  filling,
}

/// A press on Stop that the pump has not confirmed yet.
class _StopWish {
  _StopWish(this.fillId);

  /// The fill to stop, when the pump said which one was running.
  final int? fillId;

  /// Whether an attempt to pass it on has failed.
  bool failing = false;
}

/// Everything the screen needs to know about the pump, kept up to date.
///
/// Finds the pump, asks it once a second what it is doing, passes on start
/// and stop, and copies finished fills into the [store].
///
/// A request that gets no answer may still have reached the pump, so the
/// controller never takes silence for "no":
///
///  * after a start with no answer it keeps [checking] until the pump shows
///    itself running, or until the request can no longer arrive;
///  * a stop is remembered and sent again every round until the pump
///    confirms it ([stopping], [stopFailing]).
class PumpController extends ChangeNotifier {
  PumpController({
    required this.store,
    required this.finder,
    this.enrollment,
    DateTime Function()? clock,
    this.settleAfterStart = const Duration(milliseconds: 600),
    this.settleAfterStop = const Duration(milliseconds: 2500),
    this.wifiJoinPoll = const Duration(milliseconds: 600),
    this.wifiJoinTimeout = const Duration(seconds: 25),
  }) : _clock = clock ?? DateTime.now;

  static const _pollInterval = Duration(seconds: 1);
  static const _searchInterval = Duration(seconds: 2);
  static const _missesBeforeLost = 3;

  /// How long after it was sent a start request can still take effect. The
  /// pump throws away one that reaches it more than about five seconds late.
  static const _startWindow = Duration(seconds: 7);
  static const _problemLifetime = Duration(seconds: 8);
  static const _userStopAnnounced = Duration(seconds: 60);
  static const _searchingLongAfter = Duration(seconds: 15);
  static const _networksFreshFor = Duration(seconds: 30);

  static const _notReady = "The pump isn't ready yet. Try again in a moment.";
  static const _didNotStart = "The pump didn't start. Try again.";

  final FillStore store;
  final PumpFinder finder;

  /// The key this phone keeps for the pump, when there is one. Used to end
  /// the pairing on both sides.
  final Enrollment? enrollment;

  /// How long the button stays dead after the pump is seen to start, so
  /// that the second press of a double click cannot stop it again.
  final Duration settleAfterStart;

  /// The same after it is seen to stop. Longer than the pump's own minimum
  /// off time, so a start pressed afterwards is not turned down.
  final Duration settleAfterStop;

  /// How often the controller is asked how joining a Wi-Fi network is
  /// going, and how long to keep asking. The controller itself gives up on a
  /// network after about fifteen seconds.
  final Duration wifiJoinPoll;
  final Duration wifiJoinTimeout;
  final DateTime Function() _clock;

  PumpLink? _link;
  PumpStatus? _status;
  DateTime? _statusAt;
  var _phase = PumpPhase.searching;
  DateTime? _searchingSince;
  String? _otherPump;
  var _contactLost = false;
  var _misses = 0;

  var _sending = false;
  var _polling = false;
  var _commands = 0;
  var _settling = false;
  Timer? _settleTimer;

  // The start whose outcome is not known yet: when it was sent, the limit
  // it asked for, and the newest finished fill at that moment.
  DateTime? _startSentAt;
  Duration? _startLimit;
  String? _startLastKey;
  var _startUnconfirmed = false;

  _StopWish? _stopWish;

  FillSession? _justFinished;
  Timer? _announceTimer;
  String? _problem;
  Timer? _problemTimer;

  var _syncing = false;
  String? _lastSyncKey;
  Timer? _watchTimer;
  var _watching = false;
  var _disposed = false;
  var _offline = false;
  var _forgetting = false;
  var _watchGen = 0;

  PumpWifi? _wifi;
  // The link the Wi-Fi state was last asked over, so each new link asks once.
  PumpLink? _wifiAsked;
  var _wifiBusy = false;
  // The latest look around for networks: the answer or the wait for it,
  // when it was asked for, and over which link.
  Future<List<WifiNetwork>>? _networks;
  DateTime? _networksAt;
  PumpLink? _networksLink;

  PumpPhase get phase => _phase;

  /// True while a fill is believed to be running but the pump has gone
  /// quiet. The pump's own limit still applies.
  bool get contactLost => _contactLost;
  bool get usingBle => _link?.address.startsWith('ble://') ?? false;

  /// True after the user disconnected, until they ask to connect again.
  bool get offline => _offline;

  /// True while there is a connection to the pump.
  bool get connected => _link != null;

  /// Whether this phone holds a key for the pump.
  bool get paired => (enrollment?.enrolled ?? false) || store.pumpId != null;

  /// True while the pump is being asked to forget this phone.
  bool get forgetting => _forgetting;

  Future<void> retryWifi() async {
    finder.hotspot?.retry();
    await pollOnce();
  }

  /// True while the pump is reached over the home network: neither over
  /// Bluetooth nor on the pump's own network.
  bool get usingHomeWifi {
    final address = _link?.address;
    return address != null &&
        !usingBle &&
        address != PumpFinder.directHost &&
        finder.fixedAddress == null;
  }

  /// Where the pump controller stands with the home Wi-Fi, as it last said
  /// over Bluetooth. Null until then, and for a controller too old to say.
  PumpWifi? get wifi => _wifi;

  /// Whether the home Wi-Fi can be set up right now. It takes the Bluetooth
  /// link, and it waits for a fill to end: the controller's one radio is
  /// kept free for Stop.
  bool get canSetUpWifi =>
      !_offline &&
      _link is WifiSetupLink &&
      _wifi != null &&
      _phase == PumpPhase.ready;

  /// Whether to ask, without being asked, if the pump should join the home
  /// Wi-Fi. That is done once for a pump, the first time this phone is
  /// connected to it while it has no network.
  bool get wifiOffer =>
      canSetUpWifi &&
      !busy &&
      !_wifiBusy &&
      !_wifi!.configured &&
      store.pumpId != null &&
      store.wifiAsked != store.pumpId;

  /// Remembers that the question in [wifiOffer] has been put, whatever the
  /// answer was.
  Future<void> wifiAnswered() async {
    if (store.pumpId == null || store.wifiAsked == store.pumpId) return;
    await store.setWifiAsked(store.pumpId);
    _notify();
  }

  /// The networks the pump controller can hear, strongest first. Fails when
  /// the controller cannot be asked.
  ///
  /// Looking takes the controller about five seconds, so an answer is kept
  /// for a short while and handed out again: whoever asks ahead of time
  /// spares the person the wait. With [fresh] the controller looks anew.
  Future<List<WifiNetwork>> wifiNetworks({bool fresh = false}) {
    final link = _link;
    if (link is! WifiSetupLink) {
      return Future.error(const PumpRefused('no bluetooth'));
    }
    final known = _networks;
    final at = _networksAt;
    if (!fresh &&
        known != null &&
        at != null &&
        _networksLink == link &&
        _clock().difference(at) < _networksFreshFor) {
      return known;
    }
    final looking = (link as WifiSetupLink).networks();
    _networks = looking;
    _networksAt = _clock();
    _networksLink = link;
    // A look that failed is not an answer worth keeping.
    looking.then<void>(
      (_) {},
      onError: (Object _) {
        if (_networks == looking) _networks = null;
      },
    );
    return looking;
  }

  /// Puts the pump controller on the network called [ssid] and waits to see
  /// whether that worked. A network that does not work costs nothing: the
  /// controller goes back to the one it had.
  Future<WifiJoin> joinWifi(List<int> ssid, String password) async {
    if (_wifiBusy) return WifiJoin.failed;
    _wifiBusy = true;
    finder.holdToBluetooth = true;
    try {
      var outcome = await _joinWifiOnce(ssid, password);
      // A wrong password stays wrong. The rest can be a bad moment on the
      // air, worth a second go before the person is bothered with it.
      if (outcome == WifiJoin.failed || outcome == WifiJoin.notFound) {
        outcome = await _joinWifiOnce(ssid, password);
      }
      if (outcome == WifiJoin.joined) await wifiAnswered();
      return outcome;
    } finally {
      _wifiBusy = false;
      finder.holdToBluetooth = false;
    }
  }

  Future<WifiJoin> _joinWifiOnce(List<int> ssid, String password) async {
    final link = _link;
    if (link is! WifiSetupLink) return WifiJoin.lostContact;
    try {
      _takeWifi(await (link as WifiSetupLink).joinWifi(ssid, password));
    } on PumpRefused {
      return WifiJoin.failed;
    } catch (_) {
      return WifiJoin.lostContact;
    }
    final clock = Stopwatch()..start();
    while (clock.elapsed < wifiJoinTimeout && !_disposed && !_offline) {
      await Future<void>.delayed(wifiJoinPoll);
      // Joining keeps the controller's radio busy, and the Bluetooth link
      // can drop for a moment. Whichever link is up by now is asked.
      final current = _link;
      if (current is! WifiSetupLink) continue;
      try {
        final wifi = await (current as WifiSetupLink).wifi();
        if (_link == current) _takeWifi(wifi);
        if (wifi.failure != 0) return WifiJoin.from(wifi.failure);
        if (wifi.online && listEquals(wifi.ssid, ssid)) return WifiJoin.joined;
      } catch (_) {
        // Asked again in a moment.
      }
    }
    return WifiJoin.lostContact;
  }

  /// Takes the pump controller off the home network. False if it could not
  /// be told.
  Future<bool> forgetWifi() async {
    final link = _link;
    if (link is! WifiSetupLink) return false;
    try {
      _takeWifi(await (link as WifiSetupLink).forgetWifi());
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Asks a newly connected controller about its home network, once per
  /// link. An older controller has no such request and is left alone.
  Future<void> _learnWifi(PumpLink link) async {
    if (link is! WifiSetupLink || _wifiAsked == link || _wifiBusy) return;
    _wifiAsked = link;
    try {
      final wifi = await (link as WifiSetupLink).wifi();
      if (!_disposed && _link == link) _takeWifi(wifi);
    } on PumpRefused {
      if (_link == link) _wifi = null;
    } catch (_) {
      // No answer this time; the next round asks again.
      if (_wifiAsked == link) _wifiAsked = null;
    }
  }

  void _takeWifi(PumpWifi wifi) {
    _wifi = wifi;
    // Where the pump is on the home network is where to look for it once
    // Bluetooth is out of reach.
    if (wifi.online) {
      if (store.lastAddress != wifi.address) {
        unawaited(store.setLastAddress(wifi.address));
      }
    } else if (!wifi.configured && store.lastAddress != null) {
      unawaited(store.setLastAddress(null));
    }
    _notify();
  }

  /// True while a request is on its way to the pump, or a start is being
  /// checked.
  bool get busy => _sending || starting;

  /// True from a press on Start until the pump has said whether it is
  /// running, or contact is lost.
  bool get starting => _startSentAt != null && !_startUnconfirmed;

  /// True while a start got no answer and the pump is being asked whether
  /// it is running.
  bool get checking => starting && !_sending;

  /// True while searching for the pump after a start whose outcome never
  /// became known. Cleared when the pump is found again.
  bool get startUnconfirmed => _startUnconfirmed;

  /// True from a press on Stop until the pump confirms that fill has ended.
  bool get stopping => _stopWish != null;

  /// True once an attempt to deliver the stop has failed. It is still
  /// being retried.
  bool get stopFailing => _stopWish?.failing ?? false;

  /// True while searching if a pump controller answered that is not the
  /// one this app belongs to. See [useOtherPump].
  bool get otherPumpFound => _link == null && _otherPump != null;

  /// True once the search for the pump has gone on for a while.
  bool get searchingLong {
    final since = _searchingSince;
    return _phase == PumpPhase.searching &&
        since != null &&
        _clock().difference(since) >= _searchingLongAfter;
  }

  /// Whether a press on the button would be acted on right now.
  bool get canCommand =>
      _link != null &&
      _phase != PumpPhase.searching &&
      !_contactLost &&
      !_sending &&
      _startSentAt == null &&
      _stopWish == null &&
      !_settling;

  /// How long the current fill has run, estimated between updates.
  Duration get elapsed {
    final status = _status;
    final at = _statusAt;
    if (_phase != PumpPhase.filling || status == null || at == null) {
      return Duration.zero;
    }
    final since = _clock().difference(at);
    final estimate =
        status.elapsed + (since.isNegative ? Duration.zero : since);
    return estimate > status.limit ? status.limit : estimate;
  }

  /// When the pump stops the current fill by itself, or the limit the next
  /// fill will be given.
  Duration get limit => _phase == PumpPhase.filling
      ? _status?.limit ?? store.safetyLimit
      : _startLimit ?? store.safetyLimit;

  /// How long until the pump stops the current fill by itself, by the same
  /// estimate as [elapsed].
  Duration get remaining => limit - elapsed;

  /// The fills of the pump this app belongs to, newest first.
  List<FillSession> get history => store.sessionsOf(store.pumpId);

  /// How long a fill usually takes, once there is enough history.
  Duration? get typical => typicalFill(history);

  /// The fill whose end is being announced: one that ended while the app
  /// was following it, even if the app was closed or out of contact at the
  /// time. A fill the user stopped is announced for a minute; one cut off
  /// by the limit or a power loss until the next fill starts.
  FillSession? get justFinished => _justFinished;

  /// Why the last press on Start came to nothing. Goes away by itself.
  String? get problem => _problem;

  /// Starts looking for the pump and keeps watching it until disposed.
  void begin() {
    if (_watching || _disposed) return;
    _watching = true;
    _startWatch();
  }

  /// Drops the connection and stops looking until [connect] is called. The
  /// pump keeps running on its own safety limit.
  Future<void> disconnect() async {
    _offline = true;
    _watchGen++;
    _watchTimer?.cancel();
    _watchTimer = null;
    _link?.close();
    _link = null;
    _commands++;
    _sending = false;
    _stopWish = null;
    _forgetStart();
    _clearProblem();
    if (_phase == PumpPhase.filling && elapsed < limit) {
      // It was running when we left it; the pump stops it by itself.
      _contactLost = true;
    } else {
      _contactLost = false;
      _setPhase(PumpPhase.searching);
    }
    _notify();
  }

  /// Looks for the pump again after [disconnect] or [unpair].
  void connect() {
    if (_disposed || _forgetting || !_offline) return;
    _offline = false;
    _misses = 0;
    _contactLost = false;
    _clearProblem();
    _setPhase(PumpPhase.searching);
    // The wait while disconnected does not count as time spent searching.
    _searchingSince = _clock();
    _notify();
    _startWatch();
  }

  /// Forgets the pump: asks the controller to drop this phone's key when it
  /// can be reached, then removes the key and what this phone remembered
  /// about the pump. Leaves the app disconnected.
  Future<void> unpair() async {
    if (_forgetting) return;
    _forgetting = true;
    _offline = true;
    _watchGen++;
    _watchTimer?.cancel();
    _watchTimer = null;
    _sending = true;
    _notify();
    try {
      final link = _link;
      if (link != null && (enrollment?.enrolled ?? false)) {
        try {
          await link.unpair();
        } on Exception {
          // The phone can still forget. The controller keeps the old key,
          // using one of its places, until its stored settings are erased.
        }
      }
      final id = enrollment?.id ?? store.pumpId;
      await enrollment?.forget();
      if (id != null) await finder.hotspot?.forget(id);
      await store.setPumpId(null);
      await store.setWatchedFill(null);
      await store.setLastAddress(null);
      await store.setWifiAsked(null);
      _wifi = null;
      _wifiAsked = null;
      _otherPump = null;
      _status = null;
      _statusAt = null;
      _lastSyncKey = null;
      _setJustFinished(null);
      _setPhase(PumpPhase.searching);
    } finally {
      await disconnect();
      _forgetting = false;
      _sending = false;
      _notify();
    }
  }

  void _startWatch() {
    final generation = ++_watchGen;
    unawaited(_watch(generation));
  }

  Future<void> startFill() async {
    final link = _link;
    if (link == null || !canCommand || _phase != PumpPhase.ready) return;
    final sentAt = _clock();
    final limit = store.safetyLimit;
    _clearProblem();
    _startSentAt = sentAt;
    _startLimit = limit;
    _startLastKey = _status?.last?.key;
    _sending = true;
    _commands++;
    _notify();

    PumpStatus? answer;
    var refused = false;
    try {
      answer = await link.start(
        now: sentAt,
        limit: limit,
        uptime: _expectedUptime(sentAt),
      );
    } on PumpRefused {
      refused = true;
    } catch (_) {
      // No answer. The request may have reached the pump all the same, so
      // nothing is claimed either way; the coming rounds find out.
    } finally {
      _sending = false;
    }
    if (_disposed || _offline) return;

    if (answer != null && answer.running) {
      await _accept(answer, asked: sentAt);
    } else if (answer != null || refused) {
      // The pump answered and is not running: it turned the request down.
      _forgetStart();
      if (answer == null || _take(answer, asked: sentAt)) {
        _setProblem(_notReady);
        _notify();
      }
      // Its reasons depend on its clock, so get a fresh reading of that.
      await _lookAgain(link);
    } else {
      _notify();
    }
  }

  Future<void> stopFill() async {
    final link = _link;
    if (link == null || !canCommand || _phase != PumpPhase.filling) return;
    _clearProblem();
    final wish = _stopWish = _StopWish(_status?.fillId);
    _sending = true;
    _commands++;
    _notify();

    final asked = _clock();
    PumpStatus? answer;
    try {
      answer = await link.stop(fillId: wish.fillId);
    } catch (_) {
      // Not delivered, or no answer. The wish stands and every round
      // tries again.
      wish.failing = true;
    } finally {
      _sending = false;
    }
    if (_disposed || _offline) return;
    if (answer == null) return _notify();
    await _accept(answer, asked: asked);
  }

  Future<void> setSafetyLimit(Duration limit) async {
    await store.setSafetyLimit(limit);
    _notify();
  }

  /// Makes the pump controller that answered in place of ours the one this
  /// app belongs to, and connects to it.
  Future<void> useOtherPump() async {
    final id = _otherPump;
    if (id == null || _link != null) return;
    // Nothing known about the old pump carries over.
    _setPhase(PumpPhase.searching);
    _otherPump = null;
    _status = null;
    _statusAt = null;
    _contactLost = false;
    _stopWish = null;
    _forgetStart();
    _setJustFinished(null);
    _lastSyncKey = null;
    _wifi = null;
    _wifiAsked = null;
    await store.setPumpId(id);
    await store.setWatchedFill(null);
    _notify();
    await pollOnce();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _watchGen++;
    _watchTimer?.cancel();
    _settleTimer?.cancel();
    _announceTimer?.cancel();
    _problemTimer?.cancel();
    _link?.close();
    super.dispose();
  }

  Future<void> _watch(int generation) async {
    if (_disposed || generation != _watchGen) return;
    try {
      await pollOnce();
    } catch (_) {
      // Whatever went wrong, the next round starts afresh.
    }
    if (_disposed || generation != _watchGen) return;
    _watchTimer = Timer(
      _link == null ? _searchInterval : _pollInterval,
      () => unawaited(_watch(generation)),
    );
  }

  /// One round of the watch loop: find the pump if needed, then ask it what
  /// it is doing. Does nothing while a start or stop is in flight; its
  /// answer is fresher than anything a poll would bring.
  @visibleForTesting
  Future<void> pollOnce() async {
    if (_disposed || _offline || _forgetting || _polling || _sending) return;
    _polling = true;
    try {
      await _round();
    } finally {
      _polling = false;
    }
  }

  Future<void> _round() async {
    if (_offline || _forgetting) return;
    if (_phase == PumpPhase.searching) _searchingSince ??= _clock();
    var link = _link;
    if (link == null) {
      final found = await finder.find();
      if (_disposed || _offline) return found?.close();
      _otherPump = finder.otherPump;
      if (found == null) return _miss();
      link = _link = found;
    }
    final commands = _commands;
    try {
      final asked = _clock();
      final status = await _ask(link);
      // A start or stop sent meanwhile has fresher news than this answer.
      if (_disposed || _offline || commands != _commands) return;
      await _accept(status, asked: asked);
      if (_link == link) unawaited(_learnWifi(link));
    } catch (_) {
      if (_disposed || _offline || commands != _commands) return;
      _stopWish?.failing = true;
      _miss();
    }
  }

  /// What a round asks the pump. Normally that is its status. While a
  /// press on Stop is waiting to be confirmed the round passes that on
  /// instead; the answer to a stop is a status too.
  Future<PumpStatus> _ask(PumpLink link) async {
    var wish = _stopWish;
    if (wish != null && _phase == PumpPhase.filling && elapsed >= limit) {
      // The pump's own limit has passed, so there is nothing left to stop.
      _stopWish = wish = null;
    }
    if (wish == null) return link.status();
    if (wish.fillId == null) {
      // The pump cannot be told which fill is meant, so look before
      // stopping whatever is running.
      final status = await link.status();
      if (!status.running) return status;
    }
    return link.stop(fillId: wish.fillId);
  }

  /// Asks for the status once, outside the regular rounds.
  Future<void> _lookAgain(PumpLink link) async {
    if (_disposed || _link != link) return;
    try {
      final asked = _clock();
      final status = await link.status();
      if (_disposed || _link != link) return;
      await _accept(status, asked: asked);
    } catch (_) {
      // The regular rounds carry on from here.
    }
  }

  /// Takes in an answer from the pump and brings the history up to date.
  /// [asked] is when the request it answers was sent.
  Future<void> _accept(PumpStatus status, {required DateTime asked}) async {
    if (_take(status, asked: asked)) await _syncHistory(status);
  }

  /// Takes in an answer from the pump. False if it came from a different
  /// pump controller, in which case the link is dropped instead.
  bool _take(PumpStatus status, {required DateTime asked}) {
    if (_offline || _forgetting) return false;
    final ours = store.pumpId;
    if (ours != null && status.deviceId != ours) {
      _otherPump = status.deviceId;
      _dropLink();
      _notify();
      return false;
    }
    if (ours == null) unawaited(store.setPumpId(status.deviceId));

    final wasFilling = _phase == PumpPhase.filling;
    _status = status;
    _statusAt = _clock();
    _misses = 0;
    _contactLost = false;
    _otherPump = null;

    final wish = _stopWish;
    if (wish != null) {
      final anotherFill =
          wish.fillId != null &&
          status.fillId != null &&
          status.fillId != wish.fillId;
      if (!status.running || anotherFill) {
        _stopWish = null;
      } else {
        // It answered a stop and is running that fill all the same.
        wish.failing = true;
      }
    }

    _setPhase(status.running ? PumpPhase.filling : PumpPhase.ready);

    // Whether the newest finished fill is one this app was following.
    var followed = wasFilling;
    final sentAt = _startSentAt;
    if (sentAt != null) {
      final last = status.last;
      if (status.running) {
        _forgetStart();
      } else if (_beganAt(last, sentAt)) {
        // The start did get through, and that fill is over already.
        _forgetStart();
        followed = true;
      } else if (last?.key != _startLastKey) {
        // Some other fill has come and gone since; too much has happened
        // to say anything about this start.
        _forgetStart();
      } else if (!asked.isBefore(sentAt.add(_startWindow))) {
        // The request can no longer arrive, and the pump is off.
        _forgetStart();
        _setProblem(_didNotStart);
      }
    }
    _startUnconfirmed = false;

    if (status.running) {
      _setJustFinished(null);
      final id = status.fillId;
      final watching = id == null ? null : '${status.deviceId}:$id';
      if (watching != store.watchedFill) {
        unawaited(store.setWatchedFill(watching));
      }
    } else {
      final last = status.last;
      final watched = store.watchedFill;
      if (last != null &&
          (followed || watched == '${last.deviceId}:${last.id}')) {
        _setJustFinished(last);
      }
      if (watched != null) unawaited(store.setWatchedFill(null));
    }
    _notify();
    return true;
  }

  void _miss() {
    _misses++;
    if (_link == null ||
        _misses >= _missesBeforeLost ||
        (finder.hotspot != null && usingBle)) {
      _dropLink();
    }
    _notify();
  }

  void _dropLink() {
    _link?.close();
    _link = null;
    _clearProblem();
    if (_startSentAt != null) _startUnconfirmed = true;
    if (_phase == PumpPhase.filling && elapsed < limit) {
      _contactLost = true;
    } else {
      // Either nothing was running, or the pump's limit has passed by now.
      _contactLost = false;
      _stopWish = null;
      _setPhase(PumpPhase.searching);
    }
  }

  void _setPhase(PumpPhase next) {
    final before = _phase;
    if (next == before) return;
    _phase = next;
    _clearProblem();
    _searchingSince = next == PumpPhase.searching ? _clock() : null;
    // The button has just changed its meaning under the user's finger.
    if (before == PumpPhase.ready && next == PumpPhase.filling) {
      _settle(settleAfterStart);
    } else if (before == PumpPhase.filling && next == PumpPhase.ready) {
      _settle(settleAfterStop);
    }
  }

  void _settle(Duration time) {
    _settleTimer?.cancel();
    _settling = time > Duration.zero;
    if (!_settling) return;
    _settleTimer = Timer(time, () {
      _settling = false;
      _notify();
    });
  }

  void _setProblem(String problem) {
    _problemTimer?.cancel();
    _problem = problem;
    _problemTimer = Timer(_problemLifetime, () {
      _problem = null;
      _notify();
    });
  }

  void _clearProblem() {
    _problemTimer?.cancel();
    _problemTimer = null;
    _problem = null;
  }

  void _setJustFinished(FillSession? fill) {
    _announceTimer?.cancel();
    _announceTimer = null;
    _justFinished = fill;
    if (fill?.end == FillEnd.user) {
      _announceTimer = Timer(_userStopAnnounced, () {
        _justFinished = null;
        _notify();
      });
    }
  }

  void _forgetStart() {
    _startSentAt = null;
    _startLimit = null;
    _startLastKey = null;
    _startUnconfirmed = false;
  }

  /// Whether [fill] is the one a start sent at [sentAt] asked for: the pump
  /// records the time it was given, to the second.
  static bool _beganAt(FillSession? fill, DateTime sentAt) {
    final began = fill?.startedAt;
    return began != null &&
        began.millisecondsSinceEpoch ~/ 1000 ==
            sentAt.millisecondsSinceEpoch ~/ 1000;
  }

  /// How long the pump's controller has been up at [time], going by its
  /// last answer. Null if it never said.
  Duration? _expectedUptime(DateTime time) {
    final uptime = _status?.uptime;
    final at = _statusAt;
    if (uptime == null || at == null) return null;
    final since = time.difference(at);
    return since.isNegative ? uptime : uptime + since;
  }

  Future<void> _syncHistory(PumpStatus status) async {
    final last = status.last;
    final link = _link;
    if (last == null ||
        link == null ||
        _syncing ||
        store.contains(last) ||
        last.key == _lastSyncKey) {
      return;
    }
    _syncing = true;
    try {
      // The whole log, every time: it is short, and the store drops what
      // it already has. Asking only for "newer than" goes wrong as soon as
      // the pump's numbering does not line up with what is stored.
      final sessions = await link.sessionsAfter(0, deviceId: status.deviceId);
      await store.addSessions(sessions, now: _clock());
      // Not asked for again, even if it could not be stored.
      _lastSyncKey = last.key;
      _notify();
    } on Exception {
      // The next status answer tries again.
    } finally {
      _syncing = false;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}
