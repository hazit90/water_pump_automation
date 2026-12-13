import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:water_pump_app/pump/enrollment.dart';
import 'package:water_pump_app/pump/fill_store.dart';
import 'package:water_pump_app/pump/models.dart';
import 'package:water_pump_app/pump/pump_controller.dart';
import 'package:water_pump_app/pump/pump_finder.dart';
import 'package:water_pump_app/pump/pump_link.dart';

import 'support/fake_pump.dart';

const _notReady = "The pump isn't ready yet. Try again in a moment.";
const _didNotStart = "The pump didn't start. Try again.";

void main() {
  late FakePump pump;
  late FillStore store;
  late PumpController controller;
  late DateTime now;

  /// A controller for [pump]. The button settles at once unless a test is
  /// about the settling.
  PumpController controllerFor(
    FillStore store, {
    Duration settleAfterStart = Duration.zero,
    Duration settleAfterStop = Duration.zero,
  }) => PumpController(
    store: store,
    finder: PumpFinder(
      store: store,
      fixedAddress: 'fake',
      connect: (_) => pump,
    ),
    clock: () => now,
    settleAfterStart: settleAfterStart,
    settleAfterStop: settleAfterStop,
  );

  /// Lets [time] go by, on the clock and for every timer.
  Future<void> pass(WidgetTester tester, Duration time) async {
    now = now.add(time);
    await tester.pump(time);
  }

  /// Rounds of the watch loop, as many as it takes to give up on a pump
  /// that has stopped answering.
  Future<void> missThreeTimes() async {
    for (var i = 0; i < 3; i++) {
      await controller.pollOnce();
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await FillStore.open();
    now = DateTime(2026, 12, 13, 18);
    pump = FakePump(clock: () => now);
    controller = controllerFor(store);
  });

  tearDown(() => controller.dispose());

  test('finds the pump and is ready', () async {
    expect(controller.phase, PumpPhase.searching);
    expect(controller.canCommand, isFalse);

    await controller.pollOnce();

    expect(controller.phase, PumpPhase.ready);
    expect(controller.canCommand, isTrue);
  });

  test('keeps searching while the pump is out of reach', () async {
    pump.reachable = false;
    await controller.pollOnce();
    await controller.startFill();

    expect(controller.phase, PumpPhase.searching);
    expect(pump.running, isFalse);
    expect(pump.requests, isNot(contains(startsWith('start'))));
  });

  test('says so once the search has gone on for a while', () async {
    pump.reachable = false;
    await controller.pollOnce();
    expect(controller.searchingLong, isFalse);

    now = now.add(const Duration(seconds: 14));
    await controller.pollOnce();
    expect(controller.searchingLong, isFalse);

    now = now.add(const Duration(seconds: 1));
    await controller.pollOnce();
    expect(controller.searchingLong, isTrue);

    pump.reachable = true;
    await controller.pollOnce();
    expect(controller.searchingLong, isFalse);
  });

  group('starting', () {
    test('sends the time, the chosen safety limit and the uptime', () async {
      await controller.setSafetyLimit(const Duration(minutes: 45));
      await controller.pollOnce();
      // The pump's uptime is worked out from its last answer.
      now = now.add(const Duration(seconds: 4));
      await controller.startFill();

      expect(controller.phase, PumpPhase.filling);
      expect(pump.running, isTrue);
      expect(pump.startedAt, now);
      expect(pump.limit, const Duration(minutes: 45));
      expect(controller.limit, const Duration(minutes: 45));
      expect(pump.requests.last, 'start up=${15 * 60 + 4}');
    });

    test('the clock keeps moving between answers from the pump', () async {
      await controller.pollOnce();
      await controller.startFill();

      now = now.add(const Duration(milliseconds: 700));
      expect(controller.elapsed, const Duration(milliseconds: 700));

      pump.elapsed = const Duration(seconds: 5);
      await controller.pollOnce();
      now = now.add(const Duration(milliseconds: 300));
      expect(controller.elapsed, const Duration(seconds: 5, milliseconds: 300));
      expect(
        controller.remaining,
        const Duration(minutes: 29, seconds: 54, milliseconds: 700),
      );
    });

    test('with no answer, finds out that the pump did start', () async {
      await controller.pollOnce();
      pump.loseReplies = 1;
      await controller.startFill();

      // The pump is running, but nothing says so yet. Not a failure.
      expect(pump.running, isTrue);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.checking, isTrue);
      expect(controller.busy, isTrue);
      expect(controller.canCommand, isFalse);
      expect(controller.problem, isNull);

      now = now.add(const Duration(seconds: 1));
      await controller.pollOnce();
      expect(controller.phase, PumpPhase.filling);
      expect(controller.checking, isFalse);
      expect(controller.busy, isFalse);
      expect(controller.canCommand, isTrue);
      expect(controller.problem, isNull);
    });

    test(
      'with no answer, only says it did not start once it no longer can',
      () async {
        await controller.pollOnce();
        pump.reachable = false;
        await controller.startFill();
        expect(controller.checking, isTrue);
        pump.reachable = true;

        // The pump is off, but the request might still be on its way.
        for (final wait in const [1, 5]) {
          now = now.add(Duration(seconds: wait));
          await controller.pollOnce();
          expect(controller.phase, PumpPhase.ready);
          expect(controller.checking, isTrue);
          expect(controller.canCommand, isFalse);
          expect(controller.problem, isNull);
        }

        // Seven seconds on the pump would refuse it, and it is still off.
        now = now.add(const Duration(seconds: 1));
        await controller.pollOnce();
        expect(controller.checking, isFalse);
        expect(controller.problem, _didNotStart);
        expect(controller.canCommand, isTrue);
        expect(pump.running, isFalse);
      },
    );

    test('with no answer, notices a fill that came and went', () async {
      await controller.pollOnce();
      pump.loseReplies = 1;
      await controller.startFill();
      pump
        ..elapsed = const Duration(seconds: 3)
        ..reboot();

      now = now.add(const Duration(seconds: 8));
      await controller.pollOnce();

      expect(controller.checking, isFalse);
      expect(controller.problem, isNull);
      expect(controller.justFinished?.end, FillEnd.power);
    });

    test('losing the pump before the outcome is known says so', () async {
      await controller.pollOnce();
      pump.reachable = false;
      await controller.startFill();
      await missThreeTimes();

      expect(controller.phase, PumpPhase.searching);
      expect(controller.startUnconfirmed, isTrue);
      expect(controller.checking, isFalse);
      // The limit shown is the one that start asked for.
      await store.setSafetyLimit(const Duration(minutes: 90));
      expect(controller.limit, const Duration(minutes: 30));

      // Found again within the window: the check picks up where it was.
      pump.reachable = true;
      now = now.add(const Duration(seconds: 5));
      await controller.pollOnce();
      expect(controller.startUnconfirmed, isFalse);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.checking, isTrue);

      now = now.add(const Duration(seconds: 2));
      await controller.pollOnce();
      expect(controller.checking, isFalse);
      expect(controller.problem, _didNotStart);
      expect(controller.limit, const Duration(minutes: 90));
    });

    test('a start the pump did act on shows when it is found again', () async {
      await controller.pollOnce();
      pump.loseReplies = 1;
      await controller.startFill();
      pump.reachable = false;
      await missThreeTimes();
      expect(controller.startUnconfirmed, isTrue);

      pump
        ..reachable = true
        ..elapsed = const Duration(minutes: 2);
      now = now.add(const Duration(minutes: 2));
      await controller.pollOnce();

      expect(controller.startUnconfirmed, isFalse);
      expect(controller.phase, PumpPhase.filling);
      expect(controller.elapsed, const Duration(minutes: 2));
    });

    test('a refusal because the pump restarted is not a lost pump', () async {
      await controller.pollOnce();
      pump.reboot();
      now = now.add(const Duration(seconds: 3));
      await controller.startFill();

      expect(pump.running, isFalse);
      expect(controller.problem, _notReady);
      expect(controller.checking, isFalse);
      expect(controller.phase, PumpPhase.ready);
      // It asked for the status straight away, so it knows the new uptime.
      expect(pump.requests.sublist(pump.requests.length - 2), [
        'start up=${15 * 60 + 3}',
        'status',
      ]);

      await controller.startFill();
      expect(pump.requests.last, 'start up=3');
      expect(pump.running, isTrue);
      expect(controller.problem, isNull);
    });

    test('too soon after the pump went off is a refusal too', () async {
      await controller.pollOnce();
      await controller.startFill();
      await controller.stopFill();
      await controller.startFill();

      expect(pump.running, isFalse);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.problem, _notReady);

      now = now.add(FakePump.minOffTime);
      await controller.startFill();
      expect(pump.running, isTrue);
      expect(controller.problem, isNull);
    });

    testWidgets('a second press right after Start does not stop the pump', (
      tester,
    ) async {
      final controller = controllerFor(
        store,
        settleAfterStart: const Duration(milliseconds: 600),
      );
      await controller.pollOnce();
      await controller.startFill();
      await controller.stopFill();

      expect(pump.running, isTrue);
      expect(controller.canCommand, isFalse);
      expect(pump.requests, isNot(contains(startsWith('stop'))));

      await pass(tester, const Duration(milliseconds: 600));
      expect(controller.canCommand, isTrue);
      await controller.stopFill();
      expect(pump.running, isFalse);
      controller.dispose();
    });
  });

  group('stopping', () {
    /// The stop requests the pump has been sent so far.
    List<String> stops() => [
      for (final request in pump.requests)
        if (request.startsWith('stop')) request,
    ];

    test('records the fill in the history', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.elapsed = const Duration(minutes: 12, seconds: 34);
      await controller.stopFill();

      expect(pump.requests, contains('stop session=1'));
      expect(controller.phase, PumpPhase.ready);
      expect(controller.justFinished?.duration, pump.sessions.single.duration);
      expect(controller.history, hasLength(1));
      expect(controller.history.single.end, FillEnd.user);
      expect(controller.history.single.startedAt, now);

      // And it is still there the next time the app opens.
      final reopened = await FillStore.open();
      expect(reopened.sessions.single.duration, pump.sessions.single.duration);
    });

    test('a stop that fails is sent again until it gets through', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.reachable = false;
      await controller.stopFill();

      expect(controller.phase, PumpPhase.filling);
      expect(controller.stopping, isTrue);
      expect(controller.stopFailing, isTrue);
      expect(controller.canCommand, isFalse);
      expect(controller.problem, isNull);

      // Each round carries the stop in place of the usual question.
      final before = pump.requests.length;
      await controller.pollOnce();
      expect(pump.requests.sublist(before), ['stop session=1']);
      expect(controller.stopping, isTrue);

      pump.reachable = true;
      await controller.pollOnce();
      expect(stops(), List.filled(3, 'stop session=1'));
      expect(pump.running, isFalse);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.stopping, isFalse);
      expect(controller.stopFailing, isFalse);
      expect(controller.justFinished?.end, FillEnd.user);
    });

    test('a stop whose answer was lost is confirmed by the retry', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.loseReplies = 1;
      await controller.stopFill();

      expect(pump.running, isFalse);
      expect(controller.phase, PumpPhase.filling);
      expect(controller.stopFailing, isTrue);

      await controller.pollOnce();
      expect(controller.phase, PumpPhase.ready);
      expect(controller.stopping, isFalse);
      expect(controller.justFinished?.end, FillEnd.user);
    });

    test('the wish to stop outlasts losing contact', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.reachable = false;
      await controller.stopFill();
      await missThreeTimes();

      expect(controller.contactLost, isTrue);
      expect(controller.stopping, isTrue);
      expect(controller.stopFailing, isTrue);

      pump.reachable = true;
      now = now.add(const Duration(seconds: 20));
      await controller.pollOnce();

      // The press and three rounds that failed, then this one.
      expect(stops(), List.filled(5, 'stop session=1'));
      expect(pump.running, isFalse);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.contactLost, isFalse);
      expect(controller.stopping, isFalse);
    });

    test('a different fill running by then is left alone', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.reachable = false;
      await controller.stopFill();

      // Meanwhile that fill ends and someone else starts the next one.
      pump
        ..reachable = true
        ..finish(FillEnd.user);
      now = now.add(const Duration(seconds: 10));
      await pump.start(now: now, limit: const Duration(minutes: 30));
      await controller.pollOnce();

      expect(stops(), List.filled(2, 'stop session=1'));
      expect(pump.running, isTrue);
      expect(pump.runId, 2);
      expect(controller.stopping, isFalse);
      expect(controller.phase, PumpPhase.filling);
    });

    test('there is nothing left to stop once the limit has passed', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.reachable = false;
      await controller.stopFill();

      now = now.add(const Duration(minutes: 31));
      await missThreeTimes();

      expect(controller.phase, PumpPhase.searching);
      expect(controller.stopping, isFalse);
    });

    testWidgets('a second press right after Stop does not start the pump', (
      tester,
    ) async {
      final controller = controllerFor(
        store,
        settleAfterStop: const Duration(milliseconds: 2500),
      );
      await controller.pollOnce();
      await controller.startFill();
      await controller.stopFill();
      await controller.startFill();

      expect(pump.running, isFalse);
      expect(controller.canCommand, isFalse);
      expect(pump.requests.where((r) => r.startsWith('start')), hasLength(1));

      // By the time the button comes back the pump accepts a start again.
      await pass(tester, const Duration(milliseconds: 2500));
      expect(controller.canCommand, isTrue);
      await controller.startFill();
      expect(pump.running, isTrue);
      controller.dispose();
    });
  });

  group('problem', () {
    Future<void> beRefused() async {
      pump.reboot();
      now = now.add(const Duration(seconds: 3));
      await controller.startFill();
      expect(controller.problem, _notReady);
    }

    testWidgets('goes away by itself', (tester) async {
      await controller.pollOnce();
      await beRefused();

      await pass(tester, const Duration(seconds: 7));
      await controller.pollOnce();
      expect(controller.problem, _notReady);

      var notified = 0;
      controller.addListener(() => notified++);
      await pass(tester, const Duration(seconds: 1));
      expect(controller.problem, isNull);
      expect(notified, 1);
      controller.dispose();
    });

    test('goes when the next command starts', () async {
      await controller.pollOnce();
      await beRefused();
      pump.loseReplies = 1;
      await controller.startFill();
      expect(controller.problem, isNull);
    });

    test('goes when the pump changes state', () async {
      await controller.pollOnce();
      await beRefused();
      // Started from somewhere else.
      await pump.start(now: now, limit: const Duration(minutes: 30));
      await controller.pollOnce();
      expect(controller.phase, PumpPhase.filling);
      expect(controller.problem, isNull);
    });

    test('goes when the pump is lost', () async {
      await controller.pollOnce();
      await beRefused();
      pump.reachable = false;
      await missThreeTimes();
      expect(controller.phase, PumpPhase.searching);
      expect(controller.problem, isNull);
    });
  });

  group('the end of a fill', () {
    test('by the safety limit is noticed and recorded', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.finish(FillEnd.limit);
      await controller.pollOnce();

      expect(controller.phase, PumpPhase.ready);
      expect(controller.justFinished?.end, FillEnd.limit);
      expect(controller.history.single.end, FillEnd.limit);
    });

    test(
      'losing contact mid-fill keeps the fill on screen until the limit',
      () async {
        await controller.pollOnce();
        await controller.startFill();

        pump.reachable = false;
        await controller.pollOnce();
        await controller.pollOnce();
        expect(
          controller.contactLost,
          isFalse,
          reason: 'two misses are a blip',
        );
        await controller.pollOnce();

        expect(controller.phase, PumpPhase.filling);
        expect(controller.contactLost, isTrue);
        expect(controller.canCommand, isFalse);

        // Contact comes back: the pump's own account wins.
        pump
          ..reachable = true
          ..elapsed = const Duration(minutes: 3);
        await controller.pollOnce();
        expect(controller.contactLost, isFalse);
        expect(controller.elapsed, const Duration(minutes: 3));

        // Contact goes for good: once the limit has passed the pump is off.
        pump.reachable = false;
        now = now.add(const Duration(minutes: 31));
        await missThreeTimes();
        expect(controller.phase, PumpPhase.searching);
        expect(controller.contactLost, isFalse);
      },
    );

    test('at the limit while out of contact is announced afterwards', () async {
      await controller.pollOnce();
      await controller.startFill();
      pump.reachable = false;
      await missThreeTimes();
      expect(controller.contactLost, isTrue);

      now = now.add(const Duration(minutes: 31));
      await controller.pollOnce();
      expect(controller.phase, PumpPhase.searching);

      pump
        ..finish(FillEnd.limit)
        ..reachable = true;
      await controller.pollOnce();

      expect(controller.phase, PumpPhase.ready);
      expect(controller.justFinished?.end, FillEnd.limit);
      expect(controller.justFinished?.duration, const Duration(minutes: 30));
    });

    test('while the app was closed is announced when it opens', () async {
      await controller.pollOnce();
      await controller.startFill();
      controller.dispose();

      now = now.add(const Duration(hours: 3));
      pump.finish(FillEnd.limit);

      controller = controllerFor(await FillStore.open());
      await controller.pollOnce();
      expect(controller.justFinished?.end, FillEnd.limit);
      expect(controller.justFinished?.id, 1);

      // Once, not at every launch.
      controller.dispose();
      controller = controllerFor(await FillStore.open());
      await controller.pollOnce();
      expect(controller.justFinished, isNull);
    });

    test('is not announced for a fill the app never followed', () async {
      pump.addPast(const Duration(minutes: 30), end: FillEnd.limit);
      await controller.pollOnce();
      expect(controller.justFinished, isNull);
    });

    testWidgets('by the user is announced for a minute', (tester) async {
      await controller.pollOnce();
      await controller.startFill();
      await controller.stopFill();
      expect(controller.justFinished?.end, FillEnd.user);

      await pass(tester, const Duration(seconds: 59));
      expect(controller.justFinished, isNotNull);
      await pass(tester, const Duration(seconds: 1));
      expect(controller.justFinished, isNull);
      controller.dispose();
    });

    testWidgets('by the limit stays announced until the next fill', (
      tester,
    ) async {
      await controller.pollOnce();
      await controller.startFill();
      pump.finish(FillEnd.limit);
      await controller.pollOnce();

      await pass(tester, const Duration(hours: 5));
      await controller.pollOnce();
      expect(controller.justFinished?.end, FillEnd.limit);

      await controller.startFill();
      expect(controller.justFinished, isNull);
      controller.dispose();
    });
  });

  group('history', () {
    test('collects fills that happened while the app was closed', () async {
      pump
        ..addPast(const Duration(minutes: 11))
        ..addPast(const Duration(minutes: 12))
        ..addPast(const Duration(minutes: 13));
      await controller.pollOnce();

      expect(controller.history.map((fill) => fill.id), [3, 2, 1]);
      expect(controller.typical, const Duration(minutes: 12));
      // Nothing just happened, so there is nothing to announce.
      expect(controller.justFinished, isNull);

      pump.addPast(const Duration(minutes: 14));
      await controller.pollOnce();
      expect(controller.history.map((fill) => fill.id), [4, 3, 2, 1]);
    });

    test('asks for the whole log, and only when there is news', () async {
      pump.addPast(const Duration(minutes: 11));
      await controller.pollOnce();
      await controller.pollOnce();
      await controller.pollOnce();

      expect(pump.requests.where((r) => r.startsWith('sessions')), [
        'sessions after=0',
      ]);
    });

    test(
      'takes the whole log again when the pump starts numbering afresh',
      () async {
        pump
          ..addPast(const Duration(minutes: 11))
          ..addPast(const Duration(minutes: 12));
        await controller.pollOnce();

        pump
          ..sessions.clear()
          ..nextId = 1
          ..addPast(const Duration(minutes: 9), at: DateTime(2027, 1, 5));
        await controller.pollOnce();

        expect(controller.history, hasLength(3));
        expect(controller.history.first.duration, const Duration(minutes: 9));
      },
    );

    test('misses nothing when the new numbering has passed the old', () async {
      pump
        ..addPast(const Duration(minutes: 11))
        ..addPast(const Duration(minutes: 12));
      await controller.pollOnce();

      pump
        ..sessions.clear()
        ..nextId = 1
        ..addPast(const Duration(minutes: 7), at: DateTime(2027, 1, 5))
        ..addPast(const Duration(minutes: 8), at: DateTime(2027, 1, 6))
        ..addPast(const Duration(minutes: 9), at: DateTime(2027, 1, 7));
      await controller.pollOnce();

      expect(controller.history.map((fill) => fill.duration.inMinutes), [
        9,
        8,
        7,
        12,
        11,
      ]);
    });

    test('lists fills with no time as the newest', () async {
      pump
        ..addPast(const Duration(minutes: 11))
        ..addPast(const Duration(minutes: 12));
      await controller.pollOnce();

      // Started from the pump's own console, which does not know the time.
      pump.addPast(const Duration(minutes: 5), untimed: true);
      now = now.add(const Duration(minutes: 1));
      await controller.pollOnce();

      expect(controller.history.map((fill) => fill.id), [3, 2, 1]);
      expect(controller.history.first.startedAt, isNull);
      expect(controller.history.first.seenAt, now);

      // A fill after it, with a time, goes above it in turn.
      now = now.add(const Duration(minutes: 5));
      pump.addPast(const Duration(minutes: 13), at: now);
      await controller.pollOnce();
      expect(controller.history.map((fill) => fill.id), [4, 3, 2, 1]);

      // The order holds the next time the app opens.
      final reopened = await FillStore.open();
      expect(reopened.sessions.map((fill) => fill.id), [4, 3, 2, 1]);
    });

    test('does not ask again for a fill it could not store', () async {
      await store.addSessions([
        for (var id = 1; id <= 500; id++)
          FillSession(
            deviceId: 'pump-a',
            id: id,
            startedAt: DateTime(2026, 6).add(Duration(hours: id)),
            duration: const Duration(minutes: 10),
            end: FillEnd.user,
          ),
      ], now: now);
      // Older than everything stored, so there is no room for it.
      pump
        ..nextId = 600
        ..addPast(const Duration(minutes: 9), at: DateTime(2020));
      await controller.pollOnce();
      await controller.pollOnce();
      await controller.pollOnce();

      expect(pump.requests.where((r) => r.startsWith('sessions')), [
        'sessions after=0',
      ]);
    });
  });

  group('one pump', () {
    FillSession fillOf(String deviceId, int id, int minutes) => FillSession(
      deviceId: deviceId,
      id: id,
      startedAt: DateTime(2026, 12, id),
      duration: Duration(minutes: minutes),
      end: FillEnd.user,
    );

    test('belongs to the first pump it accepts', () async {
      expect(store.pumpId, isNull);
      await controller.pollOnce();
      expect(store.pumpId, 'pump-a');
      expect((await FillStore.open()).pumpId, 'pump-a');
    });

    test('shows and counts only that pump\'s fills', () async {
      await store.addSessions([
        for (var id = 1; id <= 6; id++) fillOf('simulated', id, 40),
      ], now: now);
      pump
        ..addPast(const Duration(minutes: 11))
        ..addPast(const Duration(minutes: 12))
        ..addPast(const Duration(minutes: 13));
      await controller.pollOnce();

      expect(store.sessions, hasLength(9));
      expect(controller.history.map((fill) => fill.deviceId).toSet(), {
        'pump-a',
      });
      expect(controller.history, hasLength(3));
      expect(controller.typical, const Duration(minutes: 12));
    });

    test('does not take up with a different pump unless told to', () async {
      pump.addPast(const Duration(minutes: 11));
      await controller.pollOnce();
      expect(controller.otherPumpFound, isFalse);

      // Our pump goes away and another one answers in its place.
      final ours = pump..reachable = false;
      await missThreeTimes();
      pump = FakePump(deviceId: 'pump-b', clock: () => now)
        ..addPast(const Duration(minutes: 50));
      await controller.pollOnce();

      expect(controller.phase, PumpPhase.searching);
      expect(controller.otherPumpFound, isTrue);
      expect(controller.canCommand, isFalse);
      expect(store.pumpId, 'pump-a');
      expect(pump.closed, isTrue);
      await controller.startFill();
      expect(pump.running, isFalse);

      // If ours comes back the other is forgotten.
      final other = pump;
      pump = ours..reachable = true;
      await controller.pollOnce();
      expect(controller.phase, PumpPhase.ready);
      expect(controller.otherPumpFound, isFalse);

      pump = other;
      ours.reachable = false;
      await missThreeTimes();
      await controller.pollOnce();
      expect(controller.otherPumpFound, isTrue);

      await controller.useOtherPump();
      expect(store.pumpId, 'pump-b');
      expect(controller.otherPumpFound, isFalse);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.history.single.duration, const Duration(minutes: 50));
      expect(store.sessions, hasLength(2));
    });

    test('drops a link that turns out to lead to a different pump', () async {
      final link = _Relabelled(pump);
      controller.dispose();
      controller = PumpController(
        store: store,
        finder: PumpFinder(
          store: store,
          fixedAddress: 'fake',
          connect: (_) => link,
        ),
        clock: () => now,
      );
      await controller.pollOnce();
      await controller.startFill();
      expect(controller.phase, PumpPhase.filling);

      // Same address, a different pump controller behind it.
      link.deviceId = 'pump-b';
      await controller.pollOnce();

      expect(controller.otherPumpFound, isTrue);
      expect(controller.canCommand, isFalse);
      expect(store.pumpId, 'pump-a');
      // Our own pump is still taken to be filling, out of contact.
      expect(controller.phase, PumpPhase.filling);
      expect(controller.contactLost, isTrue);
      expect(store.watchedFill, 'pump-a:1');

      await controller.pollOnce();
      expect(controller.otherPumpFound, isTrue);
      await controller.stopFill();
      expect(pump.running, isTrue);
    });
  });

  group('the watch loop', () {
    testWidgets('survives an error of any kind from the pump', (tester) async {
      controller.begin();
      await tester.pump();
      expect(controller.phase, PumpPhase.ready);

      pump.failNextWith = StateError('not an Exception');
      await pass(tester, const Duration(seconds: 1));
      pump.failNextWith = const FormatException('not what was expected');
      await pass(tester, const Duration(seconds: 1));
      expect(controller.phase, PumpPhase.ready);

      await pump.start(now: now, limit: const Duration(minutes: 30));
      await pass(tester, const Duration(seconds: 1));
      expect(controller.phase, PumpPhase.filling);
      controller.dispose();
    });

    testWidgets('survives answers of the wrong shape', (tester) async {
      final good = jsonEncode({
        't': 'status',
        'device': 'waterpump',
        'id': 'pump-a',
        'fw': 'pump/2',
        'running': false,
        'elapsed_s': 0,
        'limit_s': 1800,
        'session': null,
        'last': {
          'id': 1,
          'start': 1797000000,
          'duration_s': 600,
          'end': 'user',
        },
        'rssi': -61,
        'uptime_s': 900,
      });
      final answers = <String>[
        good,
        '[]',
        '{"device":"waterpump","id":"pump-a","running":"yes"}',
        // The status is fine, the list of fills is not.
        good,
        good,
      ];
      final fills = <String>['{"sessions":{"id":1}}', '{"sessions":[7]}'];
      var asked = 0;
      final controller = PumpController(
        store: store,
        finder: PumpFinder(
          store: store,
          fixedAddress: 'pump',
          connect: (address) => HttpPumpLink(
            address,
            client: MockClient((request) async {
              if (request.url.path == '/sessions') {
                return http.Response(
                  fills.isEmpty
                      ? '{"sessions":[{"id":1,"start":1797000000,'
                            '"duration_s":600,"end":"user"}]}'
                      : fills.removeAt(0),
                  200,
                );
              }
              asked++;
              return http.Response(
                answers.isEmpty ? good : answers.removeAt(0),
                200,
              );
            }),
          ),
        ),
        clock: () => now,
      )..begin();

      for (var round = 0; round < 8; round++) {
        await pass(tester, const Duration(seconds: 1));
      }

      expect(tester.takeException(), isNull);
      expect(asked, greaterThanOrEqualTo(8));
      expect(controller.phase, PumpPhase.ready);
      expect(controller.history.single.id, 1);
      controller.dispose();
    });
  });

  group('disconnect', () {
    test('drops the link and stays quiet until asked to connect', () async {
      await controller.pollOnce();
      expect(controller.connected, isTrue);
      expect(controller.offline, isFalse);

      await controller.disconnect();

      expect(controller.connected, isFalse);
      expect(controller.offline, isTrue);
      expect(controller.phase, PumpPhase.searching);
      expect(pump.closed, isTrue);
      expect(controller.canCommand, isFalse);

      // The watch loop and one-off rounds leave the pump alone.
      final before = pump.requests.length;
      await controller.pollOnce();
      expect(pump.requests, hasLength(before));

      // The wait while disconnected is not time spent searching.
      now = now.add(const Duration(minutes: 2));
      controller.connect();
      expect(controller.offline, isFalse);
      expect(controller.searchingLong, isFalse);
      // The restarted watch loop finds it on the next turn.
      await Future<void>.delayed(Duration.zero);
      expect(controller.phase, PumpPhase.ready);
      expect(controller.connected, isTrue);
    });

    test('while filling leaves the pump to its own safety limit', () async {
      await controller.pollOnce();
      await controller.startFill();
      now = now.add(const Duration(minutes: 3));

      await controller.disconnect();

      expect(controller.phase, PumpPhase.filling);
      expect(controller.offline, isTrue);
      expect(controller.contactLost, isTrue);
      expect(controller.canCommand, isFalse);
      // The estimate keeps counting from what the pump last said.
      expect(controller.elapsed, const Duration(minutes: 3));
      expect(
        controller.remaining,
        const Duration(minutes: 27),
        reason: 'the safety limit still applies',
      );
    });
  });

  group('unpair', () {
    const board = '0123456789ab';
    late Enrollment keys;
    late FakePump paired;
    late PumpController forgetful;

    setUp(() async {
      keys = Enrollment();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? saved;
      messenger.setMockMethodCallHandler(Enrollment.channel, (call) async {
        switch (call.method) {
          case 'load':
            return saved;
          case 'delete':
            saved = null;
            return true;
          default:
            saved = call.arguments['key'];
            return true;
        }
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(Enrollment.channel, null),
      );
      await keys.save(board, 'ab' * 32);
      paired = FakePump(deviceId: board, clock: () => now);
      forgetful = PumpController(
        store: store,
        enrollment: keys,
        finder: PumpFinder(
          store: store,
          fixedAddress: 'fake',
          connect: (_) => paired,
        ),
        clock: () => now,
      );
      addTearDown(forgetful.dispose);
    });

    test('asks the controller, then removes the key and connection', () async {
      await forgetful.pollOnce();
      expect(forgetful.paired, isTrue);
      expect(store.pumpId, board);

      await forgetful.unpair();

      expect(paired.requests, contains('unpair'));
      expect(paired.unpaired, isTrue);
      expect(paired.closed, isTrue);
      expect(keys.enrolled, isFalse);
      expect(store.pumpId, isNull);
      expect(store.watchedFill, isNull);
      expect(forgetful.offline, isTrue);
      expect(forgetful.paired, isFalse);
      expect(forgetful.connected, isFalse);
    });

    test('forgets even when the controller cannot be reached', () async {
      await forgetful.pollOnce();
      paired.failNextWith = Exception('out of reach');

      await forgetful.unpair();

      expect(paired.requests, contains('unpair'));
      expect(paired.unpaired, isFalse);
      expect(keys.enrolled, isFalse);
      expect(store.pumpId, isNull);
      expect(forgetful.offline, isTrue);
      expect(forgetful.paired, isFalse);
    });

    test('without a key, forgets locally and never asks', () async {
      await controller.pollOnce();
      await controller.disconnect();
      final before = pump.requests.length;

      await controller.unpair();

      expect(pump.requests, hasLength(before));
      expect(store.pumpId, isNull);
      expect(controller.paired, isFalse);
      expect(controller.offline, isTrue);
    });
  });
}

/// A link to [inner] that can be made to report a different pump's id, as
/// if another pump controller had taken over the address.
class _Relabelled implements PumpLink {
  _Relabelled(this.inner);

  final FakePump inner;

  /// The id to report in place of the pump's own.
  String? deviceId;

  @override
  String get address => inner.address;

  Future<PumpStatus> _relabel(Future<PumpStatus> answer) async {
    final status = await answer;
    return PumpStatus(
      deviceId: deviceId ?? status.deviceId,
      firmware: status.firmware,
      running: status.running,
      elapsed: status.elapsed,
      limit: status.limit,
      fillId: status.fillId,
      last: status.last,
      rssi: status.rssi,
      uptime: status.uptime,
    );
  }

  @override
  Future<PumpStatus> status() => _relabel(inner.status());

  @override
  Future<PumpStatus> start({
    required DateTime now,
    required Duration limit,
    Duration? uptime,
  }) => _relabel(inner.start(now: now, limit: limit, uptime: uptime));

  @override
  Future<PumpStatus> stop({int? fillId}) =>
      _relabel(inner.stop(fillId: fillId));

  @override
  Future<List<FillSession>> sessionsAfter(int id, {required String deviceId}) =>
      inner.sessionsAfter(id, deviceId: deviceId);

  @override
  Future<void> unpair() => inner.unpair();

  @override
  void close() {}
}
