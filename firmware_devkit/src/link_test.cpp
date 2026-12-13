#include "link_test.h"

#include <Arduino.h>
#include <WiFi.h>

#include "esp_timer.h"
#include "lwip/icmp.h"
#include "lwip/inet_chksum.h"
#include "lwip/ip.h"
#include "lwip/sockets.h"
#include "wifi_link.h"

namespace link_test {
namespace {

const uint32_t kPingIntervalMs = 250;
const uint32_t kPingTimeoutMs = 200;
const uint32_t kReportIntervalMs = 1000;
const uint32_t kKeepAliveMs = 10000;

bool measuring = false;
uint32_t keptAliveMs = 0;

// Ping results accumulated between two reports.
struct {
  uint32_t startedMs;
  uint32_t lastPingMs;
  uint16_t sent;
  uint16_t received;
  uint32_t rttSumUs;
  uint32_t rttMaxUs;
} window;

int pingSocket = -1;
uint16_t pingSequence = 0;

// One ICMP echo to `target`. Returns the round trip in microseconds, or -1 if
// no reply came back in time.
int32_t pingOnce(IPAddress target, uint32_t timeoutMs) {
  if (pingSocket < 0) {
    pingSocket = socket(AF_INET, SOCK_RAW, IP_PROTO_ICMP);
    if (pingSocket < 0) return -1;
    struct timeval timeout;
    timeout.tv_sec = timeoutMs / 1000;
    timeout.tv_usec = (timeoutMs % 1000) * 1000;
    setsockopt(pingSocket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  }

  struct {
    struct icmp_echo_hdr header;
    uint8_t payload[32];
  } request;
  memset(&request, 0, sizeof(request));
  ICMPH_TYPE_SET(&request.header, ICMP_ECHO);
  ICMPH_CODE_SET(&request.header, 0);
  request.header.id = htons(0x5055);
  request.header.seqno = htons(++pingSequence);
  for (size_t i = 0; i < sizeof(request.payload); i++) request.payload[i] = i;
  request.header.chksum = inet_chksum(&request, sizeof(request));

  struct sockaddr_in to;
  memset(&to, 0, sizeof(to));
  to.sin_len = sizeof(to);
  to.sin_family = AF_INET;
  to.sin_addr.s_addr = static_cast<uint32_t>(target);

  const int64_t sentAt = esp_timer_get_time();
  if (sendto(pingSocket, &request, sizeof(request), 0, reinterpret_cast<struct sockaddr *>(&to),
             sizeof(to)) <= 0) {
    return -1;
  }

  // Other ICMP traffic lands on this socket too, so read until our own reply
  // shows up or time runs out.
  uint8_t reply[128];
  for (;;) {
    const int length = recvfrom(pingSocket, reply, sizeof(reply), 0, nullptr, nullptr);
    const int64_t elapsed = esp_timer_get_time() - sentAt;
    if (length < 0) return -1;
    if (length >= static_cast<int>(sizeof(struct ip_hdr) + sizeof(struct icmp_echo_hdr))) {
      const auto *ip = reinterpret_cast<const struct ip_hdr *>(reply);
      const auto *echo =
          reinterpret_cast<const struct icmp_echo_hdr *>(reply + IPH_HL(ip) * 4);
      if (ICMPH_TYPE(echo) == ICMP_ER && echo->id == request.header.id &&
          echo->seqno == request.header.seqno) {
        return static_cast<int32_t>(elapsed);
      }
    }
    if (elapsed > static_cast<int64_t>(timeoutMs) * 1000) return -1;
  }
}

void printSample() {
  // "rssi" is null if the link went away while this sample was being taken.
  Serial.printf("{\"t\":\"sample\",\"rssi\":%s,\"ch\":%d,\"bssid\":\"%s\",\"sent\":%u,\"recv\":%u",
                wifi_link::rssiJson().c_str(), static_cast<int>(WiFi.channel()),
                WiFi.BSSIDstr().c_str(), window.sent, window.received);
  if (window.received) {
    Serial.printf(",\"rtt_avg\":%.1f,\"rtt_max\":%.1f",
                  window.rttSumUs / 1000.0 / window.received, window.rttMaxUs / 1000.0);
  }
  Serial.println("}");
}

}  // namespace

bool active() { return measuring && millis() - keptAliveMs <= kKeepAliveMs; }

void keepAlive() {
  measuring = true;
  keptAliveMs = millis();
}

void poll() {
  const uint32_t now = millis();
  if (measuring && now - keptAliveMs > kKeepAliveMs) measuring = false;
  if (!measuring || wifi_link::state() != wifi_link::State::Online) {
    window = {};
    window.startedMs = now;
    return;
  }

  if (now - window.lastPingMs >= kPingIntervalMs) {
    window.lastPingMs = now;
    const int32_t rtt = pingOnce(WiFi.gatewayIP(), kPingTimeoutMs);
    window.sent++;
    if (rtt >= 0) {
      window.received++;
      window.rttSumUs += rtt;
      if (static_cast<uint32_t>(rtt) > window.rttMaxUs) window.rttMaxUs = rtt;
    }
  }
  if (now - window.startedMs >= kReportIntervalMs) {
    printSample();
    window = {};
    window.startedMs = millis();
    window.lastPingMs = now;
  }
}

}  // namespace link_test
