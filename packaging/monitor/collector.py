"""Read host counters and a bounded LiveKit log tail. No listener or remote calls."""
from __future__ import annotations

import hashlib
import json
import math
import os
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


CONTAINER = os.environ.get("TUOMENG_MEDIA_CONTAINER", "tuomeng-livekit-1")
LATEST = Path(os.environ.get("TUOMENG_OBSERVER_FILE", str(Path(__file__).resolve().parent / "observer/latest.json")))
INTERVAL = 5
BOOTSTRAP_MS = 3 * 60 * 60 * 1000
RECENT_MS = 90_000
GO_DURATION = re.compile(r"(\d+(?:\.\d+)?|\.\d+)(ns|us|µs|μs|ms|s|m|h)")
MILLIS = {"ns": 1e-6, "us": .001, "µs": .001, "μs": .001,
          "ms": 1, "s": 1000, "m": 60000, "h": 3600000}


def duration_ms(value):
    """LiveKit uses Go duration strings, including compound values like 1m2.3s."""
    if not isinstance(value, str) or not 0 < len(value) <= 64:
        return None
    end, total = 0, 0.0
    for match in GO_DURATION.finditer(value):
        if match.start() != end:
            return None
        total += float(match[1]) * MILLIS[match[2]]
        end = match.end()
    if end != len(value) or not math.isfinite(total) or total > 2**53 - 1:
        return None
    return round(total)


def digest(value):
    return hashlib.sha256(value.encode("utf8", errors="replace")).hexdigest()


def parse_event(line):
    fields = line.split("\t", 5)
    if len(fields) < 5 or fields[1] not in ("WARN", "ERROR"):
        return None
    # The first timestamp comes from Docker, not the local time zone of the host.
    stamp = fields[0].partition(" ")[0]
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z", stamp):
        return None
    try:
        # Keep milliseconds without relying on fromisoformat accepting nanoseconds.
        instant = datetime.fromisoformat(stamp[:19] + "+00:00")
        at = int(instant.timestamp()) * 1000 + int((stamp[20:-1] + "000")[:3])
    except (OverflowError, ValueError, OSError):
        return None
    try:
        meta = json.loads(fields[5]) if len(fields) == 6 else {}
    except (ValueError, RecursionError):
        meta = {}
    if not isinstance(meta, dict):
        meta = {}

    kind = "media.warning"
    data = {"code": "livekit_" + fields[1].lower()}
    if fields[4] == "large sequence number gap":
        kind = "media.gap"
        data["code"] = "sequence_gap"
        gap = meta.get("gapSN")
        if type(gap) is int and 0 <= gap <= 2**53 - 1:
            data["gapSN"] = gap
        duration = duration_ms(meta.get("timeSinceHighest"))
        if duration is not None:
            data["durationMs"] = duration
    elif fields[4] == "error reading data channel":
        kind = "media.disconnect"
        data["code"] = "data_channel_read"
    for key in ("room", "participant", "track"):
        value = meta.get(key)
        if isinstance(value, str) and value:
            data[key] = digest(value)[:10]
    # Docker can emit the same warning with slightly different timestamp
    # precision, logging prefixes or JSON field order. Preserve distinct gaps.
    canonical = json.dumps([at, kind, fields[1], fields[4], data], sort_keys=True)
    return {"at": at, "key": digest(canonical)[:32], "level": fields[1].lower(),
            "kind": kind, "data": data}


def docker(*args, timeout=2):
    # LiveKit can log on either stdout or stderr. Never print raw logs or CLI errors.
    result = subprocess.run(["/usr/bin/docker", *args, CONTAINER], check=True,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    return result.stdout.decode("utf8", errors="replace")


class MediaTail:
    def __init__(self):
        self.first_read = None
        self.recent = []

    def sample(self, now):
        try:
            state = docker("inspect", "--format",
                           "{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}")
            healthy = state.strip().split("\n")[-1] in ("running", "running healthy")
        except (OSError, subprocess.SubprocessError):
            healthy = False
        first = self.first_read is None
        try:
            logs = docker("logs", "--timestamps", "--since", "3h" if first else "90s",
                          "--tail", "8000" if first else "512", timeout=8 if first else 2)
            if first:
                self.first_read = now
        except (OSError, subprocess.SubprocessError):
            healthy, logs = False, ""
        # Hold startup history for six room-service reads; keep recent events across
        # rolling log windows and failed polls. Keys also deduplicate across restarts.
        keep_history = self.first_read is not None and now - self.first_read < 60_000
        cutoff = self.first_read - BOOTSTRAP_MS if keep_history else now - RECENT_MS
        by_key = {e["key"]: e for e in self.recent if e["at"] >= cutoff}
        for line in logs.splitlines():
            event = parse_event(line)
            if event and cutoff <= event["at"] <= now + 60_000:
                by_key[event["key"]] = event
        self.recent = sorted(by_key.values(), key=lambda e: e["at"])[-100:]
        return healthy, self.recent


@dataclass
class Counters:
    elapsed: float
    ticks: int
    idle: int
    ram_pct: float
    network: dict[str, tuple[int, int]]


def counters(proc=Path("/proc")):
    header = (proc / "stat").read_text().splitlines()[0].split()
    if header[0] != "cpu" or len(header) < 9:
        raise ValueError("missing aggregate CPU times")
    # Guest times are already included in user and nice.
    ticks = [int(v) for v in header[1:9]]
    memory = {}
    for line in (proc / "meminfo").read_text().splitlines():
        key, _, row = line.partition(":")
        if key in ("MemTotal", "MemAvailable"):
            memory[key] = int(row.split()[0])
    total, available = memory["MemTotal"], memory["MemAvailable"]
    if not 0 <= available <= total or total <= 0:
        raise ValueError("invalid memory counters")

    network = {}
    for line in (proc / "net/dev").read_text().splitlines():
        name, sep, row = line.strip().partition(":")
        # Do not count the same traffic again at both ends of the Docker bridge.
        if not sep or name == "lo" or name.startswith(("veth", "docker", "br-", "virbr")):
            continue
        fields = row.split()
        network[name] = int(fields[0]), int(fields[8])
    return Counters(time.monotonic(), sum(ticks), ticks[3] + ticks[4],
                    100 * (total - available) / total, network)


def snapshot(previous, current, at, ok, events):
    elapsed = current.elapsed - previous.elapsed
    ticks = current.ticks - previous.ticks
    idle = current.idle - previous.idle
    if elapsed <= 0 or ticks <= 0:
        raise ValueError("no counter interval")
    rates = []
    for pos in (0, 1):
        # A new or reset interface has no valid rate until the next sample.
        deltas = [now[pos] - previous.network[name][pos]
                  for name, now in current.network.items()
                  if name in previous.network and now[pos] >= previous.network[name][pos]]
        rates.append(round(sum(deltas) * 8 / elapsed / 1000, 2) if deltas else None)
    return {"at": at, "cpuPct": round(100 * (1 - idle / ticks), 2) if 0 <= idle <= ticks else None,
            "ramPct": round(current.ram_pct, 2), "inKbps": rates[0], "outKbps": rates[1],
            "mediaOk": ok, "events": events}


def publish(payload, destination=LATEST):
    # A bind-mounted directory lets the room service observe the atomic rename.
    temp = tempfile.NamedTemporaryFile(mode="w", encoding="utf8", dir=destination.parent,
                                       prefix=".latest-", delete=False)
    try:
        with temp:
            json.dump(payload, temp, separators=(",", ":"), allow_nan=False)
        os.chmod(temp.name, 0o644)
        os.replace(temp.name, destination)
    finally:
        Path(temp.name).unlink(missing_ok=True)


def main():
    media = MediaTail()
    previous = None
    while True:
        started = time.monotonic()
        try:
            if previous is None:
                previous = counters()
                time.sleep(.4)
            ok, events = media.sample(time.time_ns() // 1_000_000)
            current = counters()
            publish(snapshot(previous, current, time.time_ns() // 1_000_000, ok, events))
            previous = current
        except (OSError, ValueError, IndexError, KeyError):
            previous = None
            print("Observer sample unavailable", file=sys.stderr)
        time.sleep(max(0.0, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    main()
