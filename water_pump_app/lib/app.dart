import 'package:material_ui/material_ui.dart';

import 'pump/home_wifi.dart';
import 'pump/pump_controller.dart';
import 'ui/home_screen.dart';

class WaterPumpApp extends StatelessWidget {
  const WaterPumpApp({
    super.key,
    required this.controller,
    this.clock,
    this.wifiName = currentWifiName,
  });

  final PumpController controller;

  /// Says which Wi-Fi network this device is on, if not the system (for
  /// tests).
  final WifiNameLookup wifiName;

  /// The current time, if not the system's (for tests).
  final DateTime Function()? clock;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Water Pump',
      debugShowCheckedModeBanner: false,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      home: HomeScreen(
        controller: controller,
        clock: clock,
        wifiName: wifiName,
      ),
    );
  }
}

ThemeData _theme(Brightness brightness) {
  final light = brightness == Brightness.light;
  return ThemeData(
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFF0A84FF),
      brightness: brightness,
      primary: light ? const Color(0xFF007AFF) : const Color(0xFF0A84FF),
      onPrimary: Colors.white,
      surface: light ? const Color(0xFFF7F7F9) : const Color(0xFF1C1C1E),
    ),
  );
}
