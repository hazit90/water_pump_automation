#include "report.h"

#include <WiFi.h>

#include "config.h"
#include "esp_timer.h"
#include "json_util.h"
#include "pump.h"
#include "wifi_link.h"

namespace report {
namespace {

bool online() { return wifi_link::state() == wifi_link::State::Online; }

// The MAC address without separators: a stable name for this board.
String deviceId() {
  String id = WiFi.macAddress();
  id.replace(":", "");
  id.toLowerCase();
  return id;
}

String sessionJson(const pump::Session &entry) {
  char text[96];
  snprintf(text, sizeof(text), "{\"id\":%u,\"start\":%u,\"duration_s\":%u,\"end\":\"%s\"}",
           static_cast<unsigned>(entry.id), static_cast<unsigned>(entry.startEpoch),
           static_cast<unsigned>(entry.durationS), pump::reasonName(entry.reason));
  return text;
}

}  // namespace

String hello() {
  String out = "{\"t\":\"hello\",\"fw\":\"";
  out += config::kFirmware;
  out += "\",\"mac\":\"" + WiFi.macAddress();
  out += "\",\"state\":\"";
  out += wifi_link::stateName();
  out += "\",\"ssid\":" + jsonQuote(wifi_link::ssid());
  if (online()) out += ",\"ip\":\"" + WiFi.localIP().toString() + "\"";
  out += "}";
  return out;
}

String status() {
  String out = "{\"t\":\"status\",\"device\":\"";
  out += config::kHostname;
  out += "\",\"id\":\"" + deviceId();
  out += "\",\"fw\":\"";
  out += config::kFirmware;
  out += "\",\"running\":";
  out += pump::running() ? "true" : "false";
  out += ",\"elapsed_s\":" + String(pump::elapsedS());
  out += ",\"limit_s\":" + String(pump::limitS());
  out += ",\"session\":";
  out += pump::running() ? String(pump::currentId()) : String("null");
  out += ",\"last\":";
  const size_t count = pump::sessionCount();
  out += count ? sessionJson(pump::session(count - 1)) : String("null");
  out += ",\"rssi\":" + wifi_link::rssiJson();
  out += ",\"uptime_s\":" + String(uptimeS());
  out += "}";
  return out;
}

String sessions(uint32_t afterId, size_t maximum) {
  String out = "{\"t\":\"sessions\",\"sessions\":[";
  bool first = true;
  for (size_t i = 0; i < pump::sessionCount(); i++) {
    const pump::Session &entry = pump::session(i);
    if (entry.id <= afterId) continue;
    if (!maximum) break;
    --maximum;
    if (!first) out += ',';
    out += sessionJson(entry);
    first = false;
  }
  out += "]}";
  return out;
}

// Counted on the 64-bit clock, so it keeps rising where millis() would wrap
// after seven weeks.
uint32_t uptimeS() { return static_cast<uint32_t>(esp_timer_get_time() / 1000000); }

}  // namespace report
