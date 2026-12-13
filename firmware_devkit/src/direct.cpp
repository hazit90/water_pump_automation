#include "direct.h"
#include <Arduino.h>
#include <BLE.h>
#include <Preferences.h>
#include <WiFi.h>
#include <esp_random.h>
#include <atomic>
#include "config.h"
#include "pump.h"
#include "report.h"
#include "wifi_link.h"

#include "enrollment.h"
#include <esp_bt.h>
#ifdef CONFIG_BT_NIMBLE_ENABLED
#include <host/ble_gap.h>
#else
#include <esp_gap_ble_api.h>
#endif
namespace direct {
namespace {
using namespace enrollment;
const BLEUUID serviceId("cf397500-c85f-4f3c-9134-fd84f7ab5611");
const BLEUUID commandId("cf397501-c85f-4f3c-9134-fd84f7ab5611");
const BLEUUID resultId("cf397502-c85f-4f3c-9134-fd84f7ab5611");
BLECharacteristic result;
String name, boardId;
bool apReady, bleReady, low;
std::atomic<uint32_t> generation{1};
std::atomic<int> active{-1};
// Request 13 carries a home network for the controller to join: its name and
// password, each as a length byte followed by that many bytes.
constexpr uint8_t kJoinWifi = 13;
struct Request {
  uint32_t connection, received, tag, a, b, c;
  uint8_t op, proof[32];
  uint16_t handle;
  uint8_t address[6];
  char ssid[33], pass[65];
};
QueueHandle_t queue;

// A trace of what each phone does, for the trusted USB console: connections,
// Bluetooth pairing, and the requests that decide access. Keys and challenges
// are never printed. The Bluetooth callbacks run on another task, so they
// only leave a note here and poll() does the printing.
enum : uint8_t { kConnected, kSecured, kDisconnected };
struct Event { uint8_t kind; int16_t a, b; };
QueueHandle_t events;
void note(uint8_t kind,int16_t a=0,int16_t b=0) {
  const Event e{kind,a,b};
  if(events) xQueueSend(events,&e,0);
}
void printEvents() {
  Event e;
  while(events && xQueueReceive(events,&e,0)) {
    if(!Serial) continue;
    if(e.kind==kConnected) Serial.println("{\"t\":\"ble\",\"e\":\"connect\"}");
    else if(e.kind==kSecured)
      Serial.printf("{\"t\":\"ble\",\"e\":\"secured\",\"ok\":%d,\"bonded\":%d}\n",e.a,e.b);
    else Serial.printf("{\"t\":\"ble\",\"e\":\"disconnect\",\"reason\":%d}\n",e.a);
  }
}
void receive(BLECharacteristic &chr,const BLEConnInfo &peer) {
  size_t size=0;
  const auto *bytes=chr.getValue(&size);
  if(!bytes || size<8 || peer.getHandle()!=active.load()) return;
  Request r{};
  if(bytes[0]==kJoinWifi) {
    // A name of 1 to 32 bytes and a password of up to 64, neither with a
    // zero byte in it, and nothing after them.
    const size_t nameLen=bytes[5];
    if(nameLen<1 || nameLen>32 || size<7+nameLen) return;
    const size_t passLen=bytes[6+nameLen];
    if(passLen>64 || size!=7+nameLen+passLen) return;
    if(memchr(bytes+6,0,nameLen) || memchr(bytes+7+nameLen,0,passLen)) return;
    memcpy(r.ssid,bytes+6,nameLen);
    memcpy(r.pass,bytes+7+nameLen,passLen);
  } else if(size!=(bytes[0]==7 || bytes[0]==9 ? 49 : 17)) return;
  r.connection=generation.load();
  r.received=millis();
  r.handle=peer.getHandle();
  peer.getAddress().toEspBdAddr(r.address);
  r.op=bytes[0];
  memcpy(&r.tag,bytes+1,4);
  if(r.op!=kJoinWifi) {
    memcpy(&r.a,bytes+5,4); memcpy(&r.b,bytes+9,4); memcpy(&r.c,bytes+13,4);
    if(size==49) memcpy(r.proof,bytes+17,32);
  }
  xQueueSend(queue,&r,0);
}
#ifndef CONFIG_BT_NIMBLE_ENABLED
struct Sample { uint8_t address[6]; int8_t db; };
QueueHandle_t samples;
#endif
int signal(const Request &r) {
#ifdef CONFIG_BT_NIMBLE_ENABLED
  int8_t db=0;
  return ble_gap_conn_rssi(r.handle,&db)==0 ? db : 0;
#else
  Sample sample;
  uint8_t addr[6]; memcpy(addr,r.address,6);
  xQueueReset(samples);
  if(esp_ble_gap_read_rssi(addr)!=ESP_OK ||
     !xQueueReceive(samples,&sample,pdMS_TO_TICKS(120)) ||
     memcmp(sample.address,addr,6)) return 0;
  return sample.db;
#endif
}
void power(bool limited) {
  low=limited;
  BLE.setPower(low ? config::kPairingPowerDbm : config::kAdvertisedPowerDbm);
  esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_ADV,
    low ? ESP_PWR_LVL_N12 : ESP_PWR_LVL_P9);
}
void network() {
  if(ready && users.count && !apReady) apReady=WiFi.softAP(name.c_str(),users.password,1,false,3);
}
// A controller that no phone belongs to any more keeps nothing of theirs: its
// own network closes, and it leaves their home network.
void lastPhoneGone() {
  WiFi.softAPdisconnect(true);
  apReady=false;
  wifi_link::forget();
}
SemaphoreHandle_t lock;
String response;
uint32_t recipient;
bool startBle() {
  queue=xQueueCreate(4,sizeof(Request));
  if(!queue || !BLE.begin(name)) return false;
  power(false);  // full range until a new phone actually asks to enroll
#ifndef CONFIG_BT_NIMBLE_ENABLED
  samples=xQueueCreate(1,sizeof(Sample));
  if(!samples) return false;
  BLE.setCustomGapHandler([](void *event,void *arg) {
    if(*static_cast<esp_gap_ble_cb_event_t*>(event)==ESP_GAP_BLE_READ_RSSI_COMPLETE_EVT) {
      auto &v=static_cast<esp_ble_gap_cb_param_t*>(arg)->read_rssi_cmpl;
      if(v.status==ESP_BT_STATUS_SUCCESS) {
        Sample s{}; memcpy(s.address,v.remote_addr,6); s.db=v.rssi;
        xQueueOverwrite(samples,&s);
      }
    }
    return 0;
  });
#endif
  auto security=BLE.getSecurity();
  security.setIOCapability(BLEIOCapability::NoInputNoOutput);
  security.setAuthenticationMode(true,false,true);
  events=xQueueCreate(16,sizeof(Event));  // the trace is optional
  security.onAuthenticationComplete([](const BLEConnInfo &peer,bool ok) {
    note(kSecured,ok,peer.isBonded());
  });
  auto server=BLE.createServer();
  server.advertiseOnDisconnect(true);
  server.onConnect([](BLEServer &,const BLEConnInfo &peer) {
    ++generation;
    active=peer.getHandle();
    note(kConnected);
  });
  server.onDisconnect([](BLEServer &,const BLEConnInfo &,uint8_t reason) {
    active=-1; ++generation;
    note(kDisconnected,reason);
  });
  auto service=server.createService(serviceId);
  auto command=service.createCharacteristic(commandId,BLEProperty::Write,BLEPermission::WriteEncrypted);
  result=service.createCharacteristic(resultId,BLEProperty::Read,BLEPermission::ReadEncrypted);
  command.onWrite(receive);
  result.setValue(String("{}"));
  lock=xSemaphoreCreateMutex();
  if(!lock) return false;
  result.onRead([](BLECharacteristic &chr,const BLEConnInfo &peer) {
    xSemaphoreTake(lock,portMAX_DELAY);
    if(recipient==generation.load() && active==peer.getHandle())
      chr.setValue(reinterpret_cast<const uint8_t*>(response.c_str()),response.length());
    else chr.setValue(String("{}"));
    xSemaphoreGive(lock);
  });
  if(!server.start()) return false;
  auto advertising=BLE.getAdvertising();
  advertising.addServiceUUID(serviceId);
  advertising.setScanResponse(true);
  advertising.setName(name);
  return !!advertising.start();
}

uint32_t owner, sampled, issued, checkStarted;
unsigned nearCount;
bool authorized, pending, checking;
Key candidate;
String challenge;
String execute(const Request &r) {
  if(owner!=r.connection) {
    if(authorized) enrollment::registered(false);
    owner=r.connection; authorized=pending=checking=false;
    nearCount=0; challenge="";
    power(false);
  }
  if(r.op==5) {
    challenge=nonce();
    pending=false; nearCount=0; checking=false;
    power(false);
    return String("{\"id\":\"")+boardId+"\",\"nonce\":\""+challenge+
      "\",\"open\":"+(open()?"true":"false")+
      ",\"pairing\":\""+stateName()+"\",\"wait\":"+String(nextWindowS())+"}";
  }
  if(r.op==6 && challenge.length() && open() && !authorized) {
    if(pending && millis()-issued<10000)
      return String("{\"secret\":\"")+hex(candidate.bytes,32)+"\"}";
    if(!checking) {
      checking=true; checkStarted=millis(); nearCount=0; sampled=0;
      enrollment::attempt();
      power(true);  // short range, just for this check
    }
    const uint32_t now=millis();
    const int db=signal(r);
    if(db>=0 || db < config::kNearRssiDbm || now-sampled>1800) nearCount=0;
    if(db<0 && db>=config::kNearRssiDbm && (!nearCount || now-sampled>=200)) {
      sampled=now; ++nearCount;
    }
    if(now-checkStarted < config::kProximityMs)
      return String("{\"signal\":")+db+",\"samples\":"+nearCount+"}";
    checking=false;
    power(false);  // back to full range for ordinary use
    if(nearCount>=config::kNearSamples) {
      esp_fill_random(candidate.bytes,32); pending=true; issued=millis();
      return String("{\"secret\":\"")+hex(candidate.bytes,32)+"\"}";
    }
    pending=false;
    enrollment::fail();
    return "{\"error\":\"far\"}";
  }
  if(r.op==7 && challenge.length()) {
    const String message="ble:"+boardId+":"+challenge;
    const String proof=hex(r.proof,32);
    challenge="";
    authorized=false;
    for(unsigned i=0;i<users.count;i++) {
      if(matches(users.keys[i],message,proof)) { authorized=true; break; }
    }
    if(!authorized && pending && millis()-issued<10000 && matches(candidate,message,proof)
       && generation.load()==r.connection) authorized=add(candidate);
    const bool attempted=pending;
    pending=false; checking=false; power(false);
    if(authorized) {
      enrollment::registered(true);
      network();
      return "{\"ok\":true}";
    }
    if(attempted) enrollment::fail();
  }
  if(r.op==9 && challenge.length()) {
    const String message="ble:"+boardId+":"+challenge;
    const String proof=hex(r.proof,32);
    challenge="";
    for(unsigned i=0;i<users.count;i++) {
      if(matches(users.keys[i],message,proof)) {
        const bool gone=enrollment::drop(i);
        if(!users.count) lastPhoneGone();
        return gone ? "{\"ok\":true}" : "{\"error\":\"store\"}";
      }
    }
    return "{\"error\":\"locked\"}";
  }
  if(!authorized) return "{\"error\":\"locked\"}";
  if(r.op==8 && apReady) return String("{\"wifi\":\"")+users.password+"\"}";
  switch (r.op) {
    case 0: break;
    case 1: {
      const uint32_t up = report::uptimeS();
      if ((up > r.c ? up - r.c : r.c - up) > 5 || millis() - r.received > 2500)
        return "{\"error\":\"stale\"}";
      if (!r.a || r.b < 60 || r.b > 7200 || pump::running() || !pump::start(r.a, r.b))
        return "{\"error\":\"refused\"}";
      break;
    }
    case 2:
      if (r.a && pump::running() && pump::currentId() == r.a) pump::stop();
      break;
    case 3: return report::sessions(r.a, 4);
    // Home Wi-Fi setup. Looking for networks and joining one keep the radio
    // busy, so neither starts while the pump is running: Stop comes first.
    case 10: return wifi_link::setupJson();
    case 11:
      if (pump::running()) return "{\"error\":\"busy\"}";
      wifi_link::scanStart();
      return "{\"busy\":true}";
    case 12: return wifi_link::scanJson(r.a, 4);
    case kJoinWifi: {
      const size_t length = strlen(r.pass);
      if (pump::running()) return "{\"error\":\"busy\"}";
      if (length && length < 8) return "{\"error\":\"refused\"}";
      wifi_link::tryJoin(r.ssid, r.pass);
      return wifi_link::setupJson();
    }
    case 14:
      wifi_link::forget();
      return wifi_link::setupJson();
    default: return "{\"error\":\"unknown\"}";
  }
  return report::status();
}
}  // namespace

void begin() {
  boardId=WiFi.macAddress(); boardId.replace(":","");
  name=config::kName; boardId.toLowerCase();
  enrollment::init();
  if(!ready) return;
  network();
  bleReady=startBle();
}
bool enrolling() { return enrollment::open(); }
void pairingInfo() {
  Serial.printf("{\"t\":\"pairing\",\"name\":\"%s\",\"pin\":0,\"ip\":\"%s\",\"ble\":%d,\"ap\":%d,"
    "\"enrolling\":%d,\"state\":\"%s\",\"next\":%lu,\"phones\":%lu,\"capacity\":%lu,\"power\":%d}\n",
    name.c_str(),WiFi.softAPIP().toString().c_str(),bleReady,apReady,
    enrollment::open(),enrollment::stateName(),
    static_cast<unsigned long>(enrollment::nextWindowS()),
    static_cast<unsigned long>(users.count),
    static_cast<unsigned long>(capacity),BLE.getPower());
}
void poll() {
  if(!bleReady) return;
  enrollment::poll();
  printEvents();

  static int lastActive=-1;
  const int handle=active.load();
  if(lastActive>=0 && handle<0) {
    if(authorized) {
      authorized=false;
      enrollment::registered(false);
    } else if(enrollment::holding()) {
      enrollment::fail();
    }
    pending=false; checking=false; power(false);
  }
  lastActive=handle;

  // A proximity check that lost its window, its phone, or its answer gets no
  // more time; the next attempt starts from a clean state.
  if(checking && (!enrollment::open() || handle<0 ||
      millis()-checkStarted>=config::kProximityMs+1000)) {
    checking=false;
    pending=false;
    power(false);
    if(enrollment::holding()) enrollment::fail();
  }
  const bool limited=checking && enrollment::open();
  if(low!=limited) power(limited);

  Request r;
  if(!xQueueReceive(queue,&r,0) || r.connection!=generation.load() || active!=r.handle) return;
  const String body=execute(r);
  const String json=String("{\"tag\":")+String(r.tag)+",\"body\":"+body+"}";
  xSemaphoreTake(lock,portMAX_DELAY);
  response=json; recipient=r.connection;
  xSemaphoreGive(lock);

  // Status polls, history pages and the pages of a network list are routine;
  // the rest goes on the trace. A Wi-Fi password is never part of a reply.
  if(r.op!=0 && r.op!=3 && r.op!=10 && r.op!=12 && Serial) {
    String shown=body;
    if(r.op==5)
      shown=String("{\"open\":")+(open()?"true":"false")+",\"pairing\":\""+stateName()+
        "\",\"signal\":"+signal(r)+"}";
    else if(body.indexOf("\"secret\"")>=0 || body.indexOf("\"wifi\"")>=0) shown="\"key sent\"";
    else if(body.indexOf("\"device\"")>=0) shown="\"status\"";
    Serial.printf("{\"t\":\"ble\",\"e\":\"op\",\"op\":%u,\"reply\":%s,\"phones\":%lu}\n",
      static_cast<unsigned>(r.op),shown.c_str(),static_cast<unsigned long>(users.count));
  }
}
String httpNonce;
uint32_t created;
String ticket() {
  httpNonce=nonce(); created=millis();
  return httpNonce;
}
int matched(const String &proof,const String &request) {
  if(!httpNonce.length() || millis()-created>6000 || proof.length()!=64) return -1;
  const String data="http:"+boardId+":"+httpNonce+":"+request;
  httpNonce="";
  for(unsigned i=0;i<users.count;i++) if(matches(users.keys[i],data,proof)) return i;
  return -1;
}
bool verify(const String &proof,const String &request) {
  return matched(proof,request)>=0;
}
bool forget(const String &proof,const String &request) {
  const int index=matched(proof,request);
  if(index<0 || !enrollment::drop(static_cast<unsigned>(index))) return false;
  if(!users.count) lastPhoneGone();
  return true;
}
}
