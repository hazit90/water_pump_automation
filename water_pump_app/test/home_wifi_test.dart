import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:water_pump_app/app.dart';
import 'package:water_pump_app/pump/ble_link.dart';
import 'package:water_pump_app/pump/fill_store.dart';
import 'package:water_pump_app/pump/home_wifi.dart';
import 'package:water_pump_app/pump/pump_controller.dart';
import 'package:water_pump_app/pump/pump_finder.dart';
import 'package:water_pump_app/pump/pump_link.dart';

import 'support/fake_pump.dart';
import 'support/fonts.dart';

String _hex(String text) => [
  for (final byte in utf8.encode(text)) byte.toRadixString(16).padLeft(2, '0'),
].join();

/// A pump that can join Wi-Fi the way the firmware does: it tries a network
/// for a couple of status requests, keeps it if the password is right, and
/// otherwise says why not and goes back to what it had.
class FakeWifiPump extends FakePump implements WifiSetupLink {
  FakeWifiPump({super.clock});

  /// The networks in the air around the pump, strongest first, each with
  /// its password. An empty password is an open network.
  final around = <String, String>{
    'Home': 'correct-horse',
    'Neighbour': 'something-else',
    'Cafe': '',
  };

  /// The network the pump belongs to.
  String? joined;
  String? _trying;
  String? _tryingWith;
  int _failure = 0;
  int _asksLeft = 0;

  /// Set to make the first attempt at any network fail for no good reason.
  bool flaky = false;

  /// Every Wi-Fi request made, in order.
  final wifiRequests = <String>[];

  PumpWifi get _state => PumpWifi(
    state: _trying != null
        ? 'joining'
        : joined != null
        ? 'online'
        : 'idle',
    ssid: Uint8List.fromList(utf8.encode(_trying ?? joined ?? '')),
    address: _trying == null && joined != null ? '192.168.1.50' : null,
    failure: _failure,
  );

  void _settle() {
    final name = _trying!;
    _trying = null;
    if (flaky) {
      flaky = false;
      _failure = 203;
    } else if (!around.containsKey(name)) {
      _failure = 201;
    } else if (around[name] != _tryingWith) {
      _failure = 15;
    } else {
      joined = name;
    }
  }

  @override
  Future<PumpWifi> wifi() async {
    wifiRequests.add('wifi');
    if (_trying != null && --_asksLeft <= 0) _settle();
    return _state;
  }

  @override
  Future<List<WifiNetwork>> networks() async {
    wifiRequests.add('networks');
    var rssi = -48;
    return [
      for (final entry in around.entries)
        WifiNetwork(
          ssid: Uint8List.fromList(utf8.encode(entry.key)),
          rssi: rssi -= 12,
          open: entry.value.isEmpty,
        ),
    ];
  }

  @override
  Future<PumpWifi> joinWifi(List<int> ssid, String password) async {
    wifiRequests.add('join ${utf8.decode(ssid)}');
    _trying = utf8.decode(ssid);
    _tryingWith = password;
    _failure = 0;
    _asksLeft = 2;
    return _state;
  }

  @override
  Future<PumpWifi> forgetWifi() async {
    wifiRequests.add('forget');
    joined = null;
    _trying = null;
    _failure = 0;
    return _state;
  }
}

void main() {
  group('over Bluetooth', () {
    final packets = <Uint8List>[];
    var scanAsks = 0;
    late BlePumpLink link;

    setUp(() {
      packets.clear();
      scanAsks = 0;
      link = BlePumpLink(
        address: 'ble://fixture',
        scanPoll: const Duration(milliseconds: 1),
        write: (data) async => packets.add(data),
        disconnect: () async {},
        read: () async {
          final packet = ByteData.sublistView(packets.last);
          final op = packet.getUint8(0);
          final Object body;
          switch (op) {
            case 11:
              body = {'busy': true};
            case 12:
              final from = packet.getUint32(5, Endian.little);
              final names = ['Home', 'Neighbour', 'Café', 'Garage', 'Attic'];
              body = scanAsks++ == 0
                  ? {'busy': true}
                  : {
                      'n': names.length,
                      'aps': [
                        for (
                          var i = from;
                          i < names.length && i < from + 4;
                          i++
                        )
                          [_hex(names[i]), -50 - 6 * i, i == 2 ? 1 : 0],
                      ],
                    };
            case 14:
              body = {
                'wifi': 'idle',
                'ssid': '',
                'ip': null,
                'rssi': null,
                'fail': 0,
              };
            default:
              body = {
                'wifi': op == 13 ? 'joining' : 'online',
                'ssid': _hex('Home'),
                'ip': op == 13 ? null : '192.168.1.50',
                'rssi': op == 13 ? null : -57,
                'fail': 0,
              };
          }
          return Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'tag': packet.getUint32(1, Endian.little),
                'body': body,
              }),
            ),
          );
        },
      );
    });

    test('reads where the pump stands with the home network', () async {
      final wifi = await link.wifi();
      expect(wifi.configured, true);
      expect(wifi.online, true);
      expect(wifi.name, 'Home');
      expect(wifi.address, '192.168.1.50');
      expect(wifi.rssi, -57);
      expect(packets.single.length, 17);
      expect(packets.single.first, 10);
    });

    test('waits for the scan and collects the list page by page', () async {
      final networks = await link.networks();
      expect(networks.map((network) => network.name), [
        'Home',
        'Neighbour',
        'Café',
        'Garage',
        'Attic',
      ]);
      expect(networks.map((network) => network.open), [
        false,
        false,
        true,
        false,
        false,
      ]);
      expect(networks.first.rssi, -50);
      // Start the scan, ask once too early, then one request per page.
      expect(packets.map((packet) => packet.first), [11, 12, 12, 12]);
      expect(
        packets
            .skip(1)
            .map(
              (packet) =>
                  ByteData.sublistView(packet).getUint32(5, Endian.little),
            ),
        [0, 0, 4],
      );
    });

    test(
      'sends a network as its name and password, each with its length',
      () async {
        final wifi = await link.joinWifi(utf8.encode('Home'), 'correct-horse');
        expect(wifi.state, 'joining');
        final packet = packets.single;
        expect(packet.first, 13);
        expect(packet.sublist(5), [
          4,
          ...utf8.encode('Home'),
          13,
          ...utf8.encode('correct-horse'),
        ]);
      },
    );

    test('sends an open network with an empty password', () async {
      await link.joinWifi(utf8.encode('Café'), '');
      expect(packets.single.sublist(5), [5, ...utf8.encode('Café'), 0]);
    });

    test('never sends a name or password the pump could not take', () async {
      await expectLater(
        link.joinWifi(List.filled(33, 0x41), 'correct-horse'),
        throwsA(isA<PumpRefused>()),
      );
      await expectLater(
        link.joinWifi(utf8.encode('Home'), 'x' * 65),
        throwsA(isA<PumpRefused>()),
      );
      expect(packets, isEmpty);
    });

    test('asks the pump to forget its network', () async {
      final wifi = await link.forgetWifi();
      expect(wifi.configured, false);
      expect(packets.single.first, 14);
    });
  });

  test('tells a wrong password from a network out of reach', () {
    expect(WifiJoin.from(15), WifiJoin.wrongPassword);
    expect(WifiJoin.from(202), WifiJoin.wrongPassword);
    expect(WifiJoin.from(204), WifiJoin.wrongPassword);
    expect(WifiJoin.from(201), WifiJoin.notFound);
    expect(WifiJoin.from(210), WifiJoin.notFound);
    expect(WifiJoin.from(255), WifiJoin.failed);
  });

  group('the controller', () {
    late FakeWifiPump pump;
    late FillStore store;
    late PumpController controller;
    final now = DateTime(2026, 12, 13, 18);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      store = await FillStore.open();
      pump = FakeWifiPump(clock: () => now);
      controller = PumpController(
        store: store,
        finder: PumpFinder(
          store: store,
          fixedAddress: 'fake',
          connect: (_) => pump,
        ),
        clock: () => now,
        settleAfterStart: Duration.zero,
        settleAfterStop: Duration.zero,
        wifiJoinPoll: const Duration(milliseconds: 1),
      );
    });

    tearDown(() => controller.dispose());

    /// One round of the watch loop, and time for what it sets off.
    Future<void> round() async {
      await controller.pollOnce();
      await Future<void>.delayed(Duration.zero);
    }

    test('offers Wi-Fi once to a pump that has none', () async {
      expect(controller.wifiOffer, false);
      await round();
      expect(controller.wifi?.configured, false);
      expect(controller.wifiOffer, true);

      await controller.wifiAnswered();
      expect(controller.wifiOffer, false);
      expect(controller.canSetUpWifi, true);
      // Asked about once per link, not every second.
      await round();
      await round();
      expect(pump.wifiRequests, ['wifi']);
    });

    test(
      'does not offer Wi-Fi to a pump that is already on a network',
      () async {
        pump.joined = 'Home';
        await round();
        expect(controller.wifi?.name, 'Home');
        expect(controller.wifiOffer, false);
        // Where it is on that network is where to look for it later.
        expect(store.lastAddress, '192.168.1.50');
      },
    );

    test('does not offer Wi-Fi during a fill', () async {
      await round();
      await controller.startFill();
      expect(controller.phase, PumpPhase.filling);
      expect(controller.wifiOffer, false);
      expect(controller.canSetUpWifi, false);
    });

    test('joins a network and remembers where the pump is on it', () async {
      await round();
      final outcome = await controller.joinWifi(
        utf8.encode('Home'),
        'correct-horse',
      );
      expect(outcome, WifiJoin.joined);
      expect(controller.wifi?.online, true);
      expect(controller.wifi?.name, 'Home');
      expect(store.lastAddress, '192.168.1.50');
      // The question has been answered for good.
      expect(controller.wifiOffer, false);
      expect(store.wifiAsked, pump.deviceId);
    });

    test('reports a wrong password at once, without a second try', () async {
      await round();
      final outcome = await controller.joinWifi(
        utf8.encode('Home'),
        'wrong-one',
      );
      expect(outcome, WifiJoin.wrongPassword);
      expect(pump.wifiRequests.where((r) => r.startsWith('join')).length, 1);
      expect(controller.wifi?.configured, false);
      // Still worth asking about.
      expect(controller.wifiOffer, true);
    });

    test(
      'tries a second time when the first fails for no clear reason',
      () async {
        pump.flaky = true;
        await round();
        final outcome = await controller.joinWifi(
          utf8.encode('Home'),
          'correct-horse',
        );
        expect(outcome, WifiJoin.joined);
        expect(pump.wifiRequests.where((r) => r.startsWith('join')).length, 2);
      },
    );

    test('says so when the pump cannot find the network', () async {
      await round();
      final outcome = await controller.joinWifi(
        utf8.encode('Elsewhere'),
        'correct-horse',
      );
      expect(outcome, WifiJoin.notFound);
    });

    test('a failed change of network leaves the old one in place', () async {
      pump.joined = 'Home';
      await round();
      final outcome = await controller.joinWifi(
        utf8.encode('Neighbour'),
        'not-my-network',
      );
      expect(outcome, WifiJoin.wrongPassword);
      expect(controller.wifi?.name, 'Home');
      expect(controller.wifi?.online, true);
    });

    test('forgets the network and stops looking for the pump there', () async {
      pump.joined = 'Home';
      await round();
      expect(store.lastAddress, isNotNull);
      expect(await controller.forgetWifi(), true);
      expect(controller.wifi?.configured, false);
      expect(store.lastAddress, isNull);
    });

    test('asks again after the phone was unpaired and paired anew', () async {
      await round();
      await controller.wifiAnswered();
      await controller.unpair();
      expect(store.wifiAsked, isNull);
      controller.connect();
      await round();
      expect(controller.wifiOffer, true);
    });
  });

  group('the screen', () {
    setUpAll(() async {
      if (haveFonts) await loadFonts();
    });

    late FakeWifiPump pump;
    late FillStore store;
    late PumpController controller;
    late DateTime now;
    List<int>? here;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      store = await FillStore.open();
      now = DateTime(2026, 12, 13, 18);
      pump = FakeWifiPump(clock: () => now);
      here = utf8.encode('Home');
      controller = PumpController(
        store: store,
        finder: PumpFinder(
          store: store,
          fixedAddress: 'fake',
          connect: (_) => pump,
        ),
        clock: () => now,
        wifiJoinPoll: const Duration(milliseconds: 100),
      );
    });

    void testScreen(
      String description,
      Future<void> Function(WidgetTester tester) body,
    ) {
      // With the test font's square letters nothing fits as it does in the
      // app, so these need the real ones.
      testWidgets(skip: !haveFonts, description, (tester) async {
        tester.view.physicalSize = const Size(400, 760);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        try {
          await body(tester);
        } finally {
          controller.dispose();
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }

    Future<void> pass(WidgetTester tester, Duration time) async {
      now = now.add(time);
      await tester.pump(time);
    }

    /// Shows the app, connects to the pump and waits for the question.
    Future<void> connect(WidgetTester tester) async {
      await tester.pumpWidget(
        WaterPumpApp(
          controller: controller,
          clock: () => now,
          wifiName: () async => here,
        ),
      );
      await controller.pollOnce();
      await tester.pump();
      await pass(tester, const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }

    Finder joinButton() => find.widgetWithText(FilledButton, 'Join');

    testScreen('offers the network this Mac is on, and joins it', (
      tester,
    ) async {
      await connect(tester);
      expect(find.text('Add your pump to Wi-Fi'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('This Mac’s network'), findsOneWidget);
      expect(find.text('Neighbour'), findsNothing);
      // Nothing to send until there is a password worth sending.
      expect(tester.widget<FilledButton>(joinButton()).onPressed, isNull);

      await tester.enterText(find.byType(TextField), 'correct-horse');
      await tester.pump();
      await tester.tap(joinButton());
      await tester.pump();
      expect(find.text('Joining…'), findsOneWidget);
      await pass(tester, const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('Your pump is on “Home”.'), findsOneWidget);

      // It closes by itself, and the question does not come back.
      await pass(tester, const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsNothing);
      expect(find.text('Ready'), findsOneWidget);
      expect(pump.joined, 'Home');
      await controller.pollOnce();
      await pass(tester, const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('Add your pump to Wi-Fi'), findsNothing);

      // From then on the menu shows the network.
      await tester.tap(find.byTooltip('Pump settings'));
      await tester.pumpAndSettle();
      expect(find.text('Wi-Fi: Home'), findsOneWidget);
    });

    testScreen('says when the password is wrong, and lets it be fixed', (
      tester,
    ) async {
      await connect(tester);
      await tester.enterText(find.byType(TextField), 'wrong-password');
      await tester.pump();
      await tester.tap(joinButton());
      await tester.pump();
      await pass(tester, const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(
        find.text("That password didn't work for “Home”."),
        findsOneWidget,
      );
      expect(pump.joined, isNull);

      await tester.enterText(find.byType(TextField), 'correct-horse');
      await tester.pump();
      expect(find.textContaining("didn't work"), findsNothing);
      await tester.tap(joinButton());
      await tester.pump();
      await pass(tester, const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.text('Connected'), findsOneWidget);
      await pass(tester, const Duration(seconds: 2));
      await tester.pumpAndSettle();
    });

    testScreen('lists what the pump can see when this Mac will not say', (
      tester,
    ) async {
      here = null;
      await connect(tester);
      expect(find.text('Add your pump to Wi-Fi'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Neighbour'), findsOneWidget);
      expect(find.text('Cafe'), findsOneWidget);
      expect(find.text('Other…'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);

      // An open network needs no password.
      await tester.tap(find.text('Cafe'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(tester.widget<FilledButton>(joinButton()).onPressed, isNotNull);

      await tester.tap(find.text('Choose Another Network'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Home'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('This Mac’s network'), findsNothing);
    });

    testScreen('says so when the pump cannot see the network this Mac is on', (
      tester,
    ) async {
      here = utf8.encode('Home 5G');
      await connect(tester);
      expect(find.textContaining('can’t see “Home 5G”'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget);
    });

    testScreen('takes "Not Now" for an answer and does not ask again', (
      tester,
    ) async {
      await connect(tester);
      await tester.tap(find.text('Not Now'));
      await tester.pumpAndSettle();
      expect(find.text('Add your pump to Wi-Fi'), findsNothing);
      expect(store.wifiAsked, pump.deviceId);

      await controller.pollOnce();
      await pass(tester, const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(find.text('Add your pump to Wi-Fi'), findsNothing);

      // It is still there for the asking.
      await tester.tap(find.byTooltip('Pump settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to Wi-Fi…'));
      await tester.pumpAndSettle();
      expect(find.text('Add your pump to Wi-Fi'), findsOneWidget);
    });

    testScreen('lets the network be changed or forgotten from the menu', (
      tester,
    ) async {
      pump.joined = 'Home';
      await connect(tester);
      // Nothing to ask: the pump is on a network already.
      expect(find.text('Add your pump to Wi-Fi'), findsNothing);

      await tester.tap(find.byTooltip('Pump settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Wi-Fi: Home'));
      await tester.pumpAndSettle();
      expect(find.text('Pump Wi-Fi'), findsOneWidget);
      expect(find.text('Your pump is on “Home”.'), findsOneWidget);
      // The list, not a suggestion: it is where it should be.
      expect(find.text('Neighbour'), findsOneWidget);

      await tester.tap(find.text('Forget This Network'));
      await tester.pumpAndSettle();
      expect(pump.joined, isNull);
      expect(find.text('Add your pump to Wi-Fi'), findsOneWidget);
      expect(find.text('Forget This Network'), findsNothing);
    });
  });
}
