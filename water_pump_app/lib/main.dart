import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'pump/enrollment.dart';
import 'pump/pump_link.dart';
import 'pump/ios_hotspot.dart';
import 'pump/ble_link.dart';
import 'pump/fill_store.dart';
import 'pump/pump_controller.dart';
import 'pump/pump_finder.dart';

/// For development: talk to this address instead of searching, e.g. the
/// simulator from tools/fake_pump.py.
///
///     flutter run -d macos --dart-define=PUMP_HOST=localhost:8765
const _fixedAddress = String.fromEnvironment('PUMP_HOST');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // What is learned from a simulator is kept apart from the real pump's.
  final store = await FillStore.open(
    namespace: _fixedAddress.isEmpty ? '' : 'dev.',
  );
  const bleOnly = bool.fromEnvironment('BLE_ONLY');
  final hotspot = Platform.isIOS && _fixedAddress.isEmpty && !bleOnly
      ? IosHotspot()
      : null;
  await hotspot?.restore(store);
  final keys = Enrollment();
  if (_fixedAddress.isEmpty) {
    try {
      await keys.load(store.pumpId);
    } catch (_) {
      /* retry on BLE */
    }
  }
  final controller = PumpController(
    store: store,
    enrollment: keys,
    finder: PumpFinder(
      connect: _fixedAddress.isEmpty
          ? (address) => HttpPumpLink(address, enrollment: keys)
          : null,
      includeAccessPoint: true,
      hotspot: hotspot,
      bluetooth: _fixedAddress.isEmpty
          ? (id) => discoverPump(
              id,
              rememberedName: store.pumpName,
              enrollment: keys,
              progress: hotspot?.progress,
              choose: hotspot?.choose,
              failed: hotspot?.report,
              named: store.setPumpName,
            )
          : null,
      bleOnly: bleOnly,
      store: store,
      fixedAddress: _fixedAddress.isEmpty ? null : _fixedAddress,
    ),
  )..begin();
  runApp(WaterPumpApp(controller: controller));
}
