#include "console.h"
#include "direct.h"

#include <Arduino.h>

#include "link_test.h"
#include "parse.h"
#include "pump.h"
#include "report.h"
#include "wifi_link.h"

namespace console {
namespace {

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

bool hexDecode(const String &hex, String &out) {
  if (hex.length() % 2) return false;
  out = "";
  for (size_t i = 0; i < hex.length(); i += 2) {
    const int high = hexNibble(hex[i]);
    const int low = hexNibble(hex[i + 1]);
    if (high < 0 || low < 0) return false;
    out += static_cast<char>(high << 4 | low);
  }
  return true;
}

void printError(const char *message) {
  Serial.printf("{\"t\":\"err\",\"msg\":\"%s\"}\n", message);
}

// Reads the optional number after a command into `out`; nothing there leaves
// `out` alone. False if something is there that is not a number.
bool numberOrNothing(const String &text, uint32_t &out) {
  return text.isEmpty() || parseNumber(text, out);
}

void handle(String line) {
  line.trim();
  if (line.isEmpty()) return;

  // Split into the command word and whatever follows it.
  const int gap = line.indexOf(' ');
  const String command = gap < 0 ? line : line.substring(0, gap);
  String rest = gap < 0 ? String() : line.substring(gap + 1);
  rest.trim();

  if (command == "pairing") {
    direct::pairingInfo();
  } else if (command == "hello") {
    Serial.println(report::hello());
  } else if (command == "scan") {
    wifi_link::printScan();
  } else if (command == "join" || command == "wifi-try") {
    const int split = rest.indexOf(' ');
    String ssid;
    String pass;
    const bool ok = hexDecode(split < 0 ? rest : rest.substring(0, split), ssid) &&
                    hexDecode(split < 0 ? String() : rest.substring(split + 1), pass);
    if (!ok || ssid.isEmpty()) {
      printError("bad join command");
      return;
    }
    if (command == "join") {
      wifi_link::join(ssid, pass);
    } else {
      // The way the app sets up Wi-Fi: kept only if it works.
      wifi_link::tryJoin(ssid, pass);
      Serial.println(wifi_link::setupJson());
    }
  } else if (command == "wifi") {
    Serial.println(wifi_link::setupJson());
  } else if (command == "wifi-scan") {
    // Starts looking and answers at once; "wifi-list" has the result.
    wifi_link::scanStart();
    Serial.println(wifi_link::scanJson(0, 16));
  } else if (command == "wifi-list") {
    Serial.println(wifi_link::scanJson(0, 16));
  } else if (command == "forget") {
    wifi_link::forget();
    Serial.println(report::hello());
  } else if (command == "measure") {
    link_test::keepAlive();
  } else if (command == "status") {
    Serial.println(report::status());
  } else if (command == "start") {
    uint32_t limit = 0;  // 0 asks for the default limit
    if (!numberOrNothing(rest, limit)) {
      printError("bad number");
      return;
    }
    pump::start(0, limit);  // if it is refused, the status says the pump is off
    Serial.println(report::status());
  } else if (command == "stop") {
    pump::stop();
    Serial.println(report::status());
  } else if (command == "sessions") {
    uint32_t after = 0;
    if (!numberOrNothing(rest, after)) {
      printError("bad number");
      return;
    }
    Serial.println(report::sessions(after));
  } else if (command == "clear-log") {
    if (pump::clearLog()) {
      Serial.println(report::status());
    } else {
      printError("stop the pump first");
    }
  } else {
    printError("unknown command");
  }
}

}  // namespace

void begin() { Serial.begin(115200); }

void poll() {
  static String line;
  while (Serial.available()) {
    const char c = Serial.read();
    // Either character ends a line. The second half of a CR LF pair then
    // ends an empty line, which is skipped.
    if (c == '\n' || c == '\r') {
      if (line.length()) handle(line);
      line = "";
    } else if (line.length() < 300) {
      line += c;
    }
  }
}

}  // namespace console
