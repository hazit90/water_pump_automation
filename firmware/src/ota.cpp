#include "ota.h"

#include <Arduino.h>
#include <ArduinoOTA.h>
#include <Update.h>
#include <WiFi.h>
#include <esp_ota_ops.h>

#include "config.h"
#include "pump.h"
#include "wifi_link.h"

// Set by ota_password.py: the SHA-256 of the password kept on the build
// machine, as 64 hex digits. A build without it takes no updates over Wi-Fi.
#ifndef OTA_PASSWORD_SHA256
#define OTA_PASSWORD_SHA256 ""
#endif

// The framework would accept a new build as soon as it starts. Returning true
// leaves the decision to ota::poll(): until then the build is on trial, and if
// the board restarts first (a crash, a power cut) the bootloader goes back to
// the build before it.
extern "C" bool verifyRollbackLater() { return true; }

namespace ota {
namespace {

// How long a new build has to get back onto the home network before it is
// rolled back. With no home network set up there is nothing to reach, so
// running this long without a crash is proof enough.
const uint32_t kProveMs = 5 * 60 * 1000;
const uint32_t kProveWithoutWifiMs = 60 * 1000;

bool enabled = false;
bool onTrial = false;  // this build came over Wi-Fi and has not proved itself yet
bool refused = false;  // the update in progress was turned away in onStart
int lastTenth = -1;

const char *slot() { return esp_ota_get_running_partition()->label; }

void keep(const char *why) {
  esp_ota_mark_app_valid_cancel_rollback();
  onTrial = false;
  Serial.printf("{\"t\":\"ota\",\"state\":\"kept\",\"why\":\"%s\",\"slot\":\"%s\"}\n", why, slot());
}

void rollBack() {
  Serial.printf("{\"t\":\"ota\",\"state\":\"rolling back\",\"slot\":\"%s\"}\n", slot());
  Serial.flush();
  esp_ota_mark_app_invalid_rollback_and_reboot();
  // Only comes back if there is no earlier build to go back to.
  onTrial = false;
  Serial.println("{\"t\":\"ota\",\"state\":\"kept\",\"why\":\"nothing to roll back to\"}");
}

}  // namespace

void begin() {
  esp_ota_img_states_t image;
  onTrial = esp_ota_get_state_partition(esp_ota_get_running_partition(), &image) == ESP_OK &&
            image == ESP_OTA_IMG_PENDING_VERIFY;

  const char *off = nullptr;
  if (strlen(OTA_PASSWORD_SHA256) != 64) {
    off = "no password";
  } else if (!esp_ota_get_next_update_partition(nullptr)) {
    off = "no spare slot";  // the flash layout has room for one build only
  }
  if (off) {
    Serial.printf("{\"t\":\"ota\",\"state\":\"off\",\"why\":\"%s\",\"slot\":\"%s\"}\n", off, slot());
    return;
  }
  Serial.printf("{\"t\":\"ota\",\"state\":\"ready\",\"slot\":\"%s\",\"trial\":%s}\n", slot(),
                onTrial ? "true" : "false");

  ArduinoOTA.setHostname(config::kHostname);
  ArduinoOTA.setMdnsEnabled(false);  // wifi_link already answers to the name
  ArduinoOTA.setPasswordHash(OTA_PASSWORD_SHA256);

  // The library has already prepared the spare slot when it asks here, and
  // has no way to say no. Abandoning the update makes it stop before the first
  // byte and send "Aborted" back to the uploader. The relay is never touched:
  // nothing else in loop() runs until the update ends.
  ArduinoOTA.onStart([] {
    const char *why = pump::running() ? "pump running" : onTrial ? "build on trial" : nullptr;
    refused = why != nullptr;
    if (refused) {
      Update.abort();
      Serial.printf("{\"t\":\"ota\",\"state\":\"refused\",\"why\":\"%s\"}\n", why);
      return;
    }
    lastTenth = -1;
    Serial.println("{\"t\":\"ota\",\"state\":\"receiving\"}");
  });
  ArduinoOTA.onProgress([](unsigned done, unsigned total) {
    if (refused || !total) return;
    const int tenth = static_cast<int>(10ull * done / total);
    if (tenth == lastTenth) return;
    lastTenth = tenth;
    Serial.printf("{\"t\":\"ota\",\"state\":\"receiving\",\"pct\":%d}\n", tenth * 10);
  });
  ArduinoOTA.onEnd([] {
    Serial.println("{\"t\":\"ota\",\"state\":\"restarting\"}");
    Serial.flush();
    // Leave the home network properly. An access point that still holds the
    // old session turns away the first join after the restart.
    WiFi.disconnect();
  });
  ArduinoOTA.onError([](ota_error_t error) {
    if (refused) {
      refused = false;
      return;
    }
    static const char *const kWhy[] = {"password", "begin", "connect", "receive", "end"};
    Serial.printf("{\"t\":\"ota\",\"state\":\"failed\",\"why\":\"%s\"}\n",
                  error <= OTA_END_ERROR ? kWhy[error] : "unknown");
  });
  ArduinoOTA.begin();
  enabled = true;
}

void poll() {
  if (onTrial) {
    if (wifi_link::state() == wifi_link::State::Online) {
      keep("online");
    } else if (!wifi_link::ssid().length() && millis() > kProveWithoutWifiMs) {
      keep("no home network");
    } else if (millis() > kProveMs && !pump::running()) {
      rollBack();
    }
  }
  if (enabled) ArduinoOTA.handle();
}

}  // namespace ota
