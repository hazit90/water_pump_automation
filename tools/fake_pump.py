#!/usr/bin/env python3
"""A stand-in for the pump board, for working on the app without hardware.

It answers the same HTTP API as the firmware (see firmware/src/api.h) and
behaves the same way: one fill at a time, a hard run limit, a log of fills,
a short rest after the pump goes off, and no patience for a start request
that arrives late.

    python3 tools/fake_pump.py                    # an empty, idle pump
    python3 tools/fake_pump.py --history 8        # with eight past fills
    python3 tools/fake_pump.py --speed 60         # a minute passes each second

To rehearse a bad link:

    python3 tools/fake_pump.py --lose-replies 1   # the next start or stop is
                                                  # carried out, never answered
    python3 tools/fake_pump.py --delay 1.5        # every answer comes late

Point the app at it with:
    flutter run -d macos --dart-define=PUMP_HOST=localhost:8765
"""

from __future__ import annotations

import argparse
import json
import random
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

FIRMWARE = "pump/2"
DEFAULT_LIMIT_S = 30 * 60
MIN_LIMIT_S = 60
MAX_LIMIT_S = 2 * 60 * 60
# The pump does not start this soon after it went off, or after it booted.
MIN_OFF_S = 2
# A start that names an uptime further than this from the real one is refused:
# it was held up on the way, or was written before the board restarted.
STALE_S = 5

DIGITS = re.compile(r"[0-9]+")


def say(text):
    print(text, flush=True)


class BadNumber(Exception):
    """An argument that is present but is not purely decimal digits."""


class Pump:
    def __init__(self, speed, lose_replies=0):
        self.speed = speed
        self.lose_replies = lose_replies
        self.lock = threading.Lock()
        self.booted = time.monotonic()
        self.off_at = None  # when the pump last went off
        self.sessions = []
        self.next_id = 1
        self.running = False
        self.run_id = 0
        self.run_start_epoch = 0
        self.run_started = 0.0
        self.run_limit = DEFAULT_LIMIT_S

    def _elapsed(self):
        return int((time.monotonic() - self.run_started) * self.speed) if self.running else 0

    def _uptime(self):
        # Real seconds whatever the speed, so the app's own count stays in step.
        return time.monotonic() - self.booted

    def _finish(self, reason):
        if reason == "limit":
            duration = self.run_limit
            self.off_at = self.run_started + self.run_limit / self.speed
        else:
            duration = self._elapsed()
            self.off_at = time.monotonic()
        self.running = False
        self.sessions.append(
            {"id": self.run_id, "start": self.run_start_epoch, "duration_s": duration, "end": reason}
        )
        say(f"  pump OFF  fill {self.run_id}: {duration} s, ended by {reason}")

    def _enforce_limit(self):
        if self.running and self._elapsed() >= self.run_limit:
            self._finish("limit")

    def _status(self):
        return {
            "t": "status",
            "device": "waterpump",
            "id": "simulated",
            "fw": FIRMWARE,
            "running": self.running,
            "elapsed_s": self._elapsed(),
            "limit_s": self.run_limit if self.running else DEFAULT_LIMIT_S,
            "session": self.run_id if self.running else None,
            "last": self.sessions[-1] if self.sessions else None,
            "rssi": -58,
            "uptime_s": int(self._uptime()),
        }

    def add_history(self, count):
        now = int(time.time())
        for days_ago in range(count, 0, -1):
            self.sessions.append({
                "id": self.next_id,
                "start": now - days_ago * 86400 + random.randint(-3600, 3600),
                "duration_s": random.randint(11 * 60, 14 * 60),
                "end": "user",
            })
            self.next_id += 1

    def start(self, epoch, limit, up):
        """Tries to start a fill. Returns (409, error) for a stale request,
        otherwise (200, status), which shows whether the pump is running."""
        with self.lock:
            self._enforce_limit()
            uptime = self._uptime()
            if up is not None and abs(int(uptime) - up) > STALE_S:
                say(f"  start refused: stale (asked with uptime {up} s, it is {int(uptime)} s)")
                return 409, {"t": "err", "msg": "stale"}
            if self.running:
                say(f"  start ignored: fill {self.run_id} is already running")
            elif uptime < MIN_OFF_S:
                say("  start ignored: only just booted")
            elif self.off_at is not None and time.monotonic() - self.off_at < MIN_OFF_S:
                say("  start ignored: the pump only just went off")
            else:
                self.run_limit = min(max(limit or DEFAULT_LIMIT_S, MIN_LIMIT_S), MAX_LIMIT_S)
                self.run_id = self.next_id
                self.next_id += 1
                self.run_start_epoch = epoch
                self.run_started = time.monotonic()
                self.running = True
                say(f"  pump ON   fill {self.run_id}, limit {self.run_limit} s")
            return 200, self._status()

    def stop(self, session):
        """Stops the running fill; with `session`, only if it is that one."""
        with self.lock:
            self._enforce_limit()
            if self.running and session is not None and session != self.run_id:
                say(f"  stop ignored: it names fill {session}, fill {self.run_id} is running")
            elif self.running:
                self._finish("user")
            return 200, self._status()

    def tick(self):
        with self.lock:
            self._enforce_limit()

    def status(self):
        with self.lock:
            self._enforce_limit()
            return 200, self._status()

    def sessions_after(self, after):
        with self.lock:
            self._enforce_limit()
            return 200, {"t": "sessions", "sessions": [s for s in self.sessions if s["id"] > after]}

    def loses_reply(self):
        """Whether the answer to the start or stop just carried out goes missing."""
        with self.lock:
            if self.lose_replies <= 0:
                return False
            self.lose_replies -= 1
            return True


def number(query, name):
    """The argument `name` as a number, or None if it is not there."""
    if name not in query:
        return None
    text = query[name][0]
    if not DIGITS.fullmatch(text):
        raise BadNumber(name)
    return int(text)


def make_handler(pump, delay, verbose):
    class Handler(BaseHTTPRequestHandler):
        def reply(self, code, body):
            if delay:
                time.sleep(delay)
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def say_nothing(self):
            # Like an answer lost on the way: hold the line until the caller hangs up.
            say(f"  no answer to {self.command} {self.path}")
            self.close_connection = True
            self.connection.settimeout(60)
            try:
                while self.connection.recv(1024):
                    pass
            except OSError:
                pass

        def route(self, method):
            url = urlparse(self.path)
            query = parse_qs(url.query, keep_blank_values=True)
            command = False
            try:
                if (method, url.path) == ("GET", "/status"):
                    code, body = pump.status()
                elif (method, url.path) == ("POST", "/start"):
                    epoch = number(query, "t") or 0
                    limit = number(query, "limit_s") or 0
                    code, body = pump.start(epoch, limit, number(query, "up"))
                    command = True
                elif (method, url.path) == ("POST", "/stop"):
                    code, body = pump.stop(number(query, "session"))
                    command = True
                elif (method, url.path) == ("GET", "/sessions"):
                    code, body = pump.sessions_after(number(query, "after") or 0)
                else:
                    code, body = 404, {"t": "err", "msg": "not found"}
            except BadNumber:
                code, body = 400, {"t": "err", "msg": "bad number"}
            if command and pump.loses_reply():
                self.say_nothing()
            else:
                self.reply(code, body)

        def do_GET(self):
            self.route("GET")

        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            self.route("POST")

        def log_message(self, *args):
            if verbose:  # otherwise only state changes are worth printing
                say(f"  {self.command} {self.path}")

    return Handler


def main():
    parser = argparse.ArgumentParser(description="Simulated pump board for app development.")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--history", type=int, default=0, metavar="N",
                        help="start with N past fills, one a day")
    parser.add_argument("--speed", type=float, default=1.0,
                        help="how many pump seconds pass per real second while filling")
    parser.add_argument("--lose-replies", type=int, default=0, metavar="N",
                        help="carry out the next N start/stop requests but never answer them")
    parser.add_argument("--delay", type=float, default=0.0, metavar="SECONDS",
                        help="answer every request this much late")
    parser.add_argument("--verbose", action="store_true", help="print every request")
    args = parser.parse_args()

    pump = Pump(args.speed, args.lose_replies)
    pump.add_history(args.history)
    handler = make_handler(pump, args.delay, args.verbose)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    say(f"Simulated pump at http://localhost:{args.port}  (Ctrl-C to stop)")
    try:
        while True:
            time.sleep(0.5)
            pump.tick()
    except KeyboardInterrupt:
        say("")


if __name__ == "__main__":
    main()
