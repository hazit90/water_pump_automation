// New firmware over Wi-Fi, for development: `pio run -e ota -t upload` from
// this folder sends the build to the board on the home network instead of
// over USB. Progress goes to the USB console as "ota" messages.
//
// The board takes an update only when the uploader knows the password (see
// ota_password.py), only while the pump is off, and only once the build it
// runs has proved itself. A new build proves itself by getting back onto the
// home network; one that does not within five minutes, or that crashes before
// it does, is rolled back to the build it replaced.
#pragma once

namespace ota {

void begin();
void poll();

}  // namespace ota
