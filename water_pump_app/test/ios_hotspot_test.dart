import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:water_pump_app/app.dart';
import 'package:water_pump_app/pump/ble_link.dart';
import 'package:water_pump_app/pump/fill_store.dart';
import 'package:water_pump_app/pump/ios_hotspot.dart';
import 'package:water_pump_app/pump/pump_controller.dart';
import 'package:water_pump_app/pump/pump_finder.dart';

import 'support/fake_pump.dart';

const id = '64e8334b5d40';

class Paired extends FakePump implements WifiKeySource {
  Paired() : super(deviceId: id, address: 'ble://fixture');
  @override
  Future<String> readWifiKey() async => 'ABCD2345EFGH6789';
}

class FlakyKey extends Paired {
  int reads = 0;
  @override
  Future<String> readWifiKey() async {
    if (++reads == 1) throw StateError('Temporary read error');
    return super.readWifiKey();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late IosHotspot hotspot;
  late FillStore store;
  late List<MethodCall> calls;
  late String reply;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await FillStore.open();
    hotspot = IosHotspot(retryDelay: Duration.zero);
    calls = [];
    reply = 'applied';
    messenger.setMockMethodCallHandler(hotspot.channel, (call) async {
      calls.add(call);
      return call.method == 'save' ? true : reply;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(hotspot.channel, null));

  test('provisions over BLE, joins by ID, waits for DHCP and rejects another board', () async {
    final ble = Paired();
    var nearby = true;
    final wrong = FakePump(deviceId: '3076f592073c');
    final right = FakePump(deviceId: id);
    var probes = 0;
    final finder = PumpFinder(
      store: store,
      hotspot: hotspot,
      bluetooth: (_) async => nearby ? ble : null,
      connect: (address) {
        expect(address, '192.168.4.1');
        probes++;
        if (probes == 1) return FakePump()..reachable = false;
        return probes == 2 ? wrong : right;
      },
    );
    expect(await finder.find(), same(ble));
    expect(calls.single.method, 'save');
    expect(calls.single.arguments, {'id': id, 'key': 'ABCD2345EFGH6789'});
    expect(store.pumpId, id);
    expect(hotspot.backupId, id);
    nearby = false;
    expect(await finder.find(), same(right));
    expect(calls.last.method, 'join');
    expect(calls.last.arguments, {'id': id});
    expect(wrong.closed, isTrue);
    expect(wrong.requests, ['status']);
    expect(hotspot.value, HotspotState.connected);
  });

  test(
    'no prompt before pairing, no repeated consent request after denial',
    () async {
      FakePump offline() => FakePump()..reachable = false;
      expect(await hotspot.fallback(null, offline), isNull);
      expect(calls, isEmpty);
      reply = 'declined';
      await hotspot.fallback(id, offline);
      await hotspot.fallback(id, offline);
      expect(calls.length, 1);
      expect(hotspot.canRetry, isTrue);
      hotspot.retry();
      await hotspot.fallback(id, offline);
      expect(calls.length, 2);
    },
  );

  test('an unconfirmed Stop on BLE follows its fill to Wi-Fi without a second Start', () async {
    final ble = Paired();
    final wifi = FakePump(deviceId: id, address: PumpFinder.directHost);
    final controller = PumpController(
      store: store,
      settleAfterStart: Duration.zero,
      settleAfterStop: Duration.zero,
      finder: PumpFinder(
        store: store,
        hotspot: hotspot,
        bluetooth: (_) async => ble.reachable ? ble : null,
        connect: (_) => wifi,
      ),
    );
    addTearDown(controller.dispose);
    await controller.pollOnce();
    await controller.startFill();
    expect(controller.usingBle, isTrue);
    wifi.running = true;
    wifi.runId = ble.runId;
    ble.reachable = false;
    await controller.stopFill();
    await controller.pollOnce();
    await controller.pollOnce();
    expect(controller.phase, PumpPhase.ready);
    expect(controller.stopping, isFalse);
    expect(wifi.requests.where((s) => s.startsWith('start')), isEmpty);
    expect(wifi.requests, contains('stop session=1'));
    expect(calls.where((c) => c.method == 'join'), isEmpty);
  });

  test('a lost Start reply is reconciled on Wi-Fi without replay', () async {
    final ble = Paired()..loseReplies = 1;
    final wifi = FakePump(deviceId: id, address: PumpFinder.directHost);
    final controller = PumpController(
      store: store,
      finder: PumpFinder(
        store: store,
        hotspot: hotspot,
        bluetooth: (_) async => ble.reachable ? ble : null,
        connect: (_) => wifi,
      ),
    );
    addTearDown(controller.dispose);
    await controller.pollOnce();
    await controller.startFill();
    expect(controller.checking, isTrue);
    wifi.running = ble.running;
    wifi.runId = ble.runId;
    ble.reachable = false;
    await controller.pollOnce();
    await controller.pollOnce();
    expect(controller.phase, PumpPhase.filling);
    expect(controller.checking, isFalse);
    expect(wifi.requests.every((r) => r == 'status'), isTrue);
    expect(ble.requests.where((r) => r.startsWith('start')), hasLength(1));
  });

  test('an inactive app can request a join again when in foreground', () async {
    FakePump offline() => FakePump()..reachable = false;
    reply = 'inactive';
    await hotspot.fallback(id, offline);
    expect(hotspot.value, HotspotState.idle);
    reply = 'missing';
    await hotspot.fallback(id, offline);
    expect(hotspot.value, HotspotState.needsPairing);
    expect(calls.length, 2);
  });

  testWidgets('chooses once between two controllers on a compact phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = PumpController(
      store: store,
      finder: PumpFinder(store: store, hotspot: hotspot),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(WaterPumpApp(controller: controller));
    final selected = hotspot.choose(['pump-devkit', 'pump-s3']);
    await tester.pump();
    await tester.tap(find.text('pump-s3'));
    await tester.pump();
    expect(await selected, 'pump-s3');
    expect(find.text('Choose your pump'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('restore only when no controller is selected', () async {
    reply = id;
    await hotspot.restore(store);
    reply = '3076f592073c';
    await hotspot.restore(store);
    expect(store.pumpId, id);
    expect(calls.single.method, 'restore');
  });

  test(
    'retry read and save, then hand off without manual enrollment',
    () async {
      final link = FlakyKey();
      var saves = 0;
      messenger.setMockMethodCallHandler(hotspot.channel, (call) async {
        calls.add(call);
        if (call.method == 'save') return ++saves == 2;
        return 'applied';
      });
      final wifi = FakePump(deviceId: id);
      var nearby = true;
      final finder = PumpFinder(
        store: store,
        hotspot: hotspot,
        bluetooth: (_) async => nearby ? link : null,
        connect: (_) => calls.last.method == 'join'
            ? wifi
            : (FakePump()..reachable = false),
      );
      expect(await finder.find(), same(link));
      expect(link.reads, 2);
      expect(hotspot.backupId, id);
      expect((await FillStore.open()).pumpId, id);
      nearby = false;
      expect(await finder.find(), same(wifi));
      expect(calls.map((c) => c.method), ['save', 'save', 'join']);
    },
  );

  test('an out-of-date Bluetooth pairing is named until the next try', () {
    expect(
      staleBluetoothPairing(
        StateError(
          'Code: unknownError, Message: Peer removed pairing information',
        ),
      ),
      isTrue,
    );
    expect(staleBluetoothPairing(StateError('Connection timed out')), isFalse);

    hotspot.choose(['pump-devkit', 'pump-s3']);
    hotspot.progress('forget:pump-devkit');
    hotspot.report(
      StateError(
        'Code: unknownError, Message: Peer removed pairing information, Details: x',
      ),
    );
    expect(hotspot.stalePairing, 'pump-devkit');
    expect(hotspot.lastError, 'Peer removed pairing information');

    hotspot.select('pump-devkit');
    expect(hotspot.stalePairing, isNull);
    expect(hotspot.lastError, isNull);
  });

  test('joins the Wi-Fi network named after the pump', () async {
    reply = 'declined';
    await hotspot.fallback(
      id,
      () => FakePump(deviceId: '3076f592073c'),
      name: 'pump-s3',
    );
    final join = calls.lastWhere((call) => call.method == 'join');
    expect(join.arguments, {'id': id, 'ssid': 'pump-s3'});
  });
}
