#!/usr/bin/env python3
# ============================================================
# SoleGuard - USB serial recorder (Person A / Soofi runs this)
# ============================================================
# Records the insole's USB serial output (one JSON reading per
# second) into a JSON file, while guiding the person wearing the
# shoe through a set of activities (stand, walk, sit, press heel,
# press toe). The saved file is in the data-contract format, so
# ml_personalisation/analyze_recording.py can read it directly.
#
# Needs:   pip install pyserial
# Run from the repo root, with the shoe plugged into the laptop
# by USB and the Arduino Serial Monitor CLOSED:
#
#     python ml_personalisation/record_serial.py
#
# Useful options:
#     --list-ports            show the serial ports and exit
#     --port COM5             choose the port (auto-detected if omitted)
#     --minutes 12            total recording length
#     --out data/soofi_recording.json
#     --real-time             replace the firmware's fake clock with the
#                             laptop's clock
#     --weight-note 60        (optional) note the wearer's weight in the
#                             phase file, for later analysis
#
# Two files are written:
#     <out>                   the readings, a plain JSON list (contract format)
#     <out minus .json>_phases.json
#                             which activity each reading belongs to, plus
#                             the warnings noticed while recording
# ============================================================

import argparse
import json
import os
import sys
import time
from datetime import datetime

try:
    import serial
    from serial.tools import list_ports
except ImportError:  # shown as a friendly message in main()
    serial = None
    list_ports = None


# (name, seconds at the default 12 minutes, instruction shown on screen)
PHASES = [
    ("stand_still",     180, "STAND STILL. Weight even on both feet. Do not fidget."),
    ("walk",            150, "WALK at a normal pace (in place is fine if the cable is short)."),
    ("sit",              60, "SIT DOWN. Feet flat on the floor."),
    ("press_heel",       90, "STAND and lean BACK so your weight is on your HEELS. Press firmly."),
    ("press_toe",        90, "STAND and lean FORWARD / rise onto your TOES. Press firmly."),
    ("stand_still_end", 150, "STAND STILL again. Weight even on both feet."),
]

BAUD = 115200
MIN_PHASE_SECONDS = 3
NO_DATA_ABORT_SECONDS = 45
AUTOSAVE_SECONDS = 60
GAP_WARN_SECONDS = 3  # a bigger jump between readings is reported


# ------------------------------------------------------------
# Parsing the firmware's serial output
# ------------------------------------------------------------
class ReadingParser:
    """Turns the firmware's serial lines into reading dicts.

    Skips '#' status lines, boot messages and half-received lines.
    Understands both the compact one-line JSON and the pretty-printed
    multi-line JSON (PRETTY_PRINT in the firmware).
    """

    def __init__(self):
        self.buf = None
        self.skipped = 0
        self.status_lines = []

    def feed(self, raw):
        line = raw.strip()
        if not line:
            return None

        if self.buf is not None:  # inside a pretty-printed block
            self.buf.append(line)
            if line == "}":
                text = " ".join(self.buf)
                self.buf = None
                return self._parse(text)
            if len(self.buf) > 20:  # never closed: give up on it
                self.buf = None
                self.skipped += 1
            return None

        if line.startswith("#"):
            self.status_lines.append(line)
            return None
        if line == "{":
            self.buf = [line]
            return None
        if line.startswith("{") and line.endswith("}"):
            return self._parse(line)

        self.skipped += 1  # boot text, partial lines, noise
        return None

    def _parse(self, text):
        try:
            obj = json.loads(text)
        except ValueError:
            self.skipped += 1
            return None
        return obj if is_valid_reading(obj) else self._reject()

    def _reject(self):
        self.skipped += 1
        return None


def _is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def is_valid_reading(obj):
    """True if obj looks like a data-contract reading."""
    if not isinstance(obj, dict):
        return False
    if not isinstance(obj.get("timestamp"), str):
        return False
    p = obj.get("pressure")
    if not isinstance(p, dict):
        return False
    if not all(_is_number(p.get(k)) for k in ("heel", "midfoot", "toe")):
        return False
    t = obj.get("temperature_celsius", None)
    if t is not None and not _is_number(t):
        return False
    return "motion_state" in obj


# ------------------------------------------------------------
# Schedule
# ------------------------------------------------------------
def build_schedule(total_seconds):
    """Scales the default phase lengths to total_seconds.

    Returns a list of dicts with name, instruction, start_s, end_s.
    """
    base = sum(d for _, d, _ in PHASES)
    schedule = []
    t = 0.0
    for name, d, msg in PHASES:
        dur = max(MIN_PHASE_SECONDS, round(d * total_seconds / base))
        schedule.append({"name": name, "instruction": msg,
                         "start_s": t, "end_s": t + dur})
        t += dur
    return schedule


def phase_index_at(schedule, elapsed):
    for i, ph in enumerate(schedule):
        if elapsed < ph["end_s"]:
            return i
    return len(schedule) - 1


# ------------------------------------------------------------
# Serial port helpers
# ------------------------------------------------------------
KNOWN_USB_VIDS = {0x10C4, 0x1A86, 0x303A, 0x0403}  # CP210x, CH340, Espressif, FTDI


def find_port():
    """Returns a port name, or None (and prints the options) if unclear."""
    ports = list(list_ports.comports())
    if not ports:
        print("No serial ports found. Is the shoe plugged in with a data cable?")
        return None
    likely = [p for p in ports if p.vid in KNOWN_USB_VIDS]
    if len(likely) == 1:
        return likely[0].device
    if len(ports) == 1:
        return ports[0].device
    print("More than one serial port found. Choose one with --port:")
    for p in ports:
        print(f"  {p.device}  -  {p.description}")
    return None


def open_serial(port, baud=BAUD):
    ser = serial.serial_for_url(port, baudrate=baud, timeout=0.5)
    if "://" not in port:
        # Opening the port usually resets an ESP32. Give it time to boot.
        time.sleep(2.0)
    ser.reset_input_buffer()
    return ser


def read_line(ser):
    raw = ser.readline()
    if not raw:
        return None
    return raw.decode("utf-8", errors="ignore")


def link_check(ser, seconds=8):
    """Waits for a valid reading. Returns it, or None."""
    parser = ReadingParser()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        line = read_line(ser)
        if line is None:
            continue
        r = parser.feed(line)
        if r is not None:
            return r
    return None


# ------------------------------------------------------------
# Saving
# ------------------------------------------------------------
def unique_path(path):
    """Never overwrite an earlier recording: add _2, _3, ... if needed."""
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    n = 2
    while os.path.exists(f"{base}_{n}{ext}"):
        n += 1
    return f"{base}_{n}{ext}"


def phases_path_for(out_path):
    base, _ = os.path.splitext(out_path)
    return base + "_phases.json"


def _atomic_write(path, obj):
    folder = os.path.dirname(path)
    if folder:
        os.makedirs(folder, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2)
    os.replace(tmp, path)


def save_all(out_path, readings, tags, schedule, info):
    _atomic_write(out_path, readings)
    per_phase = {}
    for t in tags:
        per_phase[t] = per_phase.get(t, 0) + 1
    meta = dict(info)
    meta["phases"] = [dict(ph, readings=per_phase.get(ph["name"], 0))
                      for ph in schedule]
    meta["phase_of_reading"] = tags  # same order as the readings file
    _atomic_write(phases_path_for(out_path), meta)


# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------
def _median(xs):
    xs = sorted(xs)
    n = len(xs)
    if n == 0:
        return None
    mid = n // 2
    return xs[mid] if n % 2 else (xs[mid - 1] + xs[mid]) / 2


def print_summary(readings, tags, schedule):
    print()
    print("Summary by activity (pressure values are on the 0-100 scale):")
    print(f"{'activity':<16}{'n':>5}  {'heel med (min-max)':<22}"
          f"{'toe med (min-max)':<22}{'temp null':>9}")
    for ph in schedule:
        rows = [r for r, t in zip(readings, tags) if t == ph["name"]]
        if not rows:
            print(f"{ph['name']:<16}{0:>5}  (no readings)")
            continue
        heel = [r["pressure"]["heel"] for r in rows]
        toe = [r["pressure"]["toe"] for r in rows]
        nulls = sum(1 for r in rows if r.get("temperature_celsius") is None)
        print(f"{ph['name']:<16}{len(rows):>5}  "
              f"{_median(heel):>5.1f} ({min(heel):.0f}-{max(heel):.0f})".ljust(45)
              + f"{_median(toe):>5.1f} ({min(toe):.0f}-{max(toe):.0f})".ljust(22)
              + f"{nulls:>9}")


# ------------------------------------------------------------
# The recording loop
# ------------------------------------------------------------
def record(ser, schedule, out_path, real_time=False, info=None,
           say=print, clock=time.monotonic):
    """Records until the schedule ends (or Ctrl+C). Returns a result dict."""
    info = dict(info or {})
    parser = ReadingParser()
    readings, tags, warnings = [], [], []
    last_fw_ts = None
    backwards = 0
    gaps = 0
    announced = -1
    start = clock()
    total = schedule[-1]["end_s"]
    last_save = start
    last_status = -1
    aborted = False
    interrupted = False
    last_hint = 0

    try:
        while True:
            elapsed = clock() - start
            if elapsed >= total:
                break

            idx = phase_index_at(schedule, elapsed)
            if idx != announced:
                announced = idx
                ph = schedule[idx]
                dur = int(ph["end_s"] - ph["start_s"])
                say(f"\n\a>>> [{idx + 1}/{len(schedule)}] {ph['instruction']}  ({dur} s)")

            # nothing arriving at all?
            if not readings and elapsed - last_hint >= 15:
                last_hint = elapsed
                say("    ...no valid readings yet. Check the cable, the baud rate "
                    f"({BAUD}) and that the shoe is flashed with the serial output on.")
            if not readings and elapsed >= NO_DATA_ABORT_SECONDS:
                say("\nNo valid readings for 45 seconds. Stopping.")
                aborted = True
                break

            line = read_line(ser)
            if line is not None:
                r = parser.feed(line)
                if r is not None:
                    # firmware-clock checks (done before any replacement)
                    try:
                        fw = datetime.fromisoformat(r["timestamp"])
                    except ValueError:
                        fw = None
                    if fw is not None and last_fw_ts is not None:
                        delta = (fw - last_fw_ts).total_seconds()
                        if delta <= 0:
                            backwards += 1
                        elif delta > GAP_WARN_SECONDS:
                            gaps += 1
                    if fw is not None:
                        last_fw_ts = fw
                    if real_time:
                        r["timestamp"] = datetime.now().replace(microsecond=0).isoformat()
                    readings.append(r)
                    tags.append(schedule[phase_index_at(schedule, elapsed)]["name"])

            # one status line per second
            sec = int(elapsed)
            if sec != last_status:
                last_status = sec
                if readings:
                    p = readings[-1]["pressure"]
                    last = f"heel {p['heel']:5.1f}  mid {p['midfoot']:5.1f}  toe {p['toe']:5.1f}"
                else:
                    last = "waiting for data"
                say(f"\r    {schedule[announced]['name']:<16} "
                    f"{int(total - elapsed):>4}s left   n={len(readings):<5} {last}   ",
                    end="")

            if clock() - last_save >= AUTOSAVE_SECONDS and readings:
                last_save = clock()
                save_all(out_path, readings, tags, schedule,
                         dict(info, partial=True))
    except KeyboardInterrupt:
        interrupted = True
        say("\n\nStopped early (Ctrl+C). Saving what was recorded so far...")

    say("")
    if backwards:
        warnings.append(f"{backwards} reading(s) had a timestamp that did not move forward "
                        "(the shoe may have restarted during the recording).")
    if gaps:
        warnings.append(f"{gaps} gap(s) of more than {GAP_WARN_SECONDS} s between readings "
                        "(dropped readings).")
    if parser.skipped:
        warnings.append(f"{parser.skipped} non-reading line(s) skipped "
                        "(boot text or incomplete lines; a few at the start are normal).")
    if readings:
        flat = all(r["pressure"]["heel"] == readings[0]["pressure"]["heel"]
                   and r["pressure"]["toe"] == readings[0]["pressure"]["toe"]
                   for r in readings)
        if flat and len(readings) > 10:
            warnings.append("Heel and toe pressure never changed. The pressure "
                            "sensors may not be connected, or the shoe is still "
                            "running the fake-data setting (SIMULATE_SENSORS 1).")

    result = {"readings": readings, "tags": tags, "warnings": warnings,
              "aborted": aborted, "interrupted": interrupted,
              "skipped": parser.skipped, "path": None}
    if readings:
        final_info = dict(info, partial=interrupted, warnings=warnings,
                          skipped_lines=parser.skipped,
                          status_lines=parser.status_lines[:20])
        save_all(out_path, readings, tags, schedule, final_info)
        result["path"] = out_path
    return result


# ------------------------------------------------------------
# main
# ------------------------------------------------------------
def parse_args(argv):
    ap = argparse.ArgumentParser(
        description="Record the SoleGuard insole's USB serial output to a JSON file.")
    ap.add_argument("--port", help="serial port, e.g. COM5 (auto-detected if omitted)")
    ap.add_argument("--baud", type=int, default=BAUD)
    ap.add_argument("--minutes", type=float, default=12.0,
                    help="total recording length (default 12)")
    ap.add_argument("--out", default=os.path.join("data", "soofi_recording.json"))
    ap.add_argument("--real-time", action="store_true",
                    help="replace the firmware's simulated clock with the laptop's clock")
    ap.add_argument("--weight-note", type=float, default=None,
                    help="wearer's weight in kg, stored in the phase file")
    ap.add_argument("--list-ports", action="store_true")
    ap.add_argument("--yes", action="store_true",
                    help="do not wait for Enter before starting")
    return ap.parse_args(argv)


def main(argv=None, ser=None):
    args = parse_args(argv)

    if serial is None:
        print("pyserial is not installed. Run:  pip install pyserial")
        return 1

    if args.list_ports:
        ports = list(list_ports.comports())
        if not ports:
            print("No serial ports found.")
        for p in ports:
            print(f"{p.device}  -  {p.description}")
        return 0

    if args.minutes <= 0:
        print("--minutes must be above 0.")
        return 1

    if ser is None:
        port = args.port or find_port()
        if not port:
            return 1
        print(f"Opening {port} at {args.baud} baud...")
        try:
            ser = open_serial(port, args.baud)
        except (serial.SerialException, OSError) as e:
            print(f"Could not open {port}: {e}")
            print("Close the Arduino Serial Monitor (or anything else using the port) and try again.")
            return 1
    else:
        port = getattr(ser, "port", "provided-serial")

    print("Checking that readings are arriving...")
    first = link_check(ser)
    if first is None:
        print("No valid reading in 8 seconds. Check the cable, the port and that the shoe "
              "is flashed with the serial output on.")
        return 1
    p = first["pressure"]
    print(f"OK. Latest reading: heel {p['heel']}, midfoot {p['midfoot']}, toe {p['toe']}, "
          f"temperature {first.get('temperature_celsius')}, motion {first.get('motion_state')}")

    schedule = build_schedule(args.minutes * 60)
    total = int(schedule[-1]["end_s"])
    out_path = unique_path(args.out)

    print()
    print(f"Plan: {total // 60} min {total % 60} s in {len(schedule)} activities, saved to {out_path}")
    for i, ph in enumerate(schedule, 1):
        print(f"  {i}. {ph['name']:<16} {int(ph['end_s'] - ph['start_s']):>4} s   {ph['instruction']}")
    print("\nThe wearer should be wearing the shoe and ready. A beep and a message "
          "mark each change of activity.")
    if not args.yes:
        try:
            input("Press Enter to start (Ctrl+C at any time to stop and save)... ")
        except (KeyboardInterrupt, EOFError):
            print("\nCancelled.")
            return 1

    ser.reset_input_buffer()
    for n in (3, 2, 1):
        print(f"Starting in {n}...", end="\r")
        time.sleep(1)
    print(" " * 30, end="\r")

    info = {
        "recorded_at": datetime.now().replace(microsecond=0).isoformat(),
        "port": str(port),
        "baud": args.baud,
        "real_time_clock": bool(args.real_time),
        "planned_seconds": total,
        "weight_kg_note": args.weight_note,
        "first_reading": first,
    }
    result = record(ser, schedule, out_path, real_time=args.real_time, info=info)
    try:
        ser.close()
    except Exception:
        pass

    if not result["readings"]:
        print("Nothing was recorded.")
        return 2

    print(f"Saved {len(result['readings'])} readings -> {result['path']}")
    print(f"Saved activity labels -> {phases_path_for(result['path'])}")
    print_summary(result["readings"], result["tags"], schedule)
    if result["warnings"]:
        print("\nWarnings:")
        for w in result["warnings"]:
            print(f"  - {w}")
    print("\nNext: send these two files to Haifa, or run\n"
          f"  python ml_personalisation/analyze_recording.py {result['path']}")
    return 2 if result["aborted"] else 0


if __name__ == "__main__":
    sys.exit(main())
