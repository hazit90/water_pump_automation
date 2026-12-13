#include "api.h"
#include "direct.h"
#include <WiFi.h>

#include <WebServer.h>

#include "parse.h"
#include "pump.h"
#include "report.h"
#include "config.h"
#include "wifi_link.h"

namespace api {
namespace {

// How far the uptime a caller expects may be from the real one, in seconds.
const uint32_t kUptimeSlackS = 5;

// How long a connection may stay open without sending anything, see poll().
// Long enough for a request whose first packet was lost and sent again, and
// well inside the three seconds the app waits for an answer.
const uint32_t kSilentClientMs = 1500;

WebServer server(80);

void sendJson(int code, const String &body) { server.send(code, "application/json", body); }

void sendError(int code, const char *message) {
  String body = "{\"t\":\"err\",\"msg\":\"";
  body += message;
  body += "\"}";
  sendJson(code, body);
}

// Reads the optional argument `name` into `out`; a request without it leaves
// `out` alone. False if the argument is there but is not a number. `present`,
// if given, is told whether the argument was there at all.
bool numberArg(const char *name, uint32_t &out, bool *present = nullptr) {
  const bool has = server.hasArg(name);
  if (present) *present = has;
  return !has || parseNumber(server.arg(name), out);
}

// Whether the request came from the app, at an address that is really this
// board's: on its own network, or on the home network it has joined. The
// name it was asked for must be the board's as well, so that a web page
// cannot reach it under a made-up name. Being here grants nothing yet; every
// request still has to be signed by a registered phone (see allowed()).
bool local() {
  if(server.header("X-Pump")!="direct") return false;
  const IPAddress reached=server.client().localIP();
  const String host=server.hostHeader();
  if(WiFi.softAPIP()!=IPAddress() && reached==WiFi.softAPIP())
    return host==WiFi.softAPIP().toString();
  if(wifi_link::state()==wifi_link::State::Online && reached==WiFi.localIP())
    return host==WiFi.localIP().toString() ||
      host.equalsIgnoreCase(String(config::kHostname)+".local");
  return false;
}
bool allowed(bool forget=false) {
  if(!local() || server.header("Origin").length()) return false;
  String data=server.uri();
  for(int i=0;i<server.args();i++) {
    const String value=server.arg(i);
    uint32_t n;
    if(!parseNumber(value,n)) return false;
    const String key=server.argName(i);
    if(key!="t" && key!="up" && key!="limit_s" && key!="session" && key!="after") return false;
    data+=(i?"&":"?")+key+"="+value;
  }
  return forget ? direct::forget(server.header("X-Proof"),data)
                : direct::verify(server.header("X-Proof"),data);
}
void handleStart() {
  if (!allowed()) return sendError(403, "direct access required");
  uint32_t epoch = 0;
  uint32_t limit = 0;
  uint32_t expectedUptime = 0;
  bool hasUptime = false;
  const bool numbersOk = numberArg("t", epoch) && numberArg("limit_s", limit) &&
                         numberArg("up", expectedUptime, &hasUptime);
  if (!numbersOk) {
    sendError(400, "bad number");
    return;
  }
  // A request that was held up on its way, or written before the board
  // restarted, must not switch the pump on at a moment nobody chose.
  if (hasUptime) {
    const uint32_t uptime = report::uptimeS();
    const uint32_t apart = uptime > expectedUptime ? uptime - expectedUptime
                                                   : expectedUptime - uptime;
    if (apart > kUptimeSlackS) {
      sendError(409, "stale");
      return;
    }
  }
  pump::start(epoch, limit);  // if it is refused, the status says the pump is off
  sendJson(200, report::status());
}

void handleStop() {
  if (!allowed()) return sendError(403, "direct access required");
  uint32_t session = 0;
  bool hasSession = false;
  if (!numberArg("session", session, &hasSession)) {
    sendError(400, "bad number");
    return;
  }
  // A stop that names a fill ends that fill only, never a later one that
  // somebody else has started since.
  const bool anotherFill = hasSession && pump::running() && pump::currentId() != session;
  if (!anotherFill) pump::stop();
  sendJson(200, report::status());
}

void handleSessions() {
  if(!allowed()) return sendError(403,"locked");
  uint32_t after = 0;
  if (!numberArg("after", after)) {
    sendError(400, "bad number");
    return;
  }
  sendJson(200, report::sessions(after));
}

// The phone proves it holds a key, and the controller drops that key.
void handleUnpair() {
  if(!allowed(true)) return sendError(403,"direct access required");
  sendJson(200, "{\"ok\":true}");
}

}  // namespace

void begin() {
  const char *headers[]={"Origin","X-Pump","X-Proof"};
  server.collectHeaders(headers,3);
  server.on("/challenge",HTTP_GET,[] {
    if(!local()) return sendError(403,"direct only");
    server.sendHeader("Cache-Control","no-store");
    sendJson(200,String("{\"nonce\":\"")+direct::ticket()+"\"}");
  });
  server.on("/status",HTTP_GET,[] {
    if(!allowed()) return sendError(403,"locked");
    sendJson(200,report::status());
  });
  server.on("/start", HTTP_POST, handleStart);
  server.on("/stop", HTTP_POST, handleStop);
  server.on("/sessions", HTTP_GET, handleSessions);
  server.on("/unpair", HTTP_POST, handleUnpair);
  server.onNotFound([] { sendError(404, "not found"); });
  server.begin();
}

void poll() {
  server.handleClient();

  // The server takes one connection at a time. handleClient() reads a request
  // and sends the answer in one go and then lets the connection go, so a
  // connection it still holds when it returns has not sent a single byte yet.
  // Left alone, such a connection (a browser's spare one, a port scan) keeps
  // every other caller waiting for five seconds, a Stop included. Close it
  // much sooner.
  static bool silent = false;
  static uint32_t silentSinceMs = 0;
  NetworkClient &client = server.client();
  if (client.connected() && !client.available()) {
    if (!silent) {
      silent = true;
      silentSinceMs = millis();
    } else if (millis() - silentSinceMs > kSilentClientMs) {
      client.stop();
      silent = false;
    }
  } else {
    silent = false;
  }
}

}  // namespace api
