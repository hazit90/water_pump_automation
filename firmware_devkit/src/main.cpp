// Water pump controller for the DOIT ESP32 DevKit V1.
//
// The board does three small things and leaves the thinking to the app:
// it switches the pump relay, it refuses to let the pump run past a hard time
// limit, and it remembers how long each fill took.
//
// Status LED: on = pump running, short flash = connected and idle,
// fast blink = joining Wi-Fi, slow blink = no Wi-Fi set up yet.

#include <Arduino.h>

#include "api.h"
#include "config.h"
#include "console.h"
#include "direct.h"
#include "link_test.h"
#include "ota.h"
#include "pump.h"
#include "report.h"
#include "wifi_link.h"

namespace {

void updateLed() {
  const uint32_t now = millis();
  bool lit;
  if (pump::running()) {
    lit = true;
  } else if (direct::enrolling()) {
    lit = now % 1000 < 100 || (now % 1000 >= 200 && now % 1000 < 300);
  } else if (wifi_link::state() == wifi_link::State::Online) {
    lit = now % 3000 < 60;
  } else if (wifi_link::state() == wifi_link::State::Joining) {
    lit = (now / 150) % 2;
  } else {
    lit = (now / 1000) % 2;
  }
  digitalWrite(config::kLedPin, lit == config::kLedActiveHigh ? HIGH : LOW);
}

}  // namespace

void setup() {
  pump::begin();  // first, so the relay is held off before anything else runs
  console::begin();
  pinMode(config::kLedPin, OUTPUT);
  wifi_link::begin();
  ota::begin();
  direct::begin();
  api::begin();
  Serial.println(report::hello());
}

void loop() {
  console::poll();
  pump::poll();
  direct::poll();
  wifi_link::poll();
  api::poll();
  link_test::poll();
  ota::poll();
  updateLed();
  delay(2);
}
