#include "pump.h"

#include <Preferences.h>

#include "config.h"
#include "driver/gpio.h"
#include "esp_timer.h"

namespace pump {
namespace {

const size_t kLogSize = 48;
const uint16_t kLogVersion = 1;
const uint32_t kCheckpointMs = 60000;

// Stored in flash as one blob, so it survives power cuts.
struct LogBlob {
  uint16_t version;
  uint16_t count;
  uint32_t nextId;
  Session entries[kLogSize];
};

// Written while a fill is in progress, so a power cut still leaves a record.
struct ActiveBlob {
  uint32_t id;
  uint32_t startEpoch;
  uint32_t elapsedS;
};

Preferences prefs;
LogBlob fillLog;
esp_timer_handle_t limitTimer = nullptr;
volatile bool limitHit = false;

bool isRunning = false;
uint32_t runId = 0;
uint32_t runStartEpoch = 0;
uint32_t runStartMs = 0;
uint32_t runLimitS = 0;
uint32_t lastCheckpointMs = 0;

// When the pump last went off, in microseconds since the board started (a
// clock that does not wrap). Zero at first: starting up counts as going off.
int64_t offSinceUs = 0;
EndReason lastReason = EndReason::PowerLost;
uint32_t lastOffMs = 0;

void relay(bool on) {
  gpio_set_level(static_cast<gpio_num_t>(config::kRelayPin), on ? 0 : 1);
}

// Runs on the timer task, not in loop(): the pump stops on time even if the
// main loop is busy or stuck.
void onLimit(void *) {
  relay(false);
  limitHit = true;
}

void append(const Session &entry) {
  if (fillLog.count == kLogSize) {
    memmove(&fillLog.entries[0], &fillLog.entries[1], (kLogSize - 1) * sizeof(Session));
    fillLog.count--;
  }
  fillLog.entries[fillLog.count++] = entry;
  prefs.putBytes("log", &fillLog, sizeof(fillLog));
}

void saveCheckpoint() {
  const ActiveBlob active = {runId, runStartEpoch, elapsedS()};
  prefs.putBytes("active", &active, sizeof(active));
  lastCheckpointMs = millis();
}

void finish(EndReason reason) {
  relay(false);
  esp_timer_stop(limitTimer);
  offSinceUs = esp_timer_get_time();
  lastReason = reason;
  lastOffMs = millis();
  const uint32_t duration = reason == EndReason::Limit ? runLimitS : elapsedS();
  isRunning = false;
  append({runId, runStartEpoch, duration, static_cast<uint8_t>(reason)});
  prefs.remove("active");
}

}  // namespace

void begin() {
  // Latch "off" before the pin becomes an output, so the relay never blips.
  relay(false);
  pinMode(config::kRelayPin, OUTPUT_OPEN_DRAIN);
  relay(false);

  esp_timer_create_args_t timer = {};
  timer.callback = onLimit;
  timer.name = "pump-limit";
  // Without this timer start() never switches the pump on.
  if (esp_timer_create(&timer, &limitTimer) != ESP_OK) limitTimer = nullptr;

  prefs.begin("pump");
  fillLog = {};
  if (prefs.isKey("log") && prefs.getBytesLength("log") == sizeof(fillLog)) {
    prefs.getBytes("log", &fillLog, sizeof(fillLog));
  }
  if (fillLog.version != kLogVersion || fillLog.count > kLogSize) {
    fillLog = {};
    fillLog.version = kLogVersion;
    fillLog.nextId = 1;
  }

  // A fill cut short by a power loss or reset is closed, never resumed.
  ActiveBlob active;
  if (prefs.isKey("active") && prefs.getBytesLength("active") == sizeof(active)) {
    prefs.getBytes("active", &active, sizeof(active));
    if (active.id >= fillLog.nextId) fillLog.nextId = active.id + 1;
    // A reset between saving the log and removing "active" leaves both behind.
    // That fill ended properly and is in the log already: do not add it again.
    const bool logged = fillLog.count > 0 && fillLog.entries[fillLog.count - 1].id == active.id;
    if (!logged) {
      append({active.id, active.startEpoch, active.elapsedS,
              static_cast<uint8_t>(EndReason::PowerLost)});
    }
  }
  prefs.remove("active");
}

void poll() {
  if (!isRunning) return;
  // The timer is what cuts the pump off. Checking the elapsed time here as
  // well ends the fill even if the timer never fires.
  if (limitHit || elapsedS() >= runLimitS) {
    finish(EndReason::Limit);
  } else if (millis() - lastCheckpointMs >= kCheckpointMs) {
    saveCheckpoint();
  }
}

bool start(uint32_t epochNow, uint32_t limit) {
  if (isRunning || !limitTimer) return false;
  // Too soon after the pump went off, or after the board started.
  if (esp_timer_get_time() - offSinceUs < static_cast<int64_t>(config::kMinOffMs) * 1000) {
    return false;
  }

  const uint32_t allowedS = constrain(limit ? limit : config::kDefaultLimitS, config::kMinLimitS,
                                      config::kMaxLimitS);
  // Arm the cut-off first, before anything is recorded or switched: if it
  // cannot be armed there is no fill. The timer is idle here; stopping it
  // anyway makes sure a leftover alarm cannot make the arming fail.
  esp_timer_stop(limitTimer);
  limitHit = false;
  if (esp_timer_start_once(limitTimer, static_cast<uint64_t>(allowedS) * 1000000ULL) != ESP_OK) {
    return false;
  }

  runLimitS = allowedS;
  runId = fillLog.nextId++;
  runStartEpoch = epochNow;
  runStartMs = millis();
  isRunning = true;
  saveCheckpoint();
  relay(true);
  return true;
}

void stop() {
  // Release the relay whatever the bookkeeping says, so that a stop request
  // always leaves the pump off.
  relay(false);
  if (isRunning) finish(EndReason::User);
}

bool running() { return isRunning; }

uint32_t elapsedS() { return isRunning ? (millis() - runStartMs) / 1000 : 0; }

uint32_t limitS() { return isRunning ? runLimitS : config::kDefaultLimitS; }

uint32_t currentId() { return runId; }

EndReason lastEndReason() { return lastReason; }

uint32_t sinceOffMs() { return millis() - lastOffMs; }

size_t sessionCount() { return fillLog.count; }

const Session &session(size_t index) { return fillLog.entries[index]; }

bool clearLog() {
  if (isRunning) return false;
  const uint32_t nextId = fillLog.nextId;  // numbering carries on
  fillLog = {};
  fillLog.version = kLogVersion;
  fillLog.nextId = nextId;
  prefs.putBytes("log", &fillLog, sizeof(fillLog));
  return true;
}

const char *reasonName(uint8_t reason) {
  switch (static_cast<EndReason>(reason)) {
    case EndReason::Limit: return "limit";
    case EndReason::PowerLost: return "power";
    default: return "user";
  }
}

}  // namespace pump
