#include <Arduino.h>
#pragma once

namespace direct {
bool enrolling();
String ticket();
bool verify(const String&,const String&);
bool forget(const String&,const String&);
void begin();
void poll();
void pairingInfo();
}
