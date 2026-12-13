// The board's state as JSON. The same text answers the app over the network
// and the USB console, so both always agree.
#pragma once

#include <Arduino.h>

namespace report {

// Who and where the board is: firmware, network state, address.
String hello();

// What the pump is doing now, and how the last fill ended.
String status();

// Finished fills with an id greater than `afterId`, oldest first.
String sessions(uint32_t afterId, size_t maximum = SIZE_MAX);

// Whole seconds since the board started: the "uptime_s" of the status document.
uint32_t uptimeS();

}  // namespace report
