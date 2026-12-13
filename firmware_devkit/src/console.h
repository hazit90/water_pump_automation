// The USB console: newline-delimited JSON out, one command per line in. It is
// how the board first gets its Wi-Fi password, how the walk test reads the
// link quality, and a way to work the pump on the bench without any network.
// A line may end in a line feed, a carriage return or both, so a plain
// terminal program works as well as the tools do.
//
//   hello                        firmware, network state and address
//   scan                         networks the board can hear
//   join <ssid-hex> <pass-hex>   save credentials and connect
//   forget                       erase the saved credentials
//   measure                      report link quality for the next ten seconds
//   status | stop                same as the HTTP API
//   start [limit-seconds]        same as the HTTP API
//   sessions [after-id]          same as the HTTP API
//   clear-log                    forget all finished fills; numbering carries on
//
// A number that is anything but decimal digits is answered with
// {"t":"err","msg":"bad number"}.
#pragma once

namespace console {

void begin();
void poll();

}  // namespace console
