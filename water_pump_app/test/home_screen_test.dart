import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:water_pump_app/app.dart';
import 'package:water_pump_app/pump/fill_store.dart';
import 'package:water_pump_app/pump/models.dart';
import 'package:water_pump_app/pump/pump_controller.dart';
import 'package:water_pump_app/pump/pump_finder.dart';
import 'package:water_pump_app/ui/tank_dial.dart';

import 'support/fake_pump.dart';

const _defaultWindow = Size(400, 760);
const _smallestWindow = Size(360, 640);

/// The fonts Flutter ships for Material apps. The test font's glyphs are
/// all squares, far wider than real letters, so with it every sentence
/// wraps onto more lines than it does in the app. Roboto is about as wide
/// as the system font the app uses on the Mac.
final _fonts = Directory(
  '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts',
);
final _haveFonts = File('${_fonts.path}/Roboto-Regular.ttf').existsSync();

/// Stands Roboto in for the Mac's system font, which tests cannot load.
Future<void> _loadFonts() async {
  final loader = FontLoader('.AppleSystemUIFont');
  for (final weight in const ['Light', 'Regular', 'Medium', 'Bold']) {
    loader.addFont(
      File('${_fonts.path}/Roboto-$weight.ttf')
          .readAsBytes()
          .then(ByteData.sublistView),
    );
  }
  await loader.load();
}

void main() {
  setUpAll(() async {
    if (_haveFonts) await _loadFonts();
  });

  late FakePump pump;
  late FillStore store;
  late PumpController controller;
  late DateTime now;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = await FillStore.open();
    now = DateTime(2026, 12, 13, 18);
    pump = FakePump(clock: () => now);
    // The real settle times, so the button behaves as it does in the app.
    controller = PumpController(
      store: store,
      finder: PumpFinder(
        store: store,
        fixedAddress: 'fake',
        connect: (_) => pump,
      ),
      clock: () => now,
    );
  });

  /// A test of the screen as it is on the Mac, in a window of [size].
  void testScreen(
    String description,
    Future<void> Function(WidgetTester tester) body, {
    Size size = _defaultWindow,
    bool needsRealFonts = false,
  }) {
    testWidgets(skip: needsRealFonts && !_haveFonts, description, (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      try {
        await body(tester);
      } finally {
        // Its timers must not outlive the test.
        controller.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  Future<void> show(WidgetTester tester) =>
      tester.pumpWidget(WaterPumpApp(controller: controller, clock: () => now));

  /// Lets [time] go by, on the clock and for every timer.
  Future<void> pass(WidgetTester tester, Duration time) async {
    now = now.add(time);
    await tester.pump(time);
  }

  /// One round of the watch loop, and the frame that shows its result.
  Future<void> poll(WidgetTester tester) async {
    await controller.pollOnce();
    await tester.pump();
  }

  FilledButton button(WidgetTester tester) =>
      tester.widget<FilledButton>(find.byType(FilledButton));

  String buttonLabel(WidgetTester tester) => tester
      .widget<Text>(
        find.descendant(
          of: find.byType(FilledButton),
          matching: find.byType(Text),
        ),
      )
      .data!;

  PopupMenuButton<Duration> limitMenu(WidgetTester tester) =>
      tester.widget(find.byType(PopupMenuButton<Duration>));

  Color? colorOf(WidgetTester tester, String text) =>
      tester.widget<Text>(find.text(text)).style?.color;

  int historyRows(WidgetTester tester) => find
      .descendant(
        of: find.byType(DecoratedBox),
        matching: find.textContaining(RegExp(r'^\d+ (min|h|s)')),
      )
      .evaluate()
      .length;

  testScreen('waits for the pump, then offers to start', (tester) async {
    await show(tester);
    expect(find.text('Looking for the pump'), findsOneWidget);
    expect(
      find.text("Searching nearby over Bluetooth and Wi-Fi."),
      findsOneWidget,
    );
    expect(button(tester).onPressed, isNull);

    await poll(tester);
    expect(find.text('Ready'), findsOneWidget);
    expect(find.text('It stops by itself after 30 min.'), findsOneWidget);
    expect(find.text('Recent fills'), findsNothing);
    expect(buttonLabel(tester), 'Start filling');
    expect(button(tester).onPressed, isNotNull);
  });

  testScreen('can disconnect and connect again', (tester) async {
    await show(tester);
    await poll(tester);
    expect(find.text('Ready'), findsOneWidget);

    await tester.tap(find.byTooltip('Pump settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();

    expect(find.text('Disconnected'), findsOneWidget);
    expect(find.text('Connect'), findsOneWidget);
    expect(pump.closed, isTrue);

    await tester.tap(find.text('Connect'));
    await tester.pump();
    await poll(tester);
    expect(find.text('Ready'), findsOneWidget);
  });

  testScreen('can unpair and pair again', (tester) async {
    await show(tester);
    await poll(tester);

    await tester.tap(find.byTooltip('Pump settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unpair this phone'));
    await tester.pumpAndSettle();
    expect(find.text('Unpair this phone?'), findsOneWidget);

    await tester.tap(find.text('Unpair'));
    await tester.pumpAndSettle();

    expect(find.text('Not paired'), findsOneWidget);
    expect(find.text('Pair this phone'), findsOneWidget);
    expect(store.pumpId, isNull);
    expect(controller.paired, isFalse);
  });

  testScreen('a whole fill, start to stop', (tester) async {
    await show(tester);
    await poll(tester);

    await tester.tap(find.text('Start filling'));
    await tester.pump();
    expect(pump.running, isTrue);
    expect(find.text('Filling'), findsOneWidget);
    expect(find.text('0:00'), findsOneWidget);
    expect(find.text('Stops by itself after 30 min.'), findsOneWidget);

    // The clock runs on its own between answers from the pump.
    await pass(tester, const Duration(seconds: 5));
    expect(find.text('0:05'), findsOneWidget);

    pump.elapsed = const Duration(minutes: 12, seconds: 34);
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await pass(tester, const Duration(seconds: 3));
    expect(pump.running, isFalse);
    expect(find.text('Filled for 12 min 34 s'), findsOneWidget);
    expect(find.text('The pump is off.'), findsOneWidget);
    expect(find.text('Recent fills'), findsOneWidget);
    expect(find.text('Today, 18:00'), findsOneWidget);
    expect(find.text('Start filling'), findsOneWidget);

    // A minute on, it has nothing more to announce.
    await pass(tester, const Duration(seconds: 60));
    expect(find.text('Ready'), findsOneWidget);
  });

  testScreen('uses past fills to say how long is left', (tester) async {
    pump
      ..addPast(const Duration(minutes: 11))
      ..addPast(const Duration(minutes: 12))
      ..addPast(const Duration(minutes: 13), end: FillEnd.limit)
      ..addPast(const Duration(minutes: 13));
    await show(tester);
    await poll(tester);
    expect(find.text('A fill usually takes about 12 min.'), findsOneWidget);
    expect(find.text('safety stop'), findsOneWidget);

    await tester.tap(find.text('Start filling'));
    pump.elapsed = const Duration(minutes: 8);
    await poll(tester);
    expect(find.text('About 4 min left.'), findsOneWidget);

    pump.elapsed = const Duration(minutes: 11, seconds: 30);
    await poll(tester);
    expect(find.text('Almost full.'), findsOneWidget);

    pump.elapsed = const Duration(minutes: 14);
    await poll(tester);
    expect(find.text('Usually full by now.'), findsOneWidget);
  });

  testScreen('never promises more time than the safety limit allows', (
    tester,
  ) async {
    pump
      ..addPast(const Duration(minutes: 20))
      ..addPast(const Duration(minutes: 20))
      ..addPast(const Duration(minutes: 20));
    await controller.setSafetyLimit(const Duration(minutes: 15));
    await show(tester);
    await poll(tester);
    expect(find.text('It stops by itself after 15 min.'), findsOneWidget);
    expect(find.textContaining('usually takes'), findsNothing);

    await tester.tap(find.text('Start filling'));
    pump.elapsed = const Duration(minutes: 14);
    await poll(tester);
    expect(find.text('Stops by itself after 15 min.'), findsOneWidget);
    expect(find.textContaining('left'), findsNothing);
  });

  testScreen('writes long limits as a length of time, not a clock', (
    tester,
  ) async {
    await controller.setSafetyLimit(const Duration(minutes: 90));
    await show(tester);
    await poll(tester);
    expect(find.text('It stops by itself after 1 h 30 min.'), findsOneWidget);

    await tester.tap(find.text('Start filling'));
    await tester.pump();
    expect(find.text('Stops by itself after 1 h 30 min.'), findsOneWidget);
    expect(find.textContaining('1:30:00'), findsNothing);
  });

  group('double clicks', () {
    testScreen('a second click on Stop does not start the pump again', (
      tester,
    ) async {
      await show(tester);
      await poll(tester);
      await tester.tap(find.text('Start filling'));
      await pass(tester, const Duration(seconds: 10));

      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      expect(pump.running, isFalse);
      // The button already reads "Start filling", but is not live yet.
      expect(buttonLabel(tester), 'Start filling');
      expect(button(tester).onPressed, isNull);
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await pass(tester, const Duration(milliseconds: 300));
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await tester.pump();
      expect(pump.running, isFalse);
      expect(pump.requests.where((r) => r.startsWith('start')), hasLength(1));

      await pass(tester, const Duration(milliseconds: 2200));
      expect(button(tester).onPressed, isNotNull);
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      expect(pump.running, isTrue);
    });

    testScreen('a second click on Start does not stop the pump', (
      tester,
    ) async {
      await show(tester);
      await poll(tester);

      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      expect(pump.running, isTrue);
      expect(buttonLabel(tester), 'Stop');
      expect(button(tester).onPressed, isNull);
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await pass(tester, const Duration(milliseconds: 300));
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await tester.pump();
      expect(pump.running, isTrue);
      expect(pump.requests, isNot(contains(startsWith('stop'))));

      await pass(tester, const Duration(milliseconds: 300));
      expect(button(tester).onPressed, isNotNull);
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      expect(pump.running, isFalse);
    });
  });

  group('a start', () {
    testScreen('with no answer is checked, not called a failure', (
      tester,
    ) async {
      await show(tester);
      await poll(tester);
      pump.reachable = false;
      await tester.tap(find.text('Start filling'));
      await tester.pump();

      expect(buttonLabel(tester), 'Starting…');
      expect(button(tester).onPressed, isNull);
      expect(find.text('Checking with the pump.'), findsOneWidget);
      expect(limitMenu(tester).enabled, isFalse);

      pump.reachable = true;
      await pass(tester, const Duration(seconds: 7));
      await poll(tester);
      expect(buttonLabel(tester), 'Start filling');
      expect(button(tester).onPressed, isNotNull);
      const problem = "The pump didn't start. Try again.";
      expect(find.text(problem), findsOneWidget);
      expect(
        colorOf(tester, problem),
        Theme.of(tester.element(find.text(problem))).colorScheme.error,
      );
      expect(limitMenu(tester).enabled, isTrue);

      // The message does not outstay its welcome.
      await pass(tester, const Duration(seconds: 8));
      expect(find.text(problem), findsNothing);
      expect(find.text('It stops by itself after 30 min.'), findsOneWidget);
    });

    testScreen('the pump turns down is reported as that', (tester) async {
      await show(tester);
      await poll(tester);
      pump.reboot();
      await pass(tester, const Duration(seconds: 3));
      await tester.tap(find.text('Start filling'));
      await tester.pump();

      expect(pump.running, isFalse);
      expect(
        find.text("The pump isn't ready yet. Try again in a moment."),
        findsOneWidget,
      );
      expect(buttonLabel(tester), 'Start filling');

      await tester.tap(find.text('Start filling'));
      await tester.pump();
      expect(pump.running, isTrue);
      expect(find.textContaining("isn't ready"), findsNothing);
    });

    testScreen('of unknown outcome is admitted while the pump is lost', (
      tester,
    ) async {
      await controller.setSafetyLimit(const Duration(minutes: 45));
      await show(tester);
      await poll(tester);
      pump.loseReplies = 1;
      await tester.tap(find.text('Start filling'));
      await tester.pump();
      pump.reachable = false;
      for (var i = 0; i < 3; i++) {
        await poll(tester);
      }

      expect(find.text('Looking for the pump'), findsOneWidget);
      expect(
        find.text(
          "Can't tell whether the pump started. "
          'If it did, it stops by itself after 45 min.',
        ),
        findsOneWidget,
      );
      expect(buttonLabel(tester), 'Start filling');
      expect(button(tester).onPressed, isNull);
      expect(limitMenu(tester).enabled, isFalse);

      pump
        ..reachable = true
        ..elapsed = const Duration(minutes: 1);
      await pass(tester, const Duration(minutes: 1));
      await poll(tester);
      expect(find.text('Filling'), findsOneWidget);
      expect(find.text('1:00'), findsOneWidget);
    });
  });

  group('a stop', () {
    testScreen('that cannot be delivered keeps trying and says so', (
      tester,
    ) async {
      await show(tester);
      await poll(tester);
      await tester.tap(find.text('Start filling'));
      await pass(tester, const Duration(minutes: 13));
      pump
        ..elapsed = const Duration(minutes: 13)
        ..reachable = false;

      await tester.tap(find.text('Stop'));
      await tester.pump();
      expect(find.text('Stopping'), findsOneWidget);
      expect(buttonLabel(tester), 'Stopping…');
      expect(button(tester).onPressed, isNull);
      expect(
        find.text(
          "Can't reach the pump to stop it. Still trying. "
          'If it keeps running, it stops by itself within 17 min.',
        ),
        findsOneWidget,
      );

      // Even with contact lost, these words stay.
      for (var i = 0; i < 3; i++) {
        await poll(tester);
      }
      expect(controller.contactLost, isTrue);
      expect(find.text('Stopping'), findsOneWidget);
      expect(find.text('Lost contact with the pump'), findsNothing);
      expect(buttonLabel(tester), 'Stopping…');

      pump.reachable = true;
      await pass(tester, const Duration(seconds: 2));
      await poll(tester);
      expect(pump.running, isFalse);
      expect(find.text('Filled for 13 min'), findsOneWidget);
      expect(find.text('The pump is off.'), findsOneWidget);
      expect(buttonLabel(tester), 'Start filling');
      expect(find.textContaining("Can't reach"), findsNothing);
    });
  });

  testScreen('says so when the pump goes quiet mid-fill', (tester) async {
    final semantics = tester.ensureSemantics();
    await show(tester);
    await poll(tester);
    await controller.startFill();
    await pass(tester, const Duration(minutes: 8, seconds: 20));
    pump.elapsed = const Duration(minutes: 8, seconds: 20);
    await poll(tester);
    final liveColor = colorOf(tester, '8:20');
    expect(tester.widget<TankDial>(find.byType(TankDial)).flowing, isTrue);

    pump.reachable = false;
    for (var i = 0; i < 3; i++) {
      await poll(tester);
    }

    expect(find.text('Lost contact with the pump'), findsOneWidget);
    expect(
      find.text('If it is still running, it stops by itself within 22 min.'),
      findsOneWidget,
    );
    expect(button(tester).onPressed, isNull);
    expect(buttonLabel(tester), 'Stop');

    // The number is an estimate now, and is shown as one: it keeps
    // counting, but dimmed, over water that has stopped moving.
    await pass(tester, const Duration(seconds: 10));
    expect(find.text('8:30'), findsOneWidget);
    expect(colorOf(tester, '8:30'), isNot(liveColor));
    expect(tester.widget<TankDial>(find.byType(TankDial)).flowing, isFalse);
    expect(find.bySemanticsLabel('Fill time, estimated'), findsWidgets);
    semantics.dispose();
  });

  group('the end of a fill', () {
    testScreen('by the safety limit is spelled out', (tester) async {
      await show(tester);
      await poll(tester);
      await controller.startFill();
      pump.finish(FillEnd.limit);
      await pass(tester, const Duration(minutes: 30));
      await poll(tester);

      expect(find.text('Stopped by the safety limit'), findsOneWidget);
      expect(
        find.text(
          'The pump ran for 30 min. Check the tank before starting again.',
        ),
        findsOneWidget,
      );
      expect(find.text('safety stop'), findsOneWidget);

      // It stays until the next fill; there is nobody to have seen it.
      await pass(tester, const Duration(hours: 2));
      await poll(tester);
      expect(find.text('Stopped by the safety limit'), findsOneWidget);
    });

    testScreen('by a power cut is spelled out', (tester) async {
      await show(tester);
      await poll(tester);
      await controller.startFill();
      pump
        ..elapsed = const Duration(minutes: 4)
        ..reboot();
      await pass(tester, const Duration(seconds: 30));
      await poll(tester);

      expect(find.text('The pump lost power'), findsOneWidget);
      expect(
        find.text('It is off now, and stays off until you start it.'),
        findsOneWidget,
      );
      expect(find.text('power cut'), findsOneWidget);
    });

    testScreen('while out of contact is told when the pump is back', (
      tester,
    ) async {
      await show(tester);
      await poll(tester);
      await controller.startFill();
      pump.reachable = false;
      await pass(tester, const Duration(minutes: 40));
      for (var i = 0; i < 3; i++) {
        await poll(tester);
      }
      expect(find.text('Looking for the pump'), findsOneWidget);

      pump
        ..finish(FillEnd.limit)
        ..reachable = true;
      await poll(tester);
      expect(find.text('Stopped by the safety limit'), findsOneWidget);
    });
  });

  group('while searching', () {
    testScreen('turns to a checklist after a while', (tester) async {
      pump.reachable = false;
      await show(tester);
      await poll(tester);
      await pass(tester, const Duration(seconds: 15));
      await poll(tester);

      expect(find.text('Looking for the pump'), findsOneWidget);
      expect(
        find.text(
          'Turn on Bluetooth and allow Water Pump in System Settings > Privacy & Security > Bluetooth.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testScreen('offers a different pump controller that answers', (
      tester,
    ) async {
      pump.addPast(const Duration(minutes: 11));
      await show(tester);
      await poll(tester);
      expect(historyRows(tester), 1);

      pump.reachable = false;
      for (var i = 0; i < 3; i++) {
        await poll(tester);
      }
      pump = FakePump(deviceId: 'pump-b', clock: () => now)
        ..addPast(const Duration(minutes: 50))
        ..addPast(const Duration(minutes: 51));
      await poll(tester);

      expect(find.text('Looking for the pump'), findsOneWidget);
      expect(
        find.text('A different pump controller answered on this network.'),
        findsOneWidget,
      );
      expect(button(tester).onPressed, isNull);

      await tester.tap(find.text('Use that one'));
      await tester.pump();
      expect(find.text('Ready'), findsOneWidget);
      expect(find.text('Use that one'), findsNothing);
      expect(find.text('50 min'), findsOneWidget);
      expect(find.text('11 min'), findsNothing);
      expect(historyRows(tester), 2);
    });
  });

  testScreen('lists a fill with no recorded time first, without a date', (
    tester,
  ) async {
    pump
      ..addPast(const Duration(minutes: 11))
      ..addPast(const Duration(minutes: 12))
      ..addPast(const Duration(minutes: 5), untimed: true);
    await show(tester);
    await poll(tester);

    final untimed = tester.getTopLeft(find.text('Time not recorded'));
    final dated = tester.getTopLeft(find.text('Thu 3 Dec, 00:00'));
    expect(untimed.dy, lessThan(dated.dy));
  });

  group('the safety limit', () {
    testScreen('can be changed between fills', (tester) async {
      await show(tester);
      await poll(tester);

      await tester.tap(find.text('Safety stop after 30 min'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('45 min').last);
      await tester.pumpAndSettle();

      expect(find.text('Safety stop after 45 min'), findsOneWidget);
      await tester.tap(find.text('Start filling'));
      await tester.pump();
      expect(pump.limit, const Duration(minutes: 45));
    });

    testScreen('cannot be changed during a fill', (tester) async {
      await show(tester);
      await poll(tester);
      expect(limitMenu(tester).enabled, isTrue);

      await tester.tap(find.text('Start filling'));
      await pass(tester, const Duration(seconds: 2));
      expect(limitMenu(tester).enabled, isFalse);
      await tester.tap(
        find.text('Safety stop after 30 min'),
        warnIfMissed: false,
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('45 min'), findsNothing);

      await tester.tap(find.text('Stop'));
      await tester.pump();
      expect(limitMenu(tester).enabled, isTrue);
    });
  });

  group('for a screen reader', () {
    testScreen('the dial says what its number is', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester);
      expect(find.bySemanticsLabel('Looking for the pump'), findsWidgets);

      await poll(tester);
      await controller.startFill();
      pump.elapsed = const Duration(minutes: 12, seconds: 34);
      await poll(tester);

      final dial = tester.getSemantics(
        find.bySemanticsLabel('Fill time').first,
      );
      expect(dial.value, '12 min 34 s');
      handle.dispose();
    });

    testScreen('changes under the dial are announced', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester);
      await poll(tester);

      expect(
        tester.getSemantics(find.text('Ready')),
        isSemantics(
          isLiveRegion: true,
          label: 'Ready\nIt stops by itself after 30 min.',
        ),
      );
      handle.dispose();
    });
  });

  group('fits the window', () {
    Future<void> enter(WidgetTester tester, String state) async {
      for (final minutes in [11, 12, 13, 14]) {
        pump.addPast(Duration(minutes: minutes));
      }
      await show(tester);
      await poll(tester);
      switch (state) {
        case 'searching':
          pump.reachable = false;
          for (var i = 0; i < 3; i++) {
            await poll(tester);
          }
        case 'filling':
          await controller.startFill();
        case 'safety stop':
          await controller.startFill();
          pump.finish(FillEnd.limit);
          await pass(tester, const Duration(minutes: 30));
          await poll(tester);
      }
      await tester.pump();
    }

    const headlines = {
      'searching': 'Looking for the pump',
      'ready': 'Ready',
      'filling': 'Filling',
      'safety stop': 'Stopped by the safety limit',
    };

    for (final size in const [
      _smallestWindow,
      _defaultWindow,
      Size(800, 640),
    ]) {
      for (final state in headlines.keys) {
        testScreen(
          'at ${size.width.round()}x${size.height.round()} when $state',
          (tester) async {
            await enter(tester, state);

            expect(tester.takeException(), isNull);
            expect(find.text(headlines[state]!), findsOneWidget);
            expect(controller.history.length, greaterThanOrEqualTo(4));

            final window = Offset.zero & size;
            for (final control in [
              find.byType(FilledButton),
              find.byType(PopupMenuButton<Duration>),
            ]) {
              final rect = tester.getRect(control);
              expect(
                window.contains(rect.topLeft) &&
                    window.contains(rect.bottomRight - const Offset(1, 1)),
                isTrue,
                reason: '$control at $rect is not inside $window',
              );
            }
            // Nothing to scroll to, either.
            final page = tester.state<ScrollableState>(
              find.byType(Scrollable).first,
            );
            expect(page.position.maxScrollExtent, 0);
          },
          size: size,
          needsRealFonts: true,
        );
      }
    }

    testScreen('shows as many recent fills as there is room for', (
      tester,
    ) async {
      await enter(tester, 'ready');
      expect(historyRows(tester), 4);
    }, needsRealFonts: true);

    testScreen(
      'shows fewer recent fills in the smallest window',
      (tester) async {
        await enter(tester, 'ready');
        expect(historyRows(tester), 1);
      },
      size: _smallestWindow,
      needsRealFonts: true,
    );

    testScreen('scrolls instead of overflowing when even that is not enough', (
      tester,
    ) async {
      await enter(tester, 'searching');
      await pass(tester, const Duration(seconds: 20));
      await poll(tester);

      expect(find.textContaining('Privacy & Security'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(historyRows(tester), 0);
      final page = tester.state<ScrollableState>(find.byType(Scrollable).first);
      expect(page.position.maxScrollExtent, greaterThan(0));

      // The controls are there to scroll to.
      await tester.scrollUntilVisible(
        find.byType(PopupMenuButton<Duration>),
        50,
      );
      expect(tester.takeException(), isNull);
    }, size: const Size(360, 400));
  });
}
