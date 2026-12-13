#pragma once
#include <Arduino.h>
#include <Preferences.h>
#include <esp_random.h>
#include <psa/crypto.h>
#include "config.h"
#include "pump.h"

namespace enrollment {
constexpr unsigned capacity = config::kMaxPhones;
struct Key { uint8_t bytes[32]; };
struct Registry { Key keys[capacity]; uint32_t count; char password[17]; };
static Registry users{};
static Preferences prefs;
static bool ready;

// The automatic pairing cycle. A controller with no phones keeps the door
// open for first setup. Afterwards it alternates between a quiet discovery
// period and a short window in which a new phone may enroll. Bluetooth keeps
// advertising at full power throughout; only the proximity check lowers it.
enum class Phase : uint8_t { Paused, Discovery, Window, Hold, Cooldown };

static Phase phase = Phase::Paused;
static bool cycling;
static bool registeredSession;
static uint32_t cycleStarted;
static uint32_t holdUntil;
static uint32_t pauseUntil;
static uint32_t cooldownUntil;

static bool due(uint32_t now, uint32_t at) {
  return static_cast<int32_t>(now - at) >= 0;
}

// How long to leave the cycle quiet after the pump last went off. A safety
// stop gets longer than a manual one so that someone can reconnect and look
// at the result. Starting up counts as a power loss for the same reason.
static uint32_t stopDelay() {
  switch (pump::lastEndReason()) {
    case pump::EndReason::Limit: return config::kAfterSafetyStopMs;
    case pump::EndReason::PowerLost: return config::kAfterPowerMs;
    default: return config::kAfterManualStopMs;
  }
}

static void wait(uint32_t ms) {
  const uint32_t at = millis() + ms;
  if (!pauseUntil || static_cast<int32_t>(at - pauseUntil) > 0) pauseUntil = at;
  phase = Phase::Paused;
}

static String hex(const uint8_t *bytes, size_t len) {
  String out;
  out.reserve(len*2);
  for(size_t i=0;i<len;i++) {
    out+="0123456789abcdef"[bytes[i]>>4];
    out+="0123456789abcdef"[bytes[i]&15];
  }
  return out;
}
static String nonce() {
  uint8_t bytes[16]; esp_fill_random(bytes,sizeof bytes);
  return hex(bytes,sizeof bytes);
}
static String sign(const Key &key,const String &data) {
  psa_key_attributes_t attr=PSA_KEY_ATTRIBUTES_INIT;
  psa_set_key_type(&attr,PSA_KEY_TYPE_HMAC);
  psa_set_key_usage_flags(&attr,PSA_KEY_USAGE_SIGN_MESSAGE);
  psa_set_key_algorithm(&attr,PSA_ALG_HMAC(PSA_ALG_SHA_256));
  psa_key_id_t handle;
  if(psa_import_key(&attr,key.bytes,32,&handle)!=PSA_SUCCESS) return "";
  uint8_t out[32]; size_t n=0;
  auto rc=psa_mac_compute(handle,PSA_ALG_HMAC(PSA_ALG_SHA_256),
    reinterpret_cast<const uint8_t*>(data.c_str()),data.length(),out,sizeof out,&n);
  psa_destroy_key(handle);
  return rc==PSA_SUCCESS && n==32 ? hex(out,n) : String();
}
static bool matches(const Key &key,const String &data,const String &proof) {
  if (proof.length()!=64) return false;
  String expected=sign(key,data);
  if (expected.length()!=64) return false;
  volatile uint8_t diff=0;
  for(int i=0;i<64;i++) diff=diff|(proof[i]^expected[i]);
  return diff==0;
}
static void init() {
  if(psa_crypto_init()!=PSA_SUCCESS || !prefs.begin("pump6")) return;
  if(prefs.isKey("users")) {
    if(prefs.getBytesLength("users")!=sizeof users ||
       prefs.getBytes("users",&users,sizeof users)!=sizeof users ||
       users.count>capacity || users.password[16]) return;
  } else {
    for(int i=0;i<16;i++) users.password[i]="ABCDEFGHJKLMNPQRSTUVWXYZ23456789"[esp_random()&31];
  }
  ready=true;
}

// Whether a new phone may enroll right now.
static bool open() {
  if (!ready || registeredSession || pump::running() || users.count >= capacity) return false;
  if (!users.count) return phase != Phase::Cooldown || due(millis(), cooldownUntil);
  return phase == Phase::Window || phase == Phase::Hold;
}

// A new phone has asked to enroll. Give it enough time to finish even if the
// normal five-second window would have closed first.
static void attempt() {
  if (!open() || phase == Phase::Hold) return;
  phase = Phase::Hold;
  holdUntil = millis() + config::kPairingHoldMs;
}

static void fail() {
  phase = Phase::Cooldown;
  cooldownUntil = millis() + config::kPairingCooldownMs;
}

// A proven phone is using the controller, or has just gone away. A registered
// session takes priority over the pairing cycle.
static void registered(bool connected) {
  registeredSession = connected;
  if (connected) {
    phase = Phase::Paused;
    holdUntil = 0;
  } else {
    wait(config::kAfterDisconnectMs);
  }
}

static bool holding() { return phase == Phase::Hold; }

static void poll() {
  if (!ready) return;
  const uint32_t now = millis();
  if (!cycling) {
    cycling = true;
    phase = Phase::Discovery;
    cycleStarted = now;
  }
  if (registeredSession) {
    phase = Phase::Paused;
    return;
  }
  if (pump::running() || users.count >= capacity) {
    phase = Phase::Paused;
    return;
  }
  if (!users.count) {
    // First setup needs no waiting, and no search cycle at all.
    if (phase == Phase::Cooldown) {
      if (due(now, cooldownUntil)) phase = Phase::Window;
      return;
    }
    if (phase == Phase::Hold) {
      if (due(now, holdUntil)) fail();
      return;
    }
    phase = Phase::Window;
    return;
  }

  // Leave a gap after a fill ended, and after the board was powered up.
  const uint32_t since = pump::sinceOffMs();
  const uint32_t delay = stopDelay();
  if (since < delay) {
    const uint32_t at = now + (delay - since);
    if (static_cast<int32_t>(at - pauseUntil) > 0) pauseUntil = at;
    phase = Phase::Paused;
    return;
  }

  if (pauseUntil && !due(now, pauseUntil)) {
    phase = Phase::Paused;
    return;
  }
  if (phase == Phase::Paused) {
    phase = Phase::Discovery;
    cycleStarted = now;
  }
  switch (phase) {
    case Phase::Discovery:
      if (due(now, cycleStarted + config::kPairingDiscoveryMs)) {
        phase = Phase::Window;
        cycleStarted = now;
      }
      break;
    case Phase::Window:
      if (due(now, cycleStarted + config::kPairingWindowMs)) {
        phase = Phase::Discovery;
        cycleStarted = now;
      }
      break;
    case Phase::Hold:
      if (due(now, holdUntil)) fail();
      break;
    case Phase::Cooldown:
      if (due(now, cooldownUntil)) {
        phase = Phase::Discovery;
        cycleStarted = now;
      }
      break;
    default:
      break;
  }
}

static const char *stateName() {
  if (!ready) return "unavailable";
  if (registeredSession) return "connected";
  if (pump::running()) return "pump";
  if (users.count >= capacity) return "full";
  switch (phase) {
    case Phase::Window: return "window";
    case Phase::Hold: return "hold";
    case Phase::Discovery: return "discovery";
    case Phase::Cooldown: return "cooldown";
    default: return users.count ? "waiting" : "open";
  }
}

// Roughly how long until the next enrollment window, for diagnostics.
static uint32_t nextWindowS() {
  if (open()) return 0;
  if (!ready || registeredSession || pump::running() || users.count >= capacity) return 0;
  const uint32_t now = millis();
  uint32_t at = 0;
  switch (phase) {
    case Phase::Discovery: at = cycleStarted + config::kPairingDiscoveryMs; break;
    case Phase::Cooldown: at = cooldownUntil; break;
    case Phase::Paused: at = pauseUntil; break;
    default: break;
  }
  if (!at || due(now, at)) return 0;
  return (at - now + 999) / 1000;
}

static bool add(const Key &key) {
  if(!ready || pump::running() || users.count>=capacity) return false;
  Registry next=users;
  next.keys[next.count++]=key;
  if(prefs.putBytes("users",&next,sizeof next)!=sizeof next) return false;
  users=next;
  return true;
}

// Removes one phone's key, e.g. when that phone unpairs. The last removal
// rotates the access point password so an old copy stops working.
static bool drop(unsigned index) {
  if(!ready || index>=users.count) return false;
  Registry next=users;
  for(unsigned i=index;i+1<next.count;i++) next.keys[i]=next.keys[i+1];
  next.count--;
  if(!next.count) {
    for(int i=0;i<16;i++) next.password[i]="ABCDEFGHJKLMNPQRSTUVWXYZ23456789"[esp_random()&31];
    next.password[16]=0;
  }
  if(prefs.putBytes("users",&next,sizeof next)!=sizeof next) return false;
  users=next;
  return true;
}
}  // namespace enrollment
