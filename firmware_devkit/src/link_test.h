// Measures how good the Wi-Fi link really is from where the board sits:
// signal strength, plus pings to the router to catch the losses that signal
// strength alone hides. Used by tools/range_test.py during a walk test.
#pragma once

namespace link_test {

// Measure for the next ten seconds. The tool keeps calling this while it is
// watching, so measuring stops by itself when the tool goes away.
void keepAlive();
bool active();

// Emits one "sample" message a second on the USB console while measuring.
void poll();

}  // namespace link_test
