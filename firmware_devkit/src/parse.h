// Reading the numbers that arrive as text, over the network and the USB
// console. Both use this one function, so both accept exactly the same thing.
#pragma once

#include <Arduino.h>

// A plain decimal number: digits and nothing else. False, with `out` left
// alone, if `text` is empty or holds any other character (a sign, a space, a
// decimal point). A number too large for 32 bits reads as the largest value.
inline bool parseNumber(const String &text, uint32_t &out) {
  if (text.isEmpty()) return false;
  uint64_t value = 0;
  for (size_t i = 0; i < text.length(); i++) {
    const char c = text[i];
    if (c < '0' || c > '9') return false;
    // Past 32 bits the value only has to stay too large, not exact.
    if (value <= UINT32_MAX) value = value * 10 + static_cast<uint32_t>(c - '0');
  }
  out = value > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(value);
  return true;
}
