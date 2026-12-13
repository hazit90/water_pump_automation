// Keeps the board on the home network: remembers the credentials, joins, and
// keeps retrying whenever the link drops. Progress goes to the USB console as
// JSON lines ("link" and "heard" messages).
#pragma once

#include <Arduino.h>

namespace wifi_link {

enum class State { Idle, Joining, Online };

void begin();
void poll();

State state();
const char *stateName();
const String &ssid();

void join(const String &ssid, const String &pass);
void forget();

// Lists the networks the board can hear, as one "scan" message.
void printScan();

// The signal strength of the link as JSON: a negative number of dBm, or null
// when there is no link to measure.
String rssiJson();

}  // namespace wifi_link
