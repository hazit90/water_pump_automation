// Everything about this pump controller that is a choice rather than logic.
#pragma once

#include <Arduino.h>

namespace config {

inline constexpr char kFirmware[] = "pump/7";

// What this controller is called: its Bluetooth name, and the name of its own
// Wi-Fi network. Each board has its own, so two can be told apart in the app
// and in the phone's settings. Up to 26 letters, digits, spaces and . _ -
inline constexpr char kName[] = "pump-devkit";

// The board answers at http://waterpump.local on the home network.
inline constexpr char kHostname[] = "waterpump";

// Relay module input IN1. The module switches on when its input is pulled
// low, so the pin is driven open-drain: low = pump on, released = pump off.
//
// The module's VCC must come from this board's own 5 V pin (marked 5V or
// VIN), never from a supply that can stay up by itself: if the module is
// powered while the board is not, the input is pulled low through the
// unpowered chip and the relay can close.
//
// GPIO27 is the pin marked D27. It floats while the board resets and boots,
// so the relay stays off then; the pins with a boot-time job (D2, D5, D12,
// D15, TX0, RX0) and the input-only ones (D34, D35, VP, VN) must not be used.
inline constexpr uint8_t kRelayPin = 27;

// On-board blue LED, on GPIO2 (D2). Lit when the pin is high.
inline constexpr uint8_t kLedPin = LED_BUILTIN;
inline constexpr bool kLedActiveHigh = true;

// The pump never runs longer than this in one go, whatever the app does.
// The app may ask for a different limit per fill, within these bounds.
inline constexpr uint32_t kDefaultLimitS = 30 * 60;
inline constexpr uint32_t kMinLimitS = 60;
inline constexpr uint32_t kMaxLimitS = 2 * 60 * 60;

// Once the pump has been switched off, and once the board has started, the
// pump stays off for at least this long. Switching straight back on (a
// double click, a retry) is hard on the motor and on the relay contacts.
inline constexpr uint32_t kMinOffMs = 2000;

// Pairing, pump/7. The radio advertises at full power all the time, so a
// registered phone never has to wait for a cycle. While idle the controller
// still offers short enrollment windows, and only drops its transmission
// power for the proximity check itself.
inline constexpr uint32_t kPairingDiscoveryMs = 10000;
inline constexpr uint32_t kPairingWindowMs = 5000;
inline constexpr uint32_t kPairingHoldMs = 15000;
inline constexpr uint32_t kProximityMs = 2000;
inline constexpr uint32_t kPairingCooldownMs = 10000;

inline constexpr int8_t kAdvertisedPowerDbm = 9;
inline constexpr int8_t kPairingPowerDbm = -12;
// How strong a new phone's signal must be to enroll. Measured 2026-12-13 with
// an iPhone held at the DevKit: -46 to -54 dBm, so -45 never passed.
inline constexpr int8_t kNearRssiDbm = -60;
inline constexpr uint8_t kNearSamples = 3;

inline constexpr uint32_t kAfterManualStopMs = 30000;
inline constexpr uint32_t kAfterSafetyStopMs = 60000;
inline constexpr uint32_t kAfterDisconnectMs = 15000;
inline constexpr uint32_t kAfterPowerMs = 30000;

inline constexpr unsigned kMaxPhones = 8;

}  // namespace config
