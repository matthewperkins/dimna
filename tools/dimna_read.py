#!/usr/bin/env python3
"""Reference reader for dimna recordings (format v1). Needs only numpy and the standard library.

    from dimna_read import Recording
    r = Recording("~/oez-test/2026-11-11_11-49-54")
    uv = r.samples[:, :32] * r.bit_volts[:32]      # electrodes in µV (memory-mapped)

Run as a script to verify a recording: every index record's CRC against samples.i16, chunk
contiguity, file sizes, TTL edges, and the [final] counts (of settings changes too, against
events.tsv). It warns when settings changed during the recording: [settings] in meta.toml
holds the values at the start, and each change is a line of events.tsv. It says when the
recording continues another after a restart on a read error ([start] continues), and why it
was stopped when that was not the user's request ([final] reason).

A channel's signal_per_volt in meta.toml is its scale as the recording began. Where dimna
followed a MultiClamp 700B's scale ([multiclamp] follows_primary), each later change is a
`scale` line of events.tsv, and Recording.signal() applies each value from its sample on.
The amplifier's holding potential is in [multiclamp] at the start and a `multiclamp` line at
each change: Recording.holding_changes() lists it, and Recording.command_potential() adds it
to the command channel, sample by sample.

    python3 dimna_read.py RECORDING_DIR
"""
import sys
import tomllib
import zlib
from pathlib import Path

import numpy as np

INDEX_DTYPE = np.dtype([
    ("first_sample", "<i8"), ("n_samples", "<u4"), ("flags", "<u4"), ("byte_offset", "<u8"),
    ("wall_ns", "<i8"), ("board_clock", "<u8"), ("crc32", "<u4"), ("pad", "<u4"),
])
FLAG_GAP = 1
# The format's name; recordings made before the program was renamed from oez say "oez-recording".
FORMAT_NAMES = ("dimna-recording", "oez-recording")
# events.tsv kinds that change a value of [settings] during the recording, and the [final]
# key that counts each (the keys are absent in recordings made before they were added).
SETTINGS_EVENTS = {
    "amplifier": "amplifier_events",
    "amplifier_failed": "amplifier_failed_events",
    "leds": "leds_events",
    "leds_failed": "leds_failed_events",
}


def settings_kind(event):
    """The SETTINGS_EVENTS kind of an events.tsv line (sample, kind, text), or None. A LED
    change the board refused is written as kind "output_failed", text "set_leds <error>"."""
    _, kind, text = event
    if kind == "output_failed":
        return "leds_failed" if text.startswith("set_leds") else None
    return kind if kind in SETTINGS_EVENTS else None


class Recording:
    def __init__(self, path):
        self.path = Path(path).expanduser()
        with open(self.path / "meta.toml", "rb") as f:
            self.meta = tomllib.load(f)
        m = self.meta
        if m.get("format") not in FORMAT_NAMES or m.get("format_version") != 1:
            raise ValueError(f"not a dimna v1 recording: {self.path}")
        if m.get("byte_order") != "little":
            raise ValueError("unsupported byte order")
        self.num_channels = m["num_channels"]
        self.sample_rate = m["sample_rate"]
        ch = m["channels"]
        self.channel_names = ch["name"]
        self.kind = ch["kind"]
        self.units = ch["units"]
        self.bit_volts = np.asarray(ch["bit_volts"], dtype=np.float64)
        # Channels with the same number are to be sorted together; -1: nothing said. None
        # when the recording names no probe (see docs/recording.md).
        self.group = ch.get("group")
        self.probes = m.get("probe", [])
        self.index = np.fromfile(self.path / "index.bin", dtype=INDEX_DTYPE)
        raw = np.memmap(self.path / "samples.i16", dtype="<i2", mode="r")
        self.total_rows = raw.size // self.num_channels
        # Rows covered by the index are verified-able; anything after is an unverified tail.
        self.verified_rows = int(self.index["n_samples"].sum()) if self.index.size else 0
        self.samples = raw[: self.verified_rows * self.num_channels].reshape(-1, self.num_channels)
        self.ttl_sample = np.fromfile(self.path / "ttl_sample.i64", dtype="<i8")
        self.ttl_word = np.fromfile(self.path / "ttl_word.u16", dtype="<u2")
        n = min(self.ttl_sample.size, self.ttl_word.size)
        self.ttl_sample, self.ttl_word = self.ttl_sample[:n], self.ttl_word[:n]
        self.first_sample = m.get("start", {}).get("first_sample",
                                                   int(self.index["first_sample"][0]) if self.index.size else 0)
        self.complete = "final" in m
        self.events = read_events(self.path / "events.tsv")
        # The events.tsv lines after which [settings] no longer holds: (sample, kind, text).
        self.settings_changes = [e for e in self.events if settings_kind(e)]
        # Events never written because their queue was full ([final], when it says).
        self.events_dropped = m.get("final", {}).get("events_dropped", 0)

    def scale_changes(self, channel):
        """[(sample, signal_per_volt)] for `channel` (index or name): the value meta.toml
        has, from the first sample, then each `scale` line of events.tsv that names the
        channel ("channel=Im1 per_volt=400 was=2000 units=pA from=amplifier"), from its
        sample on."""
        i = channel if isinstance(channel, int) else self.channel_names.index(channel)
        per_volt = self.meta["channels"].get("signal_per_volt", [0.0] * self.num_channels)
        out = [(self.first_sample, float(per_volt[i]))]
        for sample, kind, text in self.events:
            if kind != "scale":
                continue
            f = dict(w.split("=", 1) for w in text.split() if "=" in w)
            if f.get("channel") == self.channel_names[i] and "per_volt" in f:
                out.append((sample, float(f["per_volt"])))
        return out

    def signal(self, channel):
        """`channel` (index or name) in its signal units ([channels] signal_units) for every
        verified row: raw * bit_volts * signal_per_volt, the scale taken piecewise from
        scale_changes() (raw counts are volts at the ADC whatever the scale was). NaN
        where the scale is not known (0)."""
        i = channel if isinstance(channel, int) else self.channel_names.index(channel)
        volts = self.samples[:, i].astype(np.float64) * self.bit_volts[i]
        numbers = self.sample_numbers()
        scale = np.empty_like(volts)
        for k, (sample, per_volt) in enumerate(self.scale_changes(i)):
            scale[numbers >= sample] = per_volt if per_volt != 0 else np.nan
        return volts * scale

    def holding_changes(self):
        """[(sample, holding_mv)]: the MultiClamp 700B's holding potential in mV while it
        was in voltage clamp, from meta.toml's [multiclamp] at the first sample, then from
        each `multiclamp` line of events.tsv that changes it, from its sample on. None
        where it is not known: no [multiclamp] table, the amplifier not answering, not in
        voltage clamp, or its holding's scale not read. The holding is the amplifier's
        holding DAC, which in voltage clamp has the pipette offset in it; no liquid
        junction potential is taken off. The amplifier is read about once a second, so a
        change made at its own software was up to about two seconds before its line; one
        made from dimna's window, up to about half a second."""
        amp = self.meta.get("multiclamp")
        if amp is None:
            return [(self.first_sample, None)]

        def mv(text):
            text = text.strip()
            if not text.endswith(" mV"):
                return None  # pA (current clamp), or "code N" (no scale)
            try:
                return float(text[:-3])
            except ValueError:
                return None

        now = mv(amp.get("holding", "")) if amp.get("answering") and amp.get("mode") == "VC" else None
        out = [(self.first_sample, now)]
        before_lost = now
        for sample, kind, text in self.events:
            if kind != "multiclamp":
                continue
            words = text.split(" ", 1)
            rest = words[1] if len(words) > 1 else ""
            was = now
            if rest.startswith("holding ") and " -> " in rest:
                now = mv(rest.split(" -> ", 1)[1])
            elif rest.startswith("set holding ") and " -> " in rest:
                if ", reads back " in rest:
                    now = mv(rest.split(", reads back ", 1)[1].rsplit(" (by dimna)", 1)[0])
                else:
                    now = mv(rest.split(" -> ", 1)[1].rsplit(" (by dimna)", 1)[0])
            elif rest.startswith("mode "):
                now = None  # the new mode's holding is the "now" line after it
            elif rest.startswith("now "):
                fields = rest[4:].split(", ")
                hold = [f for f in fields if f.startswith("hold ")]
                now = mv(hold[0][5:]) if fields[0] == "VC" and hold else None
            elif rest.startswith("not answering"):
                before_lost, now = now, None
            elif rest.startswith("answering again"):
                # As it was before: what changed meanwhile has lines of its own after this.
                now = before_lost
            elif rest.startswith("another amplifier") or rest.startswith("answering:"):
                now = None  # its state is the "now" line after it
            if now != was:
                out.append((sample, now))
        return out

    def command_potential(self, channel=None):
        """The potential at the cell in mV for every verified row: the command channel
        (its signal, in mV at the cell from the holding: [ced1401.test_pulse] command
        unless `channel` names another) plus the amplifier's holding, each piecewise
        (scale_changes(), holding_changes()). NaN where the holding is not known. No
        liquid junction potential is taken off."""
        if channel is None:
            channel = self.meta["ced1401"]["test_pulse"]["command"]
        cmd = self.signal(channel)
        numbers = self.sample_numbers()
        hold = np.empty_like(cmd)
        for sample, mv in self.holding_changes():
            hold[numbers >= sample] = np.nan if mv is None else mv
        return cmd + hold

    def sample_numbers(self):
        """Board sample number of every verified row (handles gaps via the index)."""
        out = np.empty(self.verified_rows, dtype=np.int64)
        row = 0
        for rec in self.index:
            n = int(rec["n_samples"])
            out[row:row + n] = rec["first_sample"] + np.arange(n)
            row += n
        return out

    def protocol_runs(self):
        """The protocols a 1401 played during the recording: the [[ced1401.protocol_run]]
        tables of meta.toml, one dict a run (docs/ced1401.md). [] if there were none, or
        the recording was not closed (then events.tsv still has every line)."""
        return list(self.meta.get("ced1401", {}).get("protocol_run", []))

    def protocol_sweeps(self, run=0):
        """The sweeps of protocol run `run` (an index into protocol_runs()) as
        (sweeps, levels_mv, first_samples): `sweeps` is int16 [sweep, sample, channel],
        each sweep from its first sample (the step begins pre_samples in) for
        pre_samples + step_samples + post_samples samples; multiply by bit_volts for
        the channels' units. Only sweeps that were played to their end and are whole
        in the recording are returned (a run that was stopped leaves its last one out)."""
        r = self.protocol_runs()[run]
        if r.get("kind") == "segments":
            raise ValueError("protocol run %d is of kind \"segments\": segment_sweeps() gives its sweeps" % run)
        n = r["pre_samples"] + r["step_samples"] + r["post_samples"]
        numbers = self.sample_numbers()
        out, levels, firsts = [], [], []
        for k in range(r["sweeps_begun"]):
            first = r["start_sample"] + k * r["interval_samples"]
            if "end_sample" in r and first + n > r["end_sample"]:
                continue
            row = int(np.searchsorted(numbers, first))
            if row + n > numbers.size or numbers[row] != first or numbers[row + n - 1] != first + n - 1:
                continue
            out.append(np.asarray(self.samples[row:row + n]))
            levels.append(r["first_mv"] + (k % r["count"]) * r["step_mv"])
            firsts.append(first)
        sweeps = np.stack(out) if out else np.empty((0, n, self.num_channels), dtype=np.int16)
        return sweeps, np.asarray(levels, dtype=np.float64), np.asarray(firsts, dtype=np.int64)

    def protocol_sweep_lines(self, run_id):
        """The `sweep` lines of events.tsv of the protocol run numbered `run_id` (its
        `run` key), in the order played, each a dict of its words: "sweep" (from 1, the
        order played), "family_sweep" (from 1: which of the family it is; a "segments"
        run only), "levels_mv" and "durations_ms" (numpy arrays, one value a segment:
        the potential at the cell and the time as played), "sweep_sample" (its first
        sample); a "steps" run's have "level_mv" and "step_sample" instead. From
        events.tsv, so a recording that was not closed has them too."""
        out = []
        for sample, kind, text in self.events:
            if kind != "protocol" or not text.startswith("sweep "):
                continue
            words = event_words(text)
            if words.get("run") != str(run_id):
                continue
            d = {"sample": sample}
            for key, v in words.items():
                if key in ("levels_mv", "durations_ms"):
                    d[key] = np.asarray([float(x) for x in v.split(",")], dtype=np.float64)
                elif key in ("level_mv", "dac_mv"):
                    d[key] = float(v)
                else:
                    try:
                        d[key] = int(v)
                    except ValueError:
                        d[key] = v
            out.append(d)
        return out

    def segment_sweeps(self, run=0):
        """The sweeps of a "segments" protocol run `run` (an index into protocol_runs()),
        those played to their end and whole in the recording, as a dict of arrays, one
        row a sweep in the order played:
          "sweeps": int16 [sweep, sample, channel], each sweep_samples long from its first
              sample (the longest sweep's length: a shorter one goes on at the holding);
              multiply by bit_volts for the channels' units;
          "family_sweep": which of the family each is (from 1), shuffled or not;
          "levels_mv", "durations_ms": [sweep, segment], the potential at the cell and the
              time of each segment as played (events.tsv's sweep lines);
          "first_samples": each sweep's first sample.
        Sort by family_sweep for the family in its own order."""
        r = self.protocol_runs()[run]
        if r.get("kind") != "segments":
            raise ValueError("protocol run %d is of kind \"%s\": protocol_sweeps() gives its sweeps" % (run, r.get("kind")))
        n = r["sweep_samples"]
        lines = {d["sweep"]: d for d in self.protocol_sweep_lines(r["run"])}
        numbers = self.sample_numbers()
        out, fam, levels, durations, firsts = [], [], [], [], []
        for k in range(r["sweeps_begun"]):
            first = r["start_sample"] + k * r["interval_samples"]
            if "end_sample" in r and first + n > r["end_sample"]:
                continue
            row = int(np.searchsorted(numbers, first))
            if row + n > numbers.size or numbers[row] != first or numbers[row + n - 1] != first + n - 1:
                continue
            line = lines.get(k + 1)
            if line is None:
                continue
            out.append(np.asarray(self.samples[row:row + n]))
            fam.append(line["family_sweep"])
            levels.append(line["levels_mv"])
            durations.append(line["durations_ms"])
            firsts.append(first)
        segs = len(r.get("segment", []))
        return {
            "sweeps": np.stack(out) if out else np.empty((0, n, self.num_channels), dtype=np.int16),
            "family_sweep": np.asarray(fam, dtype=np.int64),
            "levels_mv": np.stack(levels) if levels else np.empty((0, segs)),
            "durations_ms": np.stack(durations) if durations else np.empty((0, segs)),
            "first_samples": np.asarray(firsts, dtype=np.int64),
        }

    def ttl_line(self, line):
        """(sample, level) at each change of TTL input `line` (1..8)."""
        bit = (self.ttl_word >> (line - 1)) & 1
        keep = np.r_[True, bit[1:] != bit[:-1]]
        return self.ttl_sample[keep], bit[keep]

    def verify(self):
        problems = []
        nch = self.num_channels
        expected_offset = 0
        prev_end = None
        raw = np.memmap(self.path / "samples.i16", dtype=np.uint8, mode="r")
        for k, rec in enumerate(self.index):
            n, off = int(rec["n_samples"]), int(rec["byte_offset"])
            if off != expected_offset:
                problems.append(f"chunk {k}: byte_offset {off} != {expected_offset}")
            nbytes = n * nch * 2
            if zlib.crc32(raw[off:off + nbytes]) != int(rec["crc32"]):
                problems.append(f"chunk {k}: CRC mismatch")
            gap = prev_end is not None and int(rec["first_sample"]) != prev_end
            if gap != bool(rec["flags"] & FLAG_GAP):
                problems.append(f"chunk {k}: gap flag {bool(rec['flags'] & FLAG_GAP)} but gap={gap}")
            prev_end = int(rec["first_sample"]) + n
            expected_offset = off + nbytes
        tail = raw.size - expected_offset
        if self.ttl_sample.size and np.any(np.diff(self.ttl_sample) <= 0):
            problems.append("TTL edge samples not strictly increasing")
        if self.complete:
            f = self.meta["final"]
            if f["samples"] != self.verified_rows:
                problems.append(f"[final] samples {f['samples']} != indexed {self.verified_rows}")
            if f["chunks"] != self.index.size:
                problems.append(f"[final] chunks {f['chunks']} != {self.index.size}")
            if tail:
                problems.append(f"{tail} bytes past the last index record in a complete recording")
            if self.group is not None and len(self.group) != self.num_channels:
                problems.append(f"[channels] group has {len(self.group)} entries for {self.num_channels} channels")
            if "scale_events" in f:
                n = sum(1 for e in self.events if e[1] == "scale")
                if f["scale_events"] != n:
                    problems.append(f"[final] scale_events {f['scale_events']} != {n} 'scale' lines in events.tsv")
            if "master8_events" in f:
                n = sum(1 for e in self.events if e[1] == "master8")
                if f["master8_events"] != n:
                    problems.append(f"[final] master8_events {f['master8_events']} != {n} 'master8' lines in events.tsv")
            if "settings_changed" in f:
                for kind, key in SETTINGS_EVENTS.items():
                    n = sum(1 for e in self.settings_changes if settings_kind(e) == kind)
                    if key == "leds_failed_events" and key not in f:
                        continue  # written before this key was added
                    if f.get(key) != n:
                        problems.append(f"[final] {key} {f.get(key)} != {n} '{kind}' lines in events.tsv")
                if f["settings_changed"] != bool(self.settings_changes):
                    problems.append(f"[final] settings_changed {f['settings_changed']} but "
                                    f"{len(self.settings_changes)} change(s) in events.tsv")
        return problems, tail


def ch_headstage(r):
    """The headstage of every channel ("" for AUX and ADC)."""
    hs = r.meta["channels"].get("headstage", [])
    return list(hs) + [""] * (r.num_channels - len(hs))


def event_words(text):
    """The key=value words of an events.tsv line's text as a dict (a value in quotes may
    hold spaces; the quotes are taken off). The first word, which has no =, is left out."""
    out = {}
    i, n = 0, len(text)
    while i < n:
        while i < n and text[i] == " ":
            i += 1
        start = i
        while i < n and text[i] not in " =":
            i += 1
        key = text[start:i]
        if i >= n or text[i] != "=":
            continue
        i += 1
        if i < n and text[i] == '"':
            close = text.find('"', i + 1)
            close = n if close < 0 else close
            out[key] = text[i + 1:close]
            i = close + 1
        else:
            j = i
            while i < n and text[i] != " ":
                i += 1
            out[key] = text[j:i]
    return out


def read_events(path):
    """events.tsv as a list of (sample, kind, text) in the order of their samples (those
    of one sample in the file's order); [] if the file is missing. dimna writes the
    lines in that order; a recording made before it did, or a line that came more than
    two seconds late, is put in its place here."""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except FileNotFoundError:
        return []
    out = []
    for line in lines[1:]:
        f = line.split("\t", 2)
        if len(f) >= 2:
            out.append((int(f[0]), f[1], f[2] if len(f) > 2 else ""))
    out.sort(key=lambda e: e[0])
    return out


def main(argv):
    if len(argv) != 2:
        print(__doc__)
        return 2
    r = Recording(argv[1])
    problems, tail = r.verify()
    secs = r.verified_rows / r.sample_rate
    print(f"{r.path}")
    print(f"  {r.num_channels} channels at {r.sample_rate:g} Hz, {r.verified_rows} samples ({secs:.3f} s) "
          f"in {r.index.size} chunks, first sample {r.first_sample}, "
          f"{'complete' if r.complete else 'INTERRUPTED (no [final])'}")
    gaps = int(np.count_nonzero(r.index["flags"] & FLAG_GAP))
    print(f"  gaps: {gaps}, TTL edges: {r.ttl_sample.size}, unverified tail: {tail} bytes")
    if r.index.size > 1:
        dclk = np.diff(r.index["board_clock"].astype(np.int64)) / np.diff(r.index["first_sample"])
        print(f"  board clock per sample: {dclk.mean():.4f} ticks "
              f"(nominal {r.meta['board_clock_hz'] / r.sample_rate:.4f})")
    for p in r.probes:
        n = len({g for g, h in zip(r.group, ch_headstage(r)) if h == p["headstage"] and g >= 0})
        print(f"  probe on {p['headstage']}: {p['name'] or '(unnamed)'}, group = {p['group']!r} ({n} group(s))")
    el = [i for i, k in enumerate(r.kind) if k == "electrode"]
    if el and r.verified_rows:
        x = r.samples[: min(r.verified_rows, int(10 * r.sample_rate)), el].astype(np.float64) * r.bit_volts[el]
        x -= x.mean(axis=0)
        sd = x.std(axis=0)
        print(f"  electrode SD over the first {x.shape[0] / r.sample_rate:.1f} s (uV): "
              f"min {sd.min():.2f}, median {np.median(sd):.2f}, max {sd.max():.2f}")
    start = r.meta.get("start", {})
    if "continues" in start:
        gap = start.get("gap_estimate_s")
        print(f"  continues {start['continues']} (which ends at its sample {start.get('continues_end_sample', '?')}) "
              f"after acquisition was restarted on a read error; "
              f"{'about %.3f s' % gap if gap is not None else 'an unknown time'} not acquired between them "
              f"(host clock estimate); this recording numbers its samples from 0 again")
    reason = r.meta.get("final", {}).get("reason")
    if reason:
        print(f"  stopped: {reason}")
    if r.settings_changes:
        print(f"  WARNING: settings changed during the recording ({len(r.settings_changes)} change(s) in "
              f"events.tsv); [settings] holds the values at the start only:")
        for sample, kind, text in r.settings_changes[:10]:
            print(f"    sample {sample}: {kind} {text}")
        if len(r.settings_changes) > 10:
            print(f"    ... and {len(r.settings_changes) - 10} more")
    scales = [e for e in r.events if e[1] == "scale"]
    if scales:
        print(f"  scales followed the amplifier ({len(scales)} change(s)); signal() applies each from its sample:")
        for sample, kind, text in scales[:10]:
            print(f"    sample {sample}: {text}")
    if "multiclamp" in r.meta:
        hold = r.holding_changes()
        said = lambda mv: "not known" if mv is None else f"{mv:g} mV"
        print(f"  amplifier's holding (voltage clamp): {said(hold[0][1])} at the start"
              + (f", {len(hold) - 1} change(s); command_potential() adds it:" if len(hold) > 1 else ""))
        for sample, mv in hold[1:11]:
            print(f"    sample {sample}: {said(mv)}")
    if "master8" in r.meta:
        m8 = r.meta["master8"]
        if m8.get("paradigm") is not None:
            print(f"  Master-8 at {m8.get('port')}: paradigm {m8['paradigm']} as read at {m8.get('read_at')}"
                  + ("" if m8.get("answering") else ", NOT answering since " + str(m8.get("not_answering_since"))))
            for ch in range(1, 9):
                t = m8.get(f"ch{ch}")
                if t and (t.get("mode") != "OFF" or m8.get(f"out{ch}")):
                    words = ", ".join(f"{k} {t[k]}" for k in ("duration", "delay", "interval") if k in t)
                    to = f" to {m8[f'out{ch}']}" if m8.get(f"out{ch}") else ""
                    print(f"    ch{ch} {t['mode']}{to}: {words}" + (f", pulses {t['pulses']}" if t["mode"] == "TRAIN" else ""))
        else:
            print(f"  Master-8 at {m8.get('port')}: not read")
        for sample, kind, text in [e for e in r.events if e[1] == "master8"][:10]:
            print(f"    sample {sample}: {text}")
    if r.events_dropped:
        print(f"  WARNING: {r.events_dropped} event(s) were never written (their queue was full): "
              f"events.tsv and the counts of settings changes may be short")
    for p in problems:
        print("  PROBLEM:", p)
    print("  OK" if not problems else f"  {len(problems)} problem(s)")
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
