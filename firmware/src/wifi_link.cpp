#include "wifi_link.h"
#include "link_test.h"

#include <ESPmDNS.h>
#include <Preferences.h>
#include <WiFi.h>

#include "config.h"
#include "json_util.h"

namespace wifi_link {
namespace {

const uint32_t kJoinTimeoutMs = 15000;

Preferences prefs;
String savedSsid;
String savedPass;
State current = State::Idle;
uint32_t joinStartedMs = 0;

// Set from the Wi-Fi event task, consumed in poll(). evLostReason is the
// driver's reason for the last disconnect since the current join began, or 0
// if there was none.
volatile bool evGotIp = false;
volatile bool evLost = false;
volatile uint8_t evLostReason = 0;

void onWiFiEvent(WiFiEvent_t event, WiFiEventInfo_t info) {
  if (event == ARDUINO_EVENT_WIFI_STA_GOT_IP) {
    evGotIp = true;
  } else if (event == ARDUINO_EVENT_WIFI_STA_DISCONNECTED) {
    const uint8_t reason = info.wifi_sta_disconnected.reason;
    // Once a loss is waiting for poll(), keep its reason: what follows is
    // only the echo of the driver's own retry.
    if (!evLost) evLostReason = reason;
    // ASSOC_LEAVE is what our own WiFi.disconnect() comes back as, so it does
    // not count as a loss here. An access point can send the same code to
    // drop us; poll() catches that by asking the driver whether it is still
    // connected.
    if (reason != WIFI_REASON_ASSOC_LEAVE) evLost = true;
  }
}

bool waiting = false;
bool joinDue = false;     // set by begin(); the first poll() starts the join
bool retrySoon = true;    // the next failure is retried at once, not after a wait
void startJoin() {
  joinDue = false;
  waiting = false;
  evGotIp = false;
  evLost = false;
  evLostReason = 0;
  current = State::Joining;
  joinStartedMs = millis();
  Serial.printf("{\"t\":\"link\",\"state\":\"joining\",\"ssid\":%s}\n", jsonQuote(savedSsid).c_str());
  WiFi.begin(savedSsid.c_str(), savedPass.length() ? savedPass.c_str() : nullptr);
}

// While offline, report whether the network can even be heard from here.
void printHeard() {
  const int found = WiFi.scanNetworks(false, false, false, 120);
  int best = -1;
  for (int i = 0; i < found; i++) {
    if (WiFi.SSID(i) == savedSsid && (best < 0 || WiFi.RSSI(i) > WiFi.RSSI(best))) best = i;
  }
  if (best >= 0) {
    Serial.printf("{\"t\":\"heard\",\"rssi\":%d,\"ch\":%d}\n", static_cast<int>(WiFi.RSSI(best)),
                  static_cast<int>(WiFi.channel(best)));
  } else {
    Serial.println("{\"t\":\"heard\",\"rssi\":null}");
  }
  WiFi.scanDelete();
}

void handleOnline() {
  current = State::Online;
  Serial.printf("{\"t\":\"link\",\"state\":\"online\",\"ip\":\"%s\",\"gw\":\"%s\",\"ch\":%d,"
                "\"bssid\":\"%s\",\"rssi\":%d,\"join_ms\":%u}\n",
                WiFi.localIP().toString().c_str(), WiFi.gatewayIP().toString().c_str(),
                static_cast<int>(WiFi.channel()), WiFi.BSSIDstr().c_str(),
                static_cast<int>(WiFi.RSSI()), static_cast<unsigned>(millis() - joinStartedMs));
  retrySoon = true;
}

uint32_t lostAt;
void handleLost(uint8_t reason) {
  Serial.printf("{\"t\":\"link\",\"state\":\"offline\",\"reason\":%u}\n", reason);
  WiFi.disconnect();  // stop any attempt in flight so the scan can run
  if (!link_test::active()) {
    current = State::Joining;
    if (retrySoon && !WiFi.softAPgetStationNum()) {
      // After the board restarts without leaving the network (a power cut,
      // a crash) the access point still holds its old session, turns the
      // first attempt away (reason 202) and drops that session as it does.
      // The next attempt goes through, so it should not wait. The pause lets
      // the echo of the disconnect above arrive before the join starts.
      retrySoon = false;
      delay(100);
      startJoin();
      return;
    }
    waiting = true;
    lostAt = millis();
    return;
  }
  delay(100);
  printHeard();
  startJoin();
}

}  // namespace

void begin() {
  prefs.begin("wifi");
  if (prefs.isKey("ssid")) {
    savedSsid = prefs.getString("ssid");
    savedPass = prefs.getString("pass");
  }

  WiFi.persistent(false);
  WiFi.onEvent(onWiFiEvent);
  WiFi.setHostname(config::kHostname);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(true);          // Shared radio with BLE
  WiFi.setAutoReconnect(false);  // poll() retries, so every failure gets reported
  // With several access points on one network name, join the strongest.
  WiFi.setScanMethod(WIFI_ALL_CHANNEL_SCAN);
  WiFi.setSortMethod(WIFI_CONNECT_AP_BY_SIGNAL);

  // Lets the app find the board by name instead of by address.
  if (MDNS.begin(config::kHostname)) MDNS.addService("waterpump", "tcp", 80);

  // The join starts at the first poll(), not here. Later in setup() the board
  // starts its own network, which switches the radio's mode, and that ends a
  // join already under way without a word: nothing more happens until the
  // timeout. By the first poll() setup() is over.
  if (savedSsid.length()) {
    current = State::Joining;
    joinDue = true;
  }
}

void poll() {
  if (current == State::Idle) {
    evGotIp = false;
    evLost = false;
    return;
  }
  if (joinDue) {
    joinDue = false;
    if (current == State::Joining) startJoin();
    return;
  }
  if (waiting) {
    if (link_test::active() || (millis() - lostAt > 15000 && !WiFi.softAPgetStationNum())) startJoin();
    return;
  }
  if (evLost) {
    handleLost(evLostReason);
  } else if (current == State::Joining) {
    if (evGotIp) {
      handleOnline();
    } else if (millis() - joinStartedMs > kJoinTimeoutMs) {
      handleLost(0);
    }
  } else if (!WiFi.isConnected()) {
    // Online by our own account, but the driver has lost the access point or
    // the address without an event that counted as a loss. The driver marks
    // itself connected before it reports the address that brought us online,
    // and whenever we disconnect on purpose we leave the online state in the
    // same call, so this is never true for a link that is fine.
    //
    // The driver drops its "connected" mark a moment before the event that
    // says why reaches us. Wait for it, so that the right reason is reported.
    delay(20);
    handleLost(evLostReason);
  }
}

State state() { return current; }

const char *stateName() {
  switch (current) {
    case State::Joining: return "joining";
    case State::Online: return "online";
    default: return "idle";
  }
}

const String &ssid() { return savedSsid; }

void join(const String &newSsid, const String &newPass) {
  savedSsid = newSsid;
  savedPass = newPass;
  prefs.putString("ssid", savedSsid);
  prefs.putString("pass", savedPass);
  WiFi.disconnect();
  delay(100);
  startJoin();
}

void forget() {
  prefs.clear();
  savedSsid = "";
  savedPass = "";
  WiFi.disconnect();
  current = State::Idle;
}

void printScan() {
  const bool wasJoining = current == State::Joining;
  if (wasJoining) {
    WiFi.disconnect();
    delay(100);
  }
  const int found = WiFi.scanNetworks();
  Serial.print("{\"t\":\"scan\",\"aps\":[");
  for (int i = 0; i < found; i++) {
    if (i) Serial.print(',');
    // The name as text is for reading. Its bytes go along as hex, because a
    // name need not be valid text and "join" wants it back byte for byte.
    const String name = WiFi.SSID(i);
    Serial.printf("{\"ssid\":%s,\"ssid_hex\":\"%s\",\"rssi\":%d,\"ch\":%d,\"open\":%s}",
                  jsonQuote(name).c_str(), hexOf(name).c_str(), static_cast<int>(WiFi.RSSI(i)),
                  static_cast<int>(WiFi.channel(i)),
                  WiFi.encryptionType(i) == WIFI_AUTH_OPEN ? "true" : "false");
  }
  Serial.println("]}");
  WiFi.scanDelete();
  if (wasJoining) startJoin();
}

String rssiJson() {
  // The driver answers 0 when the station is not associated. That is not a
  // reading, and neither is anything else that is not below zero.
  const int rssi = WiFi.isConnected() ? static_cast<int>(WiFi.RSSI()) : 0;
  return rssi < 0 ? String(rssi) : String("null");
}

}  // namespace wifi_link
