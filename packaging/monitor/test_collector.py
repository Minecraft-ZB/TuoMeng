"""Offline tests. No calls to Docker, /proc on the host, or the live observer."""
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
from subprocess import CompletedProcess, TimeoutExpired
import tempfile
import unittest
from unittest.mock import patch

import collector


AT = 1_800_000_000_123


def log(at=AT, message="large sequence number gap", level="WARN", fields=None):
    instant = datetime.fromtimestamp(at // 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    stamp = instant + ".%03d456789Z" % (at % 1000)
    metadata = json.dumps(fields if fields is not None else {
        "room": "raw-space", "participant": "raw-member", "track": "raw-track",
        "timeSinceHighest": "9.312092429s", "gapSN": 471, "extra": "raw-detail"
    })
    return "\t".join((stamp + " ignored-utc", level, "logger", "file.go:20", message, metadata))


class ParseTests(unittest.TestCase):
    def test_only_anonymized_structured_fields(self):
        event = collector.parse_event(log())
        self.assertEqual(event["at"], AT)
        self.assertEqual(event["kind"], "media.gap")
        self.assertEqual(event["level"], "warn")
        self.assertRegex(event["key"], r"^[a-f0-9]{16,64}$")
        self.assertEqual(event["key"], collector.parse_event(log())["key"])
        self.assertNotEqual(event["key"], collector.parse_event(log(AT + 1))["key"])
        self.assertEqual(event["data"]["durationMs"], 9312)
        self.assertEqual(event["data"]["gapSN"], 471)
        for key, raw in (("room", "raw-space"), ("participant", "raw-member"), ("track", "raw-track")):
            expected = hashlib.sha256(raw.encode()).hexdigest()[:10]
            self.assertEqual(event["data"][key], expected)
        self.assertNotIn("raw-", json.dumps(event))

    def test_same_warning_in_same_millisecond_is_once(self):
        first = log()
        self.assertEqual(collector.parse_event(first)['key'],
                         collector.parse_event(first.replace('file.go:20', 'file.go:21'))['key'])

    def test_disconnect_and_unrecognized_messages(self):
        error = collector.parse_event(log(message="error reading data channel", level="ERROR"))
        self.assertEqual((error["kind"], error["level"]), ("media.disconnect", "error"))
        self.assertNotIn("gapSN", error["data"])
        other = collector.parse_event(log(message="large sequence number gap raw-fragment"))
        self.assertEqual(other["kind"], "media.warning")
        self.assertNotIn("raw-", json.dumps(other))
        self.assertNotIn("file.go", json.dumps(other))
        self.assertIsNone(collector.parse_event(log(level="INFO")))
        self.assertIsNone(collector.parse_event("unrelated"))
        self.assertIsNone(collector.parse_event("invalid " + log()))
        self.assertEqual(collector.parse_event(log().split(".", 1)[0] + "Z ignored\tWARN\tl\tf\tmsg")["at"],
                         AT - 123)

    def test_malformed_metadata_does_not_hide_the_event(self):
        invalid = log().rsplit("\t", 1)[0] + "\t{"
        for line in [invalid, log(fields=[]), log(fields={"gapSN": True, "timeSinceHighest": 9})]:
            event = collector.parse_event(line)
            self.assertEqual(event["kind"], "media.gap")
            self.assertEqual(set(event["data"]), {"code"})

    def test_duration_units(self):
        for text, expected in [("1m2.350s", 62350), ("15ms", 15), ("1h", 3600000),
                               ("1000us", 1), ("1500µs", 2), ("1000000ns", 1),
                               ("0s", 0), ("", None), ("1s lorem", None), ("-9s", None),
                               ("NaN", None), (1, None), (None, None)]:
            with self.subTest(text=text):
                self.assertEqual(collector.duration_ms(text), expected)


class TailTests(unittest.TestCase):
    @patch("collector.subprocess.run")
    def test_history_retained_for_60_seconds_and_deduplicated(self, run):
        history = log(AT - collector.BOOTSTRAP_MS)
        current = log()
        run.side_effect = [CompletedProcess([], 0, output) for output in (
            b"running healthy\n", ("\n".join((log(AT - collector.BOOTSTRAP_MS - 1),
                                               history, current, current))).encode(),
            b"running\n", current.encode(), b"running unhealthy\n", current.encode())]
        tail = collector.MediaTail()
        ok, events = tail.sample(AT)
        self.assertTrue(ok)
        self.assertEqual(len(events), 2)
        ok, duplicate = tail.sample(AT + 59_000)
        self.assertTrue(ok)
        self.assertEqual(duplicate, events)
        ok, latest = tail.sample(AT + 60_000)
        self.assertFalse(ok)
        self.assertEqual([e["at"] for e in latest], [AT])
        calls = run.call_args_list
        for i, command in enumerate(calls):
            args = command.args[0]
            self.assertEqual(args[0], "/usr/bin/docker")
            self.assertEqual(args[-1], collector.CONTAINER)
            self.assertFalse(command.kwargs.get("shell", False))
            self.assertGreater(command.kwargs["timeout"], 0)
            if i % 2 == 0:
                self.assertEqual(args[1], "inspect")
            else:
                self.assertEqual(args[1:-1], ["logs", "--timestamps", "--since", "3h" if i == 1 else "90s",
                                              "--tail", "8000" if i == 1 else "512"])

    @patch("collector.docker")
    def test_latest_hundred_survive_a_failed_poll(self, docker):
        docker.side_effect = ["running", "\n".join(log(AT - i) for i in range(130)),
                              OSError(), TimeoutExpired("logs", 2), "paused", ""]
        tail = collector.MediaTail()
        ok, latest = tail.sample(AT)
        self.assertTrue(ok)
        self.assertEqual(len(latest), 100)
        self.assertEqual(latest[0]["at"], AT - 99)
        self.assertEqual(tail.sample(AT + 5000), (False, latest))
        self.assertEqual(tail.sample(AT + 91_000), (False, []))

    @patch("collector.docker")
    def test_initial_failure_does_not_skip_history(self, docker):
        docker.side_effect = ["running", OSError(), "running", log(AT - 1_800_000)]
        tail = collector.MediaTail()
        self.assertEqual(tail.sample(AT), (False, []))
        self.assertTrue(tail.sample(AT + 5000)[1])
        self.assertIn("3h", docker.call_args.args)


class HostTests(unittest.TestCase):
    def test_linux_counters_ignore_docker_and_guest_duplicates(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            (proc / "net").mkdir()
            (proc / "meminfo").write_text("MemTotal: 800 kB\nMemAvailable: 200 kB\n")
            (proc / "stat").write_text("cpu 15 10 5 60 5 1 2 2 8 1\ncpu0 1 2\n")
            names = ["ens5", "lo", "docker0", "br-dead", "virbr1", "veth01"]
            (proc / "net/dev").write_text("Inter-| Receive\n" + "\n".join(
                f"{name}: 100 0 0 0 0 0 0 0 200 0 0" for name in names))
            current = collector.counters(proc)
            self.assertEqual((current.ticks, current.idle, current.ram_pct), (100, 65, 75))
            self.assertEqual(current.network, {"ens5": (100, 200)})

    def test_rates_use_elapsed_time_not_nominal_interval(self):
        a = collector.Counters(100, 300, 160, 62, {"ens5": (10, 50)})
        b = collector.Counters(102.5, 400, 240, 71, {"ens5": (2510, 5050), "new": (99999, 99999)})
        frame = collector.snapshot(a, b, AT, True, [])
        self.assertEqual(frame, {"at": AT, "cpuPct": 20, "ramPct": 71, "mediaOk": True,
                                 "inKbps": 8, "outKbps": 16, "events": []})
        b.network["ens5"] = (0, 0)
        self.assertIsNone(collector.snapshot(a, b, AT, True, [])["inKbps"])
        with self.assertRaises(ValueError):
            collector.snapshot(a, a, AT, True, [])

    def test_atomic_write_never_truncates_previous_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "latest.json"
            collector.publish({"at": AT}, path)
            if os.name == "posix":
                self.assertEqual(path.stat().st_mode & 0o777, 0o644)
            with self.assertRaises(ValueError):
                collector.publish({"at": AT + 1, "cpuPct": float("nan")}, path)
            self.assertEqual(json.loads(path.read_text()), {"at": AT})
            self.assertEqual(list(path.parent.iterdir()), [path])
            collector.publish({"at": AT + 2}, path)
            self.assertEqual(json.loads(path.read_text()), {"at": AT + 2})


if __name__ == "__main__":
    unittest.main()
