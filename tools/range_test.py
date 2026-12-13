#!/usr/bin/env python3
"""Wi-Fi setup and range test for the pump board.

Plug the board into this laptop and run this. The first time, it puts the
board on your Wi-Fi: pick the network and type its password, which is stored on
the board and nowhere else. That is all the setup the board needs.

It then measures the link one spot at a time. The spot you start at is measured
first, for 45 seconds. To find out whether Wi-Fi reaches the pump, carry the
laptop and board there; each time you arrive somewhere, type a name for the
spot, press Enter and stay put until the bell. The spot then has its verdict
and you can walk on. If there is no link when you name a spot, it gets 20
seconds to come back before the measuring starts. What the link does on the
way between spots is shown and saved, but counts against no spot. Ctrl-C ends
the walk and lists the spots. Every reading is saved under range_logs/.

Works with either board: the XIAO ESP32-S3 (firmware/) or the ESP32 DevKit V1
(firmware_devkit/). With both plugged in, name the one to test with --port.
The DevKit may restart when this connects to it or lets go of it, which ends a
fill that is running, so don't use this while the pump is on.

Needs only the Python that ships with macOS: the board is a USB serial device,
so the standard library's termios is enough to talk to it.
"""

from __future__ import annotations

import argparse
import collections
import csv
import errno
import fcntl
import getpass
import glob
import json
import math
import os
import re
import select
import shutil
import signal
import string
import sys
import termios
import time
import tty
from datetime import datetime
from pathlib import Path

# Where a board shows up. The XIAO talks USB itself (usbmodem, ttyACM); the
# DevKit sits behind a CP2102 USB-to-serial chip (the other three).
PORT_GLOBS = ("/dev/cu.usbmodem*", "/dev/ttyACM*",
              "/dev/cu.usbserial*", "/dev/cu.SLAB_USBtoUART*", "/dev/ttyUSB*")
DEVKIT_PORT_MARKS = ("usbserial", "SLAB_USBtoUART", "ttyUSB")

# The speed of the firmware's console. Only the DevKit's serial chip needs to
# be told; the XIAO's USB port ignores it.
BAUD = termios.B115200

FIRMWARE = "pump/"
LOG_DIR = Path(__file__).resolve().parent.parent / "range_logs"

WINDOW_S = 45.0      # how long one spot is measured, unless --window says otherwise
MIN_WINDOW_S = 10.0  # the shortest --window
SHORT_S = 10.0       # a spot measured for less than this gets no verdict
GRACE_S = 20.0       # how long a newly named spot waits for a link that is down
KEEPALIVE_S = 3.0    # how often the board is asked to keep measuring
FORGET_S = 5.0       # how long the board gets to confirm it forgot its network
SETTLE_S = 0.3       # how long to listen for late answers once a board is found
WALKING = "walking"  # what readings between two spots are filed under

# Why the board says a connection attempt or an established link ended.
REASONS = {
    0: "join timed out",
    2: "authentication expired",
    15: "handshake timed out",
    200: "signal lost",
    201: "network not found",
    202: "authentication failed",
    203: "association failed",
    204: "handshake timed out",
    205: "connection failed",
}
WRONG_PASSWORD_REASONS = {15, 202, 204}

COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ
GREEN, YELLOW, RED, DIM, BOLD = "32", "33", "31", "2", "1"
ANSI = re.compile(r"\033\[[0-9;]*m")


def paint(code, text):
    return f"\033[{code}m{text}\033[0m" if COLOR else text


def fit(text, width):
    """Cut `text` to `width` visible characters, keeping colour codes intact."""
    out, shown, position = [], 0, 0
    for code in ANSI.finditer(text):
        piece = text[position : code.start()][: max(0, width - shown)]
        out += [piece, code.group()]
        shown += len(piece)
        position = code.end()
    out.append(text[position:][: max(0, width - shown)])
    return "".join(out)


def bars(rssi):
    level = sum(rssi >= floor for floor in (-88, -80, -70, -60))
    if not COLOR:
        return "▂▄▆█"[:level] + "·" * (4 - level)
    return "▂▄▆█"[:level] + paint(DIM, "▂▄▆█"[level:])


def clock(seconds):
    return f"{int(seconds) // 60}:{int(seconds) % 60:02d}"


def number(value):
    """`value` if it is a finite number, otherwise None."""
    if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value):
        return value
    return None


def real_rssi(value):
    """A signal reading in dBm, or None when the board had none to give.

    A board that is not connected reports null, or 0 if its firmware is older.
    A real reading is always below zero.
    """
    value = number(value)
    return value if value is not None and value < 0 else None


def count(value):
    """A counter from the board as a whole number, 0 if it is missing."""
    value = number(value)
    return int(value) if value is not None and value > 0 else 0


def hex_bytes(value):
    """`value` if it is the hex form of at least one byte, otherwise None."""
    if (isinstance(value, str) and value and len(value) % 2 == 0
            and all(char in string.hexdigits for char in value)):
        return value.lower()
    return None


def printable(name):
    """A network name made safe to print: nothing in it can steer the terminal."""
    return "".join(char if char.isprintable() else "\ufffd" for char in name)


def interrupt(signum, frame):
    """Lets "kill" end the run the same tidy way Ctrl-C does."""
    raise KeyboardInterrupt


# ------------------------------------------------------------------ board


class Unplugged(Exception):
    pass


class PortBusy(Exception):
    """Another program has the port open."""


class Board:
    """The serial link to the board: commands out, JSON messages in."""

    def __init__(self, path):
        self.path = path
        self.mac = None  # which board this is, once it has said hello
        try:
            self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        except OSError as error:
            if error.errno == errno.EBUSY:  # a program that keeps the port to itself
                raise PortBusy(path) from error
            raise
        self.partial = b""
        self.inbox = collections.deque()
        # Two programs reading one port each get fragments of every line. The
        # PlatformIO serial monitor holds this same lock while it is open, so
        # failing to get it means the port is taken. Checked before anything
        # else so that a port somebody else is using is left exactly as it is.
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            os.close(self.fd)
            raise PortBusy(path) from error
        except OSError:
            pass  # a device that cannot be locked at all: carry on without
        try:
            tty.setraw(self.fd)
            attrs = termios.tcgetattr(self.fd)
            attrs[2] |= termios.CLOCAL | termios.CREAD
            attrs[4] = attrs[5] = BAUD
            # Flush as well: anything received at the port's old speed is noise.
            termios.tcsetattr(self.fd, termios.TCSAFLUSH, attrs)
        except termios.error:
            pass  # not a terminal device; nothing to configure

    def close(self):
        try:
            os.close(self.fd)  # also lets go of the lock
        except OSError:
            pass

    def send(self, command):
        try:
            os.write(self.fd, command.encode() + b"\n")
        except OSError as error:
            raise Unplugged from error

    def pump(self):
        """Move everything that has arrived into the inbox, without waiting."""
        while True:
            try:
                chunk = os.read(self.fd, 65536)
            except BlockingIOError:
                return
            except OSError as error:
                raise Unplugged from error
            if not chunk:
                raise Unplugged
            *lines, self.partial = (self.partial + chunk).split(b"\n")
            if len(self.partial) > 65536:
                self.partial = b""  # no line is this long: not our firmware talking
            for line in lines:
                line = line.strip()
                if not line.startswith(b"{"):
                    continue  # boot chatter
                try:
                    self.inbox.append(json.loads(line.decode("utf-8", "replace")))
                except ValueError:
                    pass

    def discard(self):
        """Forget everything the board has said up to now."""
        self.pump()
        self.inbox.clear()

    def wait_for(self, kind, timeout):
        """Return the next message of type `kind`, dropping earlier ones."""
        deadline = time.monotonic() + timeout
        while True:
            while self.inbox:
                message = self.inbox.popleft()
                if message.get("t") == kind:
                    return message
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            if select.select([self.fd], [], [], remaining)[0]:
                self.pump()

    def settle(self, hello):
        """Listen a moment longer and return the newest hello.

        The board is asked "hello" several times while it starts up, and an
        answer to an earlier ask can trail in after the first one. Left in the
        inbox, it would later be taken for the answer to something else.
        Messages of other kinds stay in the inbox.
        """
        deadline = time.monotonic() + SETTLE_S
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if select.select([self.fd], [], [], remaining)[0]:
                self.pump()
        others = collections.deque()
        for message in self.inbox:
            if message.get("t") == "hello":
                hello = message
            else:
                others.append(message)
        self.inbox = others
        return hello


def upload_advice(path):
    """What to tell the user about a port that doesn't speak like a pump board."""
    start = f"  Something is plugged in at {path}, but it isn't running the pump firmware"
    if any(mark in os.path.basename(path) for mark in DEVKIT_PORT_MARKS):
        # Each look at a DevKit's port can restart it, which would wreck an upload.
        return [start,
                "  yet. Stop this with Ctrl-C (it would get in the upload's way), open",
                "  firmware_devkit/ in VS Code, run PlatformIO: Upload, then run this again."]
    return [start,
            "  yet. Open firmware/ in VS Code and run PlatformIO: Upload; I'll keep looking."]


def find_board(port, say, mac=None, give_up_at=None):
    """Wait until a board running the pump firmware answers.

    With `mac`, only that very board will do: after an unplug, a walk must not
    carry on with a different board that happens to be plugged in as well.
    Returns the board and its hello, or None once the time `give_up_at` has
    passed without one.
    """
    told_waiting = False
    told_other = set()
    told_busy = set()
    not_wanted = set()  # ports of pump boards that aren't the one asked for
    while True:
        paths = [port] if port else sorted(p for g in PORT_GLOBS for p in glob.glob(g))
        not_wanted &= set(paths)  # a port that went away gets a fresh look when it's back
        for path in paths:
            if path in not_wanted:
                continue
            try:
                board = Board(path)
            except PortBusy:
                if path not in told_busy:
                    told_busy.add(path)
                    say(f"  Another program, probably the serial monitor, has {path} open,")
                    say("  so I am leaving it alone. If that is the board to test, close it")
                    say("  there; I'll keep looking.")
                continue
            except OSError:
                continue
            hello, gone = None, False
            try:
                # Opening the port can reset the board, so give it a few seconds.
                for _ in range(4):
                    board.send("hello")
                    hello = board.wait_for("hello", 1.0)
                    if hello:
                        break
                if hello:
                    hello = board.settle(hello)
            except Unplugged:
                hello, gone = None, hello is not None  # it answered, then went away
            if hello and str(hello.get("fw", "")).startswith(FIRMWARE):
                if mac and hello.get("mac") != mac:
                    board.close()
                    not_wanted.add(path)
                    continue
                board.mac = hello.get("mac")
                if len(paths) > 1:
                    say(f"  Using the board at {path}. Other serial ports are plugged in too;")
                    say("  to test a board on one of those, run this again with --port and its path.")
                return board, hello
            board.close()
            if not gone and path not in told_other:
                told_other.add(path)
                for line in upload_advice(path):
                    say(line)
        if not told_waiting and (not paths or (port and not os.path.exists(port))):
            say(f"  Nothing is plugged in at {port} yet…" if port
                else "  Plug the board into this laptop…")
            told_waiting = True
        if give_up_at is not None and time.monotonic() >= give_up_at:
            return None
        time.sleep(0.5)


def ask_password(name):
    return getpass.getpass(f'  Password for "{name}": ')


def join(board, ssid_hex, password):
    """Tell the board to join the network whose name is these bytes, in hex."""
    board.send(f"join {ssid_hex} {password.encode().hex()}")


def choose_network(board, say):
    """Let the user pick from what the board itself can hear, then join it.

    Returns the network's name for showing and the name's exact bytes in hex,
    which is what the board is sent. A name that is not valid text reads
    slightly wrong on screen, but its bytes go back to the board unchanged.
    """
    while True:
        say("  Looking for networks…")
        board.send("scan")
        scan = board.wait_for("scan", 20) or {}
        aps = scan.get("aps")
        strongest = {}
        for ap in aps if isinstance(aps, list) else []:
            name = ap.get("ssid") if isinstance(ap, dict) else None
            if not isinstance(name, str) or not name:
                continue  # a hidden network, or not an entry at all
            rssi = number(ap.get("rssi"))
            entry = {
                "name": printable(name),
                # Older firmware sends the text only.
                "hex": hex_bytes(ap.get("ssid_hex")) or name.encode().hex(),
                "rssi": -100 if rssi is None else rssi,
                "open": ap.get("open") is True,
            }
            best = strongest.get(entry["hex"])
            if best is None or entry["rssi"] > best["rssi"]:
                strongest[entry["hex"]] = entry
        networks = sorted(strongest.values(), key=lambda entry: -entry["rssi"])
        if networks:
            break
        say("  The board can't hear any network from here. It only uses 2.4 GHz,")
        input("  so check the router has that band on. Press Enter to look again. ")

    say()
    say("  Networks the board can hear (2.4 GHz only):")
    for index, entry in enumerate(networks, 1):
        say(f"   {index:>2}  {bars(entry['rssi'])}  {entry['rssi']} dBm   {entry['name']}")
    say()
    while True:
        answer = input("  Join which one? [1] ").strip() or "1"
        if answer.isdigit() and 1 <= int(answer) <= len(networks):
            break
    chosen = networks[int(answer) - 1]
    password = "" if chosen["open"] else ask_password(chosen["name"])
    join(board, chosen["hex"], password)
    return chosen["name"], chosen["hex"]


def saved_network(hello):
    """The network the board already has, as (name to show, its bytes in hex).

    The hex is None when the name's bytes cannot be told from the text, which
    is so for a name that is not valid text on firmware that reports the text
    alone. None altogether when the board has no network saved.
    """
    name = hello.get("ssid")
    if not isinstance(name, str) or not name:
        return None
    ssid_hex = hex_bytes(hello.get("ssid_hex"))
    if ssid_hex is None and "\ufffd" not in name:
        ssid_hex = name.encode().hex()
    return printable(name), ssid_hex


# ------------------------------------------------------------- recording


class Spot:
    """Everything measured in one stretch: at a named spot, or on the walk
    between two spots."""

    def __init__(self, name, walking=False):
        self.name = name
        self.walking = walking
        self.started = walking  # a spot's clock starts with its window; a walk's at once
        self.waited_s = 0.0     # spent waiting for the link before the window opened
        self.grace_s = None     # the longest it may wait; None = as long as it takes
        self.online_s = 0.0
        self.offline_s = 0.0
        self.rssi = []
        self.sent = 0
        self.received = 0
        self.rtt_total = 0.0
        self.rtt_max = 0.0
        self.drops = 0
        self.note = ""          # why there was no link, for the summary

    @property
    def elapsed(self):
        return self.online_s + self.offline_s

    @property
    def signal(self):
        return sum(self.rssi) / len(self.rssi) if self.rssi else None

    @property
    def loss(self):
        return 1 - self.received / self.sent if self.sent else None

    @property
    def ping(self):
        return self.rtt_total / self.received if self.received else None

    def verdict(self, pings_count=True):
        """(label, colour) for how usable Wi-Fi is here."""
        if not self.rssi:
            return "No link", RED
        loss = self.loss if pings_count and self.loss is not None else 0.0
        offline = self.offline_s / self.elapsed if self.elapsed else 0.0
        if offline > 0.10 or self.drops >= 2 or loss > 0.10 or self.signal < -85:
            return "Unreliable", RED
        if self.drops or loss > 0.02 or self.signal < -75:
            return "Marginal", YELLOW
        if loss > 0.005 or self.signal < -67:
            return "Good", GREEN
        return "Excellent", GREEN


class Screen:
    """A scrolling log with a live two-line footer (plain lines when piped)."""

    def __init__(self):
        self.live = sys.stdout.isatty()
        self.footer_shown = False

    def _erase_footer(self):
        if self.footer_shown:
            sys.stdout.write("\r\033[2K\033[1A\033[2K")
            self.footer_shown = False

    def line(self, text=""):
        self._erase_footer()
        sys.stdout.write(text + "\n")
        sys.stdout.flush()

    def footer(self, status, prompt):
        width = shutil.get_terminal_size().columns - 1
        self._erase_footer()
        sys.stdout.write(fit(status, width) + "\n" + fit(prompt, width))
        sys.stdout.flush()
        self.footer_shown = True

    def bell(self):
        if self.live:
            sys.stdout.write("\a")
            sys.stdout.flush()


class Keys:
    """Keystrokes as they are typed, when stdin is a terminal."""

    def __init__(self):
        self.fd = sys.stdin.fileno() if sys.stdin.isatty() else None
        self.saved = None

    @property
    def active(self):
        return self.saved is not None

    def start(self):
        if self.fd is not None and self.saved is None:
            self.saved = termios.tcgetattr(self.fd)
            tty.setcbreak(self.fd)

    def stop(self):
        if self.saved is not None:
            termios.tcsetattr(self.fd, termios.TCSADRAIN, self.saved)
            self.saved = None


def table_header(name_width):
    return paint(DIM, f"  {'Spot':<{name_width}}  {'Time':>5}   {'Signal avg/worst':<19}"
                      f"{'Ping':<8}{'Loss':<8}{'Drops':<7}Verdict")


class Session:
    """One run: spots measured one after the other, and the walks between them."""

    def __init__(self, board, hello, network, args, screen):
        self.board = board
        self.ssid, self.ssid_hex = network
        self.port = args.port
        self.window = args.window
        self.screen = screen
        self.keys = Keys()

        # --duration ends the run whether or not the board ever gets online.
        self.deadline = time.monotonic() + args.duration if args.duration else None
        self.state = "joining"
        self.ever_online = False
        self.reason = None
        self.heard = "unknown"  # RSSI of the network while offline; None = silent
        self.wrong_password_hints = 0
        self.told_to_forget = False
        self.typed = ""
        self.spots = []                 # the spots that have a result, in order
        self.current = Spot(args.spot)  # what the readings belong to right now
        self.header_shown = False
        self.total_sent = 0
        self.total_received = 0
        self.last_tick = time.monotonic()
        self.last_plain = 0.0
        self.last_measure = float("-inf")  # ask the board to measure straight away

        LOG_DIR.mkdir(exist_ok=True)
        stamp = f"range-{datetime.now():%Y%m%d-%H%M%S}"
        self.log_path, attempt = LOG_DIR / f"{stamp}.csv", 1
        while True:
            try:
                # Never write over another recording made in the same second.
                self.log_file = open(self.log_path, "x", newline="")
                break
            except FileExistsError:
                attempt += 1
                self.log_path = LOG_DIR / f"{stamp}-{attempt}.csv"
        self.log = csv.writer(self.log_file)
        self.log.writerow(
            ["time", "spot", "event", "rssi_dbm", "channel", "bssid",
             "pings_sent", "pings_received", "ping_avg_ms", "ping_max_ms", "detail"]
        )
        self.rows = 0  # written below the column names

        if hello.get("state") == "online":
            self.mark_online()

    @property
    def pings_count(self):
        """False once it is clear the router simply ignores pings."""
        return not (self.total_sent >= 40 and self.total_received == 0)

    def record(self, event, *fields, detail=""):
        row = [datetime.now().isoformat(timespec="seconds"), self.current.name, event]
        self.log.writerow(row + list(fields) + [""] * (7 - len(fields)) + [detail])
        self.log_file.flush()
        self.rows += 1

    # -------------------------------------------------------------- spots

    def mark_online(self):
        self.state = "online"
        self.ever_online = True
        if not self.current.started:
            self.open_window()

    def open_window(self):
        """Start the clock of the spot that was waiting to be measured."""
        spot = self.current
        spot.started = True
        waited = f"after {spot.waited_s:.0f} s without a link" if spot.waited_s >= 1 else ""
        self.record("begin", detail=waited)

    def name_spot(self, name):
        """The user has arrived at `name`: measure it from now on."""
        self.leave_spot()
        self.current = Spot(name)
        # The link may be down only for a moment. Give it a little time before
        # measuring, then measure whatever there is.
        self.current.grace_s = GRACE_S
        self.record("spot")
        if self.state == "online":
            self.open_window()

    def leave_spot(self, complete=False, final=False):
        """Close the spot being measured; what follows belongs to the walk.

        `complete` says its window ran to the end, `final` that the run is
        ending. The result is shown here unless the run is ending, where the
        closing table shows it.
        """
        spot = self.current
        if spot.walking:
            return
        keep = spot.started
        if not keep:
            # Still waiting for a link. A spot left that early has nothing to
            # show, but a run that ends after waiting in vain has its answer.
            keep = final and (self.reason is not None or spot.waited_s >= SHORT_S)
        if keep:
            if not spot.rssi and self.state != "online" and self.reason is not None:
                spot.note = self.offline_text()
            self.spots.append(spot)
            self.record("end", detail=self.outcome(spot)[0])
            if not final:
                width = max(12, len(spot.name))
                if not self.header_shown:
                    self.screen.line(table_header(width))
                    self.header_shown = True
                self.screen.line(self.summary_row(spot, width))
                if complete:
                    self.screen.bell()
        self.current = Spot(WALKING, walking=True)

    # -------------------------------------------------------------- input

    def tick(self):
        now = time.monotonic()
        elapsed, self.last_tick = now - self.last_tick, now
        spot = self.current
        if not spot.started:
            spot.waited_s += elapsed
            if spot.grace_s is not None and spot.waited_s >= spot.grace_s:
                self.open_window()  # the link stayed away, and that is the result
            return
        if self.state == "online":
            spot.online_s += elapsed
        else:
            spot.offline_s += elapsed
        if not spot.walking and spot.elapsed >= self.window:
            self.leave_spot(complete=True)

    def on_message(self, message):
        kind = message.get("t")
        if kind == "sample":
            self.mark_online()
            spot = self.current
            rssi = real_rssi(message.get("rssi"))
            sent, received = count(message.get("sent")), count(message.get("recv"))
            if rssi is not None:
                spot.rssi.append(rssi)
            spot.sent += sent
            spot.received += received
            self.total_sent += sent
            self.total_received += received
            if received:
                average = number(message.get("rtt_avg")) or 0.0
                spot.rtt_total += average * received
                spot.rtt_max = max(spot.rtt_max, number(message.get("rtt_max")) or average)
            self.record("sample", "" if rssi is None else rssi,
                        message.get("ch", ""), message.get("bssid", ""), sent, received,
                        message.get("rtt_avg", ""), message.get("rtt_max", ""))
        elif kind == "link" and message.get("state") == "online":
            rssi = real_rssi(message.get("rssi"))
            self.record("online", "" if rssi is None else rssi,
                        message.get("ch", ""), message.get("bssid", ""),
                        detail=f"joined in {message.get('join_ms', '?')} ms, "
                               f"ip {message.get('ip', '?')}")
            self.mark_online()
            self.reason = None
        elif kind == "link" and message.get("state") == "offline":
            if self.state == "online":
                self.current.drops += 1  # on a walk this is shown, and blamed on no spot
            self.state = "offline"
            reason = message.get("reason")
            self.reason = reason if isinstance(reason, int) else "unknown"
            self.heard = "unknown"
            self.record("offline", detail=REASONS.get(self.reason, f"reason {self.reason}"))
            if not self.ever_online and self.reason in WRONG_PASSWORD_REASONS:
                self.wrong_password_hints += 1
                if self.wrong_password_hints >= 2 and self.keys.active:
                    self.ask_password_again()
        elif kind == "heard":
            rssi = message.get("rssi")
            self.heard = None if rssi is None else real_rssi(rssi) or "unknown"
            self.record("heard", "" if self.heard in (None, "unknown") else self.heard)
        elif kind == "hello":  # the board restarted
            if message.get("state") == "online":
                self.mark_online()
            else:
                self.state = "joining"

    def ask_password_again(self):
        self.wrong_password_hints = 0
        if self.ssid_hex is None:
            # The board's report of this name does not give its exact bytes, so
            # joining again from here could save a name that does not exist.
            if not self.told_to_forget:
                self.screen.line(f'  The saved password didn\'t work for "{self.ssid}".')
                self.screen.line("  Run this again with --forget to pick the network and type the"
                                 " password afresh.")
                self.told_to_forget = True
            return
        self.screen.line(f'  That password didn\'t work for "{self.ssid}".')
        self.keys.stop()
        try:
            password = ask_password(self.ssid)
        finally:
            self.keys.start()
        # The board kept trying the old password while the prompt was open.
        # Those failures say nothing about the new one, so drop them unread.
        self.board.discard()
        join(self.board, self.ssid_hex, password)
        self.reason = None
        self.heard = "unknown"
        self.last_tick = time.monotonic()  # time at the prompt is not waiting time

    def on_keys(self, text):
        for char in text:
            if char in "\r\n":
                name, self.typed = self.typed.strip(), ""
                if name:
                    self.name_spot(name)
            elif char in "\x7f\b":
                self.typed = self.typed[:-1]
            elif char == "\x04":
                raise KeyboardInterrupt
            elif char == "\x1b":
                return  # arrow keys and the like
            elif char.isprintable() and len(self.typed) < 24:
                self.typed += char

    # ------------------------------------------------------------- output

    def offline_text(self):
        if self.reason is None:
            return "joining"
        why = REASONS.get(self.reason, f"reason {self.reason}")
        if self.reason in WRONG_PASSWORD_REASONS and not self.ever_online:
            why += " (wrong password?)"
        if self.heard is None:
            why += ", the network can't be heard from here"
        elif self.heard != "unknown":
            why += f", network heard at {self.heard} dBm"
        return why

    def status_text(self):
        spot = self.current
        if not spot.started and spot.grace_s is None:
            # The spot the run starts at, before the board has been online.
            text = f"  ○ Joining {self.ssid}…"
            return text if self.reason is None else f"{text}  {paint(DIM, self.offline_text())}"
        online = self.state == "online"
        dot = paint(GREEN, "●") if online else paint(RED, "○")
        name = paint(DIM, spot.name) if spot.walking else paint(BOLD, spot.name)
        no_link = f"{paint(RED, 'no link')}: {self.offline_text()}"
        if not spot.started:
            return f"  {dot} {name} · waiting for the link   {no_link}"
        timer = clock(spot.elapsed)
        if not spot.walking:
            timer += f" of {clock(self.window)}"
        head = f"  {dot} {name} · {timer}"
        if not online:
            return f"{head}   {no_link}"
        if not spot.rssi:
            return f"{head}   measuring…"
        parts = [head, f"{bars(spot.rssi[-1])} {spot.rssi[-1]} dBm"]
        if self.pings_count:
            if spot.ping is not None:
                parts.append(f"ping {spot.ping:.0f} ms")
            if spot.loss is not None:
                parts.append(f"loss {spot.loss:.1%}")
        if spot.drops:
            parts.append(f"{spot.drops} drop{'s' if spot.drops > 1 else ''}")
        if not spot.walking and spot.elapsed >= SHORT_S:
            label, colour = spot.verdict(self.pings_count)
            parts.append(paint(colour, label))
        return "   ".join(parts)

    def prompt_text(self):
        spot = self.current
        finish = paint(DIM, "Ctrl-C to finish")
        if not self.keys.active:
            return f"  {finish}"
        entry = f"{self.typed}▌  {paint(DIM, '·')}  {finish}"
        if spot.walking:
            return f"  Arrived somewhere? Name the spot, then Enter: {entry}"
        if not spot.started and spot.grace_s is None:
            return f'  "{spot.name}" is measured once the board is online.  Next spot: {entry}'
        if not spot.started:
            left = math.ceil(max(0.0, spot.grace_s - spot.waited_s))
            return f"  Stay here: the link gets {left} s to come back.  Next spot: {entry}"
        left = math.ceil(max(0.0, self.window - spot.elapsed))
        return f"  Stay here for {left} s more…  Next spot: {entry}"

    def draw(self):
        if self.screen.live:
            self.screen.footer(self.status_text(), self.prompt_text())
        elif time.monotonic() - self.last_plain >= 5:
            self.last_plain = time.monotonic()
            self.screen.line(self.status_text())

    def outcome(self, spot):
        """(label, colour) for the spot's Verdict column."""
        if spot.started and spot.elapsed < SHORT_S:
            return "too short", DIM
        return spot.verdict(self.pings_count)

    def summary_row(self, spot, name_width):
        signal = f"{spot.signal:.0f} / {min(spot.rssi):.0f} dBm" if spot.rssi else "none"
        ping = f"{spot.ping:.0f} ms" if spot.ping is not None and self.pings_count else "n/a"
        loss = f"{spot.loss:.1%}" if spot.loss is not None and self.pings_count else "n/a"
        label, colour = self.outcome(spot)
        verdict = paint(colour, label)
        if label == "No link" and spot.note:
            verdict += paint(DIM, f" ({spot.note})")
        # A spot that never had a link to measure shows how long it waited.
        seconds = spot.elapsed if spot.started else spot.waited_s
        return (f"  {spot.name:<{name_width}}  {clock(seconds):>5}   {signal:<19}"
                f"{ping:<8}{loss:<8}{spot.drops:<7}{verdict}")

    def finish(self):
        self.leave_spot(final=True)
        self.screen.line()
        self.log_file.close()
        if not self.rows:
            self.log_path.unlink()  # nothing in it but the column names
        if not self.spots:
            self.screen.line("  Nothing was measured.")
        else:
            width = max(len(spot.name) for spot in self.spots + [Spot("Spot")])
            self.screen.line(table_header(width))
            for spot in self.spots:
                self.screen.line(self.summary_row(spot, width))
            self.screen.line()
            if not self.pings_count:
                self.screen.line("  The router never answered a ping, so verdicts rest on signal"
                                 " alone.")
            self.screen.line("  Excellent / Good      Wi-Fi will carry the pump from that spot.")
            self.screen.line("  Marginal              It works, with hiccups; try moving or turning"
                             " the antenna.")
            self.screen.line("  Unreliable / No link  Plan on a different link for that spot.")
            if any(self.outcome(spot)[0] == "too short" for spot in self.spots):
                self.screen.line(f"  too short             Measured for under {SHORT_S:.0f} s. "
                                 "Name the spot again and stay until the bell.")
        if self.rows:
            self.screen.line()
            self.screen.line(f"  Readings saved to {self.log_path.relative_to(LOG_DIR.parent)}")

    # --------------------------------------------------------------- loop

    def run(self):
        self.keys.start()
        try:
            while not (self.deadline and time.monotonic() >= self.deadline):
                watch = [self.board.fd] + ([self.keys.fd] if self.keys.active else [])
                ready = select.select(watch, [], [], 0.25)[0]
                self.tick()
                try:
                    # The board only measures while it keeps being asked to.
                    if time.monotonic() - self.last_measure >= KEEPALIVE_S:
                        self.last_measure = time.monotonic()
                        self.board.send("measure")
                    if self.board.fd in ready:
                        self.board.pump()
                    # One at a time, so that messages thrown away while one of
                    # them is being handled are not handled after all.
                    while self.board.inbox:
                        self.on_message(self.board.inbox.popleft())
                except Unplugged:
                    if not self.reconnect():
                        break
                if self.keys.active and self.keys.fd in ready:
                    typed = os.read(self.keys.fd, 256)
                    if typed:
                        self.on_keys(typed.decode("utf-8", "ignore"))
                    else:
                        self.keys.stop()
                self.draw()
        except KeyboardInterrupt:
            pass
        finally:
            self.keys.stop()
        self.finish()

    def reconnect(self):
        """Wait for the board to come back. False if the run's time is up first."""
        self.screen.line("  The board was unplugged. Plug it back in to carry on.")
        self.board.close()
        found = find_board(self.port, lambda *_: None, self.board.mac,
                           give_up_at=self.deadline)
        if found is None:
            return False
        self.board, hello = found
        self.last_tick = time.monotonic()  # the clocks stood still meanwhile
        if hello.get("state") == "online":
            self.mark_online()
        else:
            self.state = "joining"
        return True


def main():
    parser = argparse.ArgumentParser(
        description="Put the pump board on Wi-Fi and measure its link, one spot at a time.")
    parser.add_argument("--port", help="serial port of the board (found automatically by default;"
                        " needed to choose between two boards)")
    parser.add_argument("--forget", action="store_true", help="choose a different Wi-Fi network")
    parser.add_argument("--spot", default="start", help="name of the spot you are starting at")
    parser.add_argument("--window", type=float, default=WINDOW_S, metavar="SECONDS",
                        help=f"how long each spot is measured (default {WINDOW_S:.0f},"
                             f" at least {MIN_WINDOW_S:.0f})")
    parser.add_argument("--duration", type=float, metavar="SECONDS",
                        help="end the whole run after this long, whether or not the board"
                             " got online")
    args = parser.parse_args()
    if not (math.isfinite(args.window) and args.window >= MIN_WINDOW_S):
        parser.error(f"--window must be at least {MIN_WINDOW_S:.0f} seconds")

    signal.signal(signal.SIGTERM, interrupt)
    screen = Screen()
    screen.line()
    screen.line(paint(BOLD, "  Pump Wi-Fi setup and range test"))
    screen.line()
    board = None
    try:
        board, hello = find_board(args.port, screen.line)
        if args.forget and hello.get("ssid"):
            board.send("forget")
            # Answers to earlier asks may still be on their way, and they name
            # the old network. Only a hello without one shows that it is gone.
            deadline = time.monotonic() + FORGET_S
            while hello.get("ssid"):
                hello = board.wait_for("hello", deadline - time.monotonic())
                if hello is None:
                    screen.line("  The board didn't confirm that it forgot its network. Unplug it,")
                    screen.line("  plug it back in and run this again.")
                    return 1
        network = saved_network(hello)
        if network:
            screen.line(f'  Using the saved network "{network[0]}" '
                        "(run with --forget to pick another).")
        elif sys.stdin.isatty():
            network = choose_network(board, screen.line)
            hello = {"state": "joining"}
        else:
            screen.line("  The board has no network saved yet. Run this in a terminal to pick one.")
            return 1
        screen.line()
        session = Session(board, hello, network, args, screen)
        try:
            session.run()
        finally:
            board = session.board  # a different object if it was plugged in again
    except Unplugged:  # while setting up; during the run it is waited for instead
        screen.line("  The board was unplugged. Plug it back in and run this again.")
        return 1
    except KeyboardInterrupt:
        screen.line()
        return 130
    finally:
        if board is not None:
            board.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
