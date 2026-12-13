#pragma once

#include <Arduino.h>

// Length of the well-formed UTF-8 sequence of two to four bytes that starts at
// `p`, or 0 if the `left` bytes there do not begin with one. Overlong forms,
// surrogates and values past U+10FFFF are not well-formed.
inline size_t utf8SequenceLength(const uint8_t *p, size_t left) {
  const uint8_t lead = p[0];
  size_t length;
  // The second byte has a narrower range after some lead bytes.
  uint8_t low = 0x80;
  uint8_t high = 0xBF;
  if (lead >= 0xC2 && lead <= 0xDF) {
    length = 2;
  } else if (lead >= 0xE0 && lead <= 0xEF) {
    length = 3;
    if (lead == 0xE0) low = 0xA0;
    if (lead == 0xED) high = 0x9F;
  } else if (lead >= 0xF0 && lead <= 0xF4) {
    length = 4;
    if (lead == 0xF0) low = 0x90;
    if (lead == 0xF4) high = 0x8F;
  } else {
    return 0;
  }
  if (left < length) return 0;
  if (p[1] < low || p[1] > high) return 0;
  for (size_t i = 2; i < length; i++) {
    if (p[i] < 0x80 || p[i] > 0xBF) return 0;
  }
  return length;
}

// `s` as a JSON string literal, quotes included. The result is valid JSON
// whatever bytes `s` holds (a network name can hold anything): well-formed
// UTF-8 is copied, control characters are escaped, and every byte that is not
// part of a well-formed UTF-8 sequence is written as �, the replacement
// character.
inline String jsonQuote(const String &s) {
  const uint8_t *bytes = reinterpret_cast<const uint8_t *>(s.c_str());
  const size_t length = s.length();
  String out = "\"";
  size_t i = 0;
  while (i < length) {
    const uint8_t b = bytes[i];
    if (b == '"' || b == '\\') {
      out += '\\';
      out += static_cast<char>(b);
      i++;
    } else if (b < 0x20) {
      char escaped[8];
      snprintf(escaped, sizeof(escaped), "\\u%04x", static_cast<unsigned>(b));
      out += escaped;
      i++;
    } else if (b < 0x80) {
      out += static_cast<char>(b);
      i++;
    } else {
      const size_t sequence = utf8SequenceLength(bytes + i, length - i);
      if (sequence) {
        out.concat(bytes + i, sequence);
        i += sequence;
      } else {
        out += "\\ufffd";
        i++;
      }
    }
  }
  out += '"';
  return out;
}

// The bytes of `s` as lowercase hexadecimal, two digits a byte.
inline String hexOf(const String &s) {
  static const char digits[] = "0123456789abcdef";
  String out;
  out.reserve(s.length() * 2);
  for (size_t i = 0; i < s.length(); i++) {
    const uint8_t b = static_cast<uint8_t>(s[i]);
    out += digits[b >> 4];
    out += digits[b & 0x0F];
  }
  return out;
}
