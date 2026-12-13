import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:water_pump_app/pump/fill_stats.dart';
import 'package:water_pump_app/pump/fill_store.dart';
import 'package:water_pump_app/pump/models.dart';
import 'package:water_pump_app/pump/pump_finder.dart';
import 'package:water_pump_app/pump/pump_link.dart';
import 'package:water_pump_app/ui/format.dart';

import 'support/fake_pump.dart';

FillSession _fill(int minutes, {FillEnd end = FillEnd.user, int id = 1}) =>
    FillSession(
      deviceId: 'pump-a',
      id: id,
      startedAt: DateTime(2026, 12, id),
      duration: Duration(minutes: minutes),
      end: end,
    );

void main() {
  group('typicalFill', () {
    test('needs three complete fills before it says anything', () {
      expect(typicalFill([_fill(12), _fill(13)]), isNull);
      expect(
        typicalFill([_fill(12), _fill(13), _fill(20)]),
        const Duration(minutes: 13),
      );
    });

    test('ignores fills that were cut short or barely ran', () {
      final fills = [
        _fill(30, end: FillEnd.limit),
        _fill(2, end: FillEnd.power),
        const FillSession(
          deviceId: 'pump-a',
          id: 9,
          startedAt: null,
          duration: Duration(seconds: 20),
          end: FillEnd.user,
        ),
        _fill(10),
        _fill(12),
        _fill(11),
        _fill(13),
      ];
      expect(typicalFill(fills), const Duration(minutes: 11, seconds: 30));
    });

    test('follows the ten most recent fills', () {
      final fills = [
        for (var i = 0; i < 10; i++) _fill(20),
        for (var i = 0; i < 10; i++) _fill(10),
      ];
      expect(typicalFill(fills), const Duration(minutes: 20));
    });
  });

  group('HttpPumpLink', () {
    final statusJson = <String, dynamic>{
      't': 'status',
      'device': 'waterpump',
      'id': '64e8334b5d40',
      'fw': 'pump/2',
      'running': true,
      'elapsed_s': 75,
      'limit_s': 1800,
      'session': 4,
      'last': {'id': 3, 'start': 1797000000, 'duration_s': 754, 'end': 'limit'},
      'rssi': -61,
      'uptime_s': 900,
    };

    /// A link whose pump answers every request with [body].
    HttpPumpLink answering(Object? body, {int code = 200}) => HttpPumpLink(
      '192.168.1.50',
      client: MockClient(
        (_) async =>
            http.Response(body is String ? body : jsonEncode(body), code),
      ),
    );

    test('speaks the firmware API', () async {
      final requests = <http.Request>[];
      final link = HttpPumpLink(
        '192.168.1.50',
        client: MockClient((request) async {
          expect(request.headers['X-Pump'], 'direct');
          requests.add(request);
          return request.url.path == '/sessions'
              ? http.Response(
                  jsonEncode({
                    't': 'sessions',
                    'sessions': [statusJson['last']],
                  }),
                  200,
                )
              : http.Response(jsonEncode(statusJson), 200);
        }),
      );

      final status = await link.status();
      expect(status.running, isTrue);
      expect(status.firmware, 'pump/2');
      expect(status.elapsed, const Duration(seconds: 75));
      expect(status.limit, const Duration(minutes: 30));
      expect(status.fillId, 4);
      expect(status.uptime, const Duration(minutes: 15));
      expect(status.rssi, -61);
      expect(status.last!.end, FillEnd.limit);
      expect(status.last!.deviceId, '64e8334b5d40');
      expect(
        status.last!.startedAt,
        DateTime.fromMillisecondsSinceEpoch(1797000000 * 1000),
      );

      final time = DateTime.fromMillisecondsSinceEpoch(1797000123 * 1000);
      await link.start(now: time, limit: const Duration(minutes: 45));
      await link.start(
        now: time,
        limit: const Duration(minutes: 45),
        uptime: const Duration(seconds: 912, milliseconds: 900),
      );
      await link.stop();
      await link.stop(fillId: 4);
      final fills = await link.sessionsAfter(0, deviceId: 'x');
      expect(fills.single.id, 3);
      expect(fills.single.deviceId, 'x');

      expect(
        [for (final r in requests) '${r.method} ${r.url}'],
        [
          'GET http://192.168.1.50/status',
          'POST http://192.168.1.50/start?t=1797000123&limit_s=2700',
          'POST http://192.168.1.50/start?t=1797000123&limit_s=2700&up=912',
          'POST http://192.168.1.50/stop',
          'POST http://192.168.1.50/stop?session=4',
          'GET http://192.168.1.50/sessions?after=0',
        ],
      );
    });

    test('reads a pump that is off and has no signal reading', () async {
      for (final rssi in [null, 0, 31]) {
        final status = await answering({
          ...statusJson,
          'running': false,
          'session': null,
          'last': null,
          'rssi': rssi,
        }).status();
        expect(status.running, isFalse);
        expect(status.fillId, isNull);
        expect(status.last, isNull);
        expect(status.rssi, isNull);
      }
    });

    test('rejects something that is not the pump', () async {
      expect(answering('{"device":"printer"}').status, throwsFormatException);
    });

    test('tells a refusal from no usable answer', () async {
      Future<PumpStatus> start(HttpPumpLink link) =>
          link.start(now: DateTime(2026), limit: const Duration(minutes: 30));

      await expectLater(
        start(answering({'t': 'err', 'msg': 'stale'}, code: 409)),
        throwsA(isA<PumpRefused>().having((e) => e.reason, 'reason', 'stale')),
      );
      await expectLater(
        start(answering('nothing readable', code: 409)),
        throwsA(isA<PumpRefused>()),
      );
      for (final code in [400, 404, 500]) {
        await expectLater(
          start(answering({'t': 'err', 'msg': 'bad number'}, code: code)),
          throwsA(isA<http.ClientException>()),
        );
      }
    });

    test('turns an answer of the wrong shape into a FormatException', () async {
      final wrong = <Object?>[
        'not json at all',
        '[]',
        '"waterpump"',
        '7',
        {'device': 'waterpump'},
        {...statusJson, 'id': 7},
        {...statusJson, 'id': ''},
        {...statusJson, 'running': 'yes'},
        {...statusJson, 'elapsed_s': '75'},
        {...statusJson, 'elapsed_s': -1},
        {...statusJson, 'limit_s': null},
        {...statusJson, 'limit_s': 1e30},
        {...statusJson, 'session': 'four'},
        {...statusJson, 'uptime_s': true},
        {...statusJson, 'last': 3},
        {...statusJson, 'last': <Object>[]},
        {
          ...statusJson,
          'last': {'id': 'three', 'start': 0, 'duration_s': 5, 'end': 'user'},
        },
        {
          ...statusJson,
          'last': {'id': 3, 'start': 0, 'duration_s': 5, 'end': 4},
        },
        {
          ...statusJson,
          'last': {'id': 3, 'start': 0},
        },
      ];
      for (final body in wrong) {
        await expectLater(
          answering(body).status,
          throwsFormatException,
          reason: '$body',
        );
      }

      final wrongLists = <Object?>[
        '{}',
        {'sessions': 'none'},
        {
          'sessions': {'id': 1},
        },
        {
          'sessions': [3],
        },
        {
          'sessions': [
            {'id': 1, 'start': 0, 'duration_s': 'long', 'end': 'user'},
          ],
        },
      ];
      for (final body in wrongLists) {
        await expectLater(
          answering(body).sessionsAfter(0, deviceId: 'x'),
          throwsFormatException,
          reason: '$body',
        );
      }
    });

    testWidgets('gives up after three seconds and tears the request down', (
      tester,
    ) async {
      var torn = false;
      final link = HttpPumpLink(
        '192.168.1.50',
        client: MockClient.streaming((request, body) {
          unawaited(
            (request as http.Abortable).abortTrigger!.then((_) => torn = true),
          );
          return Completer<http.StreamedResponse>().future;
        }),
      );
      Object? failure;
      unawaited(
        link.status().then<void>((_) {}, onError: (Object e) => failure = e),
      );

      await tester.pump(const Duration(milliseconds: 2900));
      expect(failure, isNull);
      expect(torn, isFalse);

      await tester.pump(const Duration(milliseconds: 100));
      expect(failure, isA<TimeoutException>());
      expect(torn, isTrue);
    });

    testWidgets('leaves no timer behind after an answer', (tester) async {
      final status = await answering(statusJson).status();
      expect(status.running, isTrue);
      // The test fails by itself if a timer is still pending when it ends.
    });
  });

  group('FillStore', () {
    final saved = {
      'device': 'pump-a',
      'id': 1,
      'start': 1797000000,
      'duration_s': 600,
      'end': 'user',
    };

    test('keeps a pump name only for the pump it belongs to', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await FillStore.open();
      await store.setPumpName('3076f592073c', 'pump-devkit');
      expect(store.pumpName, isNull);

      await store.setPumpId('3076f592073c');
      expect(store.pumpName, 'pump-devkit');
      expect((await FillStore.open()).pumpName, 'pump-devkit');

      await store.setPumpId('64e8334b5d40');
      expect(store.pumpName, isNull);
    });

    test('starts from nothing when what was saved cannot be read', () async {
      for (final sessions in <Object>['not json', '{"a":1}', '7', 12, true]) {
        SharedPreferences.setMockInitialValues({
          'sessions': sessions,
          'safety_limit_s': 'half an hour',
          'last_address': 5,
          'pump_id': 2.5,
          'watched_fill': ['a'],
        });
        final store = await FillStore.open();
        expect(store.sessions, isEmpty, reason: '$sessions');
        expect(store.safetyLimit, FillStore.defaultSafetyLimit);
        expect(store.lastAddress, isNull);
        expect(store.pumpId, isNull);
        expect(store.watchedFill, isNull);

        // And it works from there.
        await store.addSessions([_fill(12)], now: DateTime(2026, 12, 13));
        await store.setSafetyLimit(const Duration(minutes: 45));
        final reopened = await FillStore.open();
        expect(reopened.sessions.single.duration, const Duration(minutes: 12));
        expect(reopened.safetyLimit, const Duration(minutes: 45));
      }
    });

    test('skips the saved fills it cannot read', () async {
      SharedPreferences.setMockInitialValues({
        'sessions': jsonEncode([
          {...saved, 'id': 1},
          'junk',
          {...saved, 'id': 2, 'device': 5},
          {...saved, 'id': 3, 'duration_s': 'long'},
          null,
          {'id': 4},
          {...saved, 'id': 5, 'start': 1797100000},
        ]),
      });
      final store = await FillStore.open();
      expect(store.sessions.map((fill) => fill.id), [5, 1]);
    });

    test('takes back only a safety limit the app offers', () async {
      SharedPreferences.setMockInitialValues({'safety_limit_s': 5});
      expect((await FillStore.open()).safetyLimit, const Duration(minutes: 30));
      SharedPreferences.setMockInitialValues({'safety_limit_s': 5400});
      expect((await FillStore.open()).safetyLimit, const Duration(minutes: 90));
    });

    test('keeps what a development build learns to itself', () async {
      SharedPreferences.setMockInitialValues({});
      final dev = await FillStore.open(namespace: 'dev.');
      await dev.addSessions([_fill(12)], now: DateTime(2026, 12, 13));
      await dev.setPumpId('simulated');
      await dev.setWatchedFill('simulated:3');
      await dev.setLastAddress('localhost:8765');
      await dev.setSafetyLimit(const Duration(minutes: 15));

      final real = await FillStore.open();
      expect(real.sessions, isEmpty);
      expect(real.pumpId, isNull);
      expect(real.watchedFill, isNull);
      expect(real.lastAddress, isNull);
      expect(real.safetyLimit, FillStore.defaultSafetyLimit);

      final again = await FillStore.open(namespace: 'dev.');
      expect(again.sessions, hasLength(1));
      expect(again.pumpId, 'simulated');
      expect(again.watchedFill, 'simulated:3');
      expect(again.lastAddress, 'localhost:8765');
      expect(again.safetyLimit, const Duration(minutes: 15));

      await again.setWatchedFill(null);
      expect((await FillStore.open(namespace: 'dev.')).watchedFill, isNull);
    });

    test('keeps one pump\'s fills apart from another\'s', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await FillStore.open();
      await store.addSessions([
        _fill(12, id: 1),
        _fill(13, id: 2),
        FillSession(
          deviceId: 'pump-b',
          id: 1,
          startedAt: DateTime(2026, 12, 9),
          duration: const Duration(minutes: 40),
          end: FillEnd.user,
        ),
      ], now: DateTime(2026, 12, 13));

      expect(store.sessions, hasLength(3));
      expect(store.sessionsOf('pump-a').map((fill) => fill.id), [2, 1]);
      expect(store.sessionsOf('pump-b').single.duration.inMinutes, 40);
      expect(store.sessionsOf(null), isEmpty);
    });
  });

  group('PumpFinder', () {
    late FillStore store;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      store = await FillStore.open();
    });

    test(
      'uses direct Wi-Fi when Bluetooth and the router are unavailable',
      () async {
        final finder = PumpFinder(
          store: store,
          includeAccessPoint: true,
          bluetooth: (id) async => throw Exception('Bluetooth off'),
          connect: (address) =>
              FakePump(address: address)..reachable = address == '192.168.4.1',
        );
        expect((await finder.find())?.address, '192.168.4.1');
      },
    );

    test('BLE-only stays offline if a different pump responds', () async {
      await store.setPumpId('known');
      final finder = PumpFinder(
        store: store,
        bleOnly: true,
        includeAccessPoint: true,
        bluetooth: (id) async => FakePump(deviceId: 'other'),
        connect: (address) => fail('Unexpected network request'),
      );
      expect(await finder.find(), isNull);
      expect(finder.otherPump, 'other');
    });

    test('finds the pump by name and remembers its address', () async {
      final pumps = <String, FakePump>{};
      final finder = PumpFinder(
        store: store,
        connect: (address) => pumps[address] = FakePump(address: address),
        resolve: (host) async => '192.168.1.50',
      );

      final link = await finder.find();
      await pumpEventQueue();

      expect(link!.address, PumpFinder.hostname);
      expect(store.lastAddress, '192.168.1.50');
      expect(finder.otherPump, isNull);
    });

    test(
      'falls back to the name when the remembered address is dead',
      () async {
        await store.setLastAddress('192.168.1.50');
        final finder = PumpFinder(
          store: store,
          connect: (address) =>
              FakePump(address: address)
                ..reachable = address == PumpFinder.hostname,
          resolve: (host) async => '192.168.1.77',
        );

        final link = await finder.find();
        await pumpEventQueue();

        expect(link!.address, PumpFinder.hostname);
        expect(store.lastAddress, '192.168.1.77');
      },
    );

    test('gives up quietly when nothing answers', () async {
      final finder = PumpFinder(
        store: store,
        connect: (address) => FakePump(address: address)..reachable = false,
      );
      expect(await finder.find(), isNull);
      expect(finder.otherPump, isNull);
    });

    test('passes over a pump the app does not belong to', () async {
      await store.setPumpId('pump-a');
      await store.setLastAddress('192.168.1.50');
      final pumps = <String, FakePump>{};
      // The remembered address now leads to someone else's pump.
      final finder = PumpFinder(
        store: store,
        connect: (address) => pumps[address] = FakePump(
          address: address,
          deviceId: address == PumpFinder.hostname ? 'pump-a' : 'pump-b',
        ),
        resolve: (host) async => '192.168.1.77',
      );

      final link = await finder.find();
      expect(link!.address, PumpFinder.hostname);
      expect(pumps['192.168.1.50']!.closed, isTrue);
      expect(finder.otherPump, 'pump-b');

      // With ours gone, the other one is reported but not handed over.
      pumps.clear();
      final lonely = PumpFinder(
        store: store,
        connect: (address) =>
            pumps[address] = FakePump(address: address, deviceId: 'pump-b')
              ..reachable = address != PumpFinder.hostname,
      );
      expect(await lonely.find(), isNull);
      expect(lonely.otherPump, 'pump-b');
      expect(pumps.values.every((pump) => pump.closed), isTrue);
    });
  });

  group('format', () {
    test('clockText', () {
      expect(clockText(const Duration(seconds: 5)), '0:05');
      expect(clockText(const Duration(minutes: 12, seconds: 34)), '12:34');
      expect(
        clockText(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03',
      );
    });

    test('durationText', () {
      expect(durationText(const Duration(seconds: 45)), '45 s');
      expect(durationText(const Duration(minutes: 12)), '12 min');
      expect(
        durationText(const Duration(minutes: 12, seconds: 34)),
        '12 min 34 s',
      );
      expect(
        durationText(const Duration(minutes: 12, seconds: 34), rounded: true),
        '13 min',
      );
      expect(durationText(const Duration(minutes: 65)), '1 h 5 min');
      expect(durationText(const Duration(minutes: 90)), '1 h 30 min');
      expect(durationText(const Duration(minutes: 120)), '2 h');
    });

    test('withinText never promises too little', () {
      expect(withinText(Duration.zero), 'a minute');
      expect(withinText(const Duration(seconds: 60)), 'a minute');
      expect(withinText(const Duration(seconds: 61)), '2 min');
      expect(withinText(const Duration(minutes: 17)), '17 min');
      expect(withinText(const Duration(minutes: 16, seconds: 1)), '17 min');
      expect(withinText(const Duration(minutes: 64, seconds: 30)), '1 h 5 min');
    });

    test('whenText', () {
      final now = DateTime(2026, 12, 13, 9);
      expect(whenText(DateTime(2026, 12, 13, 7, 5), now), 'Today, 07:05');
      expect(whenText(DateTime(2026, 12, 12, 23, 59), now), 'Yesterday, 23:59');
      expect(whenText(DateTime(2026, 12, 7, 18, 20), now), 'Mon 7 Dec, 18:20');
    });
  });
}
