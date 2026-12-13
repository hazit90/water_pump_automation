// What the app talks to, over HTTP on port 80:
//
//   GET  /status                 what the pump is doing now
//   POST /start?t=<unix>&limit_s=<seconds>&up=<uptime>
//                                start a fill; every argument is optional
//   POST /stop?session=<id>      stop the fill; with `session`, only that fill
//   GET  /sessions?after=<id>    finished fills newer than <id>
//
// /status, /start and /stop all answer with the status document. /start leaves
// the pump off when a fill is already running, or when the pump went off or
// the board started only a moment ago; the status document then says so.
//
// `up` is what the caller believes the board's uptime to be, in whole seconds,
// at the moment it sends the request. If the real uptime is more than five
// seconds away from that, the request was held up on its way or was written
// before the board restarted. It is refused with 409 {"t":"err","msg":"stale"}
// and nothing starts.
//
// An argument that is anything but decimal digits is refused with
// 400 {"t":"err","msg":"bad number"}. Every other path or method gets a 404.
#pragma once

namespace api {

void begin();
void poll();

}  // namespace api
