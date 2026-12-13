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

// Joins a network without yet giving up the one already set up. The new
// network is remembered once the board is on it; if it cannot be joined (a
// mistyped password, a network out of reach) the board goes back to what it
// had. This is how the app sets up Wi-Fi, where a typo must not cost a
// working setup.
void tryJoin(const String &ssid, const String &pass);

// Looks for networks without holding up the main loop. The result is read
// with scanJson() once scanning() is false again.
void scanStart();
bool scanning();

// Up to `count` of the networks heard by the last scan, strongest first,
// starting at number `from`: {"n":<how many in all>,"aps":[[name as hex,
// dBm, 1 if open],...]}, or {"busy":true} while a scan is running. A name
// goes as hex because it need not be text.
String scanJson(size_t from, size_t count);

// Where the board stands with the home network, for the app's setup screen:
// {"wifi":state,"ssid":name as hex,"ip":address or null,"rssi":dBm or null,
// "fail":n}. "fail" is why the last tryJoin() came to nothing: the driver's
// reason for the disconnect, 255 if the network never answered, 0 if it has
// not failed.
String setupJson();

// Lists the networks the board can hear, as one "scan" message.
void printScan();

// The signal strength of the link as JSON: a negative number of dBm, or null
// when there is no link to measure.
String rssiJson();

}  // namespace wifi_link
