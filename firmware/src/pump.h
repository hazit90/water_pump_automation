// The pump itself: the relay, the hard limit on how long it may run, and the
// log of past fills. Nothing in here depends on the network.
#pragma once

#include <Arduino.h>

namespace pump {

enum class EndReason : uint8_t {
  User = 0,       // someone pressed stop
  Limit = 1,      // the run limit cut it off
  PowerLost = 2,  // the board lost power or reset mid-fill
};

struct Session {
  uint32_t id;
  uint32_t startEpoch;  // Unix time the fill began, 0 if nobody told us the time
  uint32_t durationS;
  uint8_t reason;       // EndReason
};

void begin();
void poll();

// Starts a fill. `epochNow` is the caller's clock (0 if unknown); `limitS` is
// the longest this fill may run (0 = the default). False, with nothing
// switched on, if a fill is already running, if the pump was switched off or
// the board started less than config::kMinOffMs ago, or if the cut-off timer
// could not be armed.
bool start(uint32_t epochNow, uint32_t limitS);

// Ends the running fill, if there is one. The relay is released either way.
void stop();

bool running();
uint32_t elapsedS();
uint32_t limitS();     // limit of the current fill, or the default when idle
uint32_t currentId();  // id of the current fill

// Why the pump last went off, and how long ago that was. At startup the pump
// counts as having just been off because of a power loss, so callers can wait
// for normal operation to settle before offering pairing.
EndReason lastEndReason();
uint32_t sinceOffMs();

// Finished fills, oldest first.
size_t sessionCount();
const Session &session(size_t index);
const char *reasonName(uint8_t reason);

// Forgets every finished fill. Numbering carries on, so a fill number is
// never used twice. Refused (false) while the pump is running.
bool clearLog();

}  // namespace pump
