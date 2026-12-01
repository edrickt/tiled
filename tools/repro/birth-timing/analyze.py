#!/usr/bin/env python3
"""Summarize a birth-timing run directory.

Usage: analyze.py <run-dir>

The runner writes one directory per run:
  phase1/{host,poller,ax,tiled}.log   baseline: dev tiled + read-only AX probe
  phase2/{host,poller,ax}.log         simulated write-first path, tiled absent
  phase3/{host,poller,driver,tiled}.log  tile + evict (untile) leg
  meta.txt

All three producers log absolute CFAbsoluteTime, so the logs compare
directly; a birth is keyed by the host's sequence number (`BIRTH-<seq>`
title, host `seq=` field, poller windowNumber).
"""

import os
import re
import statistics
import sys
from datetime import datetime, timezone

CF_EPOCH = datetime(2001, 1, 1, tzinfo=timezone.utc)
# NSLog prints `2026-11-10 11:07:42.736 tiled[...]` (no zone) when stderr
# is a pipe; the local zone is the machine's, which is where the run
# happened. With a zone it is used directly.
NSLOG_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+)\s*([+-]\d{4})? ")
LOCAL_TZ = datetime.now().astimezone().tzinfo


# --------------------------------------------------------------------------
# Parsing helpers
# --------------------------------------------------------------------------


def kv(line):
    out = {}
    for token in line.split():
        if "=" in token:
            key, value = token.split("=", 1)
            out[key] = value
    return out


def rect(text):
    if not text or text == "unreadable" or text == "-":
        return None
    try:
        parts = [float(part) for part in text.split(",")]
    except ValueError:
        return None
    return tuple(parts) if len(parts) == 4 else None


def fmt_rect(value):
    if value is None:
        return "-"
    return "%.1f,%.1f,%.1fx%.1f" % value


def ms(a, b):
    return (a - b) * 1000.0


def stats(values):
    values = [v for v in values if v is not None]
    if not values:
        return None
    ordered = sorted(values)
    index = int(round(0.95 * (len(ordered) - 1)))
    return {
        "n": len(ordered),
        "med": statistics.median(ordered),
        "min": ordered[0],
        "max": ordered[-1],
        "p95": ordered[index],
    }


def stat_line(summary, unit="ms", label=""):
    if summary is None:
        return (label + ": -") if label else "-"
    text = "n=%d med=%.1f%s [%.1f..%.1f] p95=%.1f" % (
        summary["n"], summary["med"], unit, summary["min"], summary["max"],
        summary["p95"])
    return (label + ": " + text) if label else text


def read_text(path):
    try:
        with open(path, "r", errors="replace") as handle:
            return handle.read().splitlines()
    except FileNotFoundError:
        return []


def parse_nslog_time(line):
    match = NSLOG_RE.match(line)
    if not match:
        return None
    stamp = datetime.strptime(match.group(1), "%Y-%m-%d %H:%M:%S.%f")
    if match.group(2):
        local = stamp.replace(
            tzinfo=datetime.strptime(match.group(2), "%z").tzinfo)
    else:
        local = stamp.replace(tzinfo=LOCAL_TZ)
    return (local - CF_EPOCH).total_seconds()


def parse_host(path):
    info = {}
    births = {}
    for line in read_text(path):
        if line.startswith("HOST pid="):
            fields = kv(line)
            info["pid"] = fields.get("pid")
            info["screen_frame"] = rect(fields.get("screenFrame"))
            info["visible_frame"] = rect(fields.get("visibleFrameAX"))
            info["scale"] = fields.get("scale")
            info["ready_t"] = None
        elif line.startswith("HOST birth seq="):
            fields = kv(line)
            try:
                seq = int(fields["seq"])
            except (KeyError, ValueError):
                continue
            record = births.setdefault(seq, {})
            if "beforeOrder" in line:
                record["before_t"] = float(fields["t"])
                record["before_ax"] = rect(fields.get("axFrame"))
            if "afterOrder" in line:
                record["order_t"] = float(fields["t"])
                record["num"] = int(fields.get("num", "-1"))
                record["order_ax"] = rect(fields.get("axFrame"))
    return info, births


def parse_poller(path):
    info = {}
    events = []
    for line in read_text(path):
        if line.startswith("POLL start"):
            fields = kv(line)
            info["pid"] = fields.get("pid")
            info["restrict"] = fields.get("restrict")
            info["start_t"] = float(fields["t"])
        elif line.startswith("POLL t="):
            fields = kv(line)
            bounds = rect(fields.get("bounds"))
            if bounds is None:
                continue
            events.append(
                {
                    "t": float(fields["t"]),
                    "win": int(fields["win"]),
                    "bounds": bounds,
                    "first": fields.get("first") == "1",
                }
            )
        elif line.startswith("POLL end"):
            fields = kv(line)
            info["end_t"] = float(fields["t"])
            info["samples"] = int(fields.get("samples", "0"))
    by_window = {}
    for event in events:
        by_window.setdefault(event["win"], []).append(event)
    for window_events in by_window.values():
        window_events.sort(key=lambda event: event["t"])
    return info, by_window


def parse_ax(path):
    probe = {}
    births = []
    for line in read_text(path):
        if line.startswith("AXPROBE "):
            fields = kv(line)
            kind = line.split()[1]
            probe[kind] = fields
            if kind == "ready":
                probe["ready_t"] = float(fields["t"])
            if kind == "start":
                probe["quarter"] = rect(fields.get("quarter"))
                probe["visible_frame"] = rect(fields.get("visibleFrameAX"))
        elif line.startswith("AXBIRTH "):
            fields = kv(line)
            for key in (
                "tNotify", "tDone", "totalMs", "firstReadMs", "readMs",
                "readPosMs", "readSizeMs", "readTitleMs", "readNumMs",
                "readListMs", "setPosMs", "setSizeMs", "writeDoneMs",
                "verifyMs",
            ):
                if key in fields:
                    try:
                        fields[key] = float(fields[key])
                    except ValueError:
                        pass
            for key in ("num",):
                if key in fields and fields[key].isdigit():
                    fields[key] = int(fields[key])
            title = fields.get("title", "")
            match = re.match(r"BIRTH-(\d+)$", title)
            fields["seq"] = int(match.group(1)) if match else None
            fields["live"] = rect(fields.get("live"))
            fields["target"] = rect(fields.get("target"))
            fields["after"] = rect(fields.get("after"))
            births.append(fields)
    return probe, births


def parse_driver(path):
    events = []
    frames = {}
    for line in read_text(path):
        if not line.startswith("DRIVER "):
            continue
        fields = kv(line)
        name = line.split()[1]
        if "t" not in fields:
            continue
        events.append({"name": name, "t": float(fields["t"])})
        for key in ("frame", "focusedFrame", "wanted"):
            if key in fields:
                frames[(name, key)] = rect(fields[key])
    return events, frames


def parse_tiled_births(path):
    """Tiled's own debug log: creation-notification arrival, birth route and completion."""
    notifications = []
    completions = []
    routes = []
    events = []
    for line in read_text(path):
        if "[DEBUG-birth]" in line:
            timestamp = parse_nslog_time(line)
            match = re.search(r"route=(\w+)", line)
            if timestamp is not None:
                route = match.group(1) if match else None
                routes.append({"t": timestamp, "route": route})
                events.append(
                    {"t": timestamp, "kind": "route" if route else "listdiff",
                     "route": route})
            continue
        if "Tiled: birth: pid handle=" in line:
            timestamp = parse_nslog_time(line)
            if timestamp is not None:
                events.append({"t": timestamp, "kind": "prewrite"})
            continue
        if re.search(r"Tiled: write win\d+ ", line):
            timestamp = parse_nslog_time(line)
            if timestamp is not None:
                events.append({"t": timestamp, "kind": "write"})
            continue
        if re.search(r"Tiled: birth win\d+: (sized to|deferred|refused)", line):
            timestamp = parse_nslog_time(line)
            if timestamp is not None:
                events.append({"t": timestamp, "kind": "sized"})
            continue
        # HEAD logs the raw notification name (`AXWindowCreated`);
        # later builds log the constant. Match either.
        if "[DEBUG-obs]" not in line or "Created" not in line or "arrived" not in line:
            continue
        timestamp = parse_nslog_time(line)
        if timestamp is None:
            continue
        notifications.append(timestamp)
    for line in read_text(path):
        if "birth win" not in line:
            continue
        timestamp = parse_nslog_time(line)
        if timestamp is None:
            continue
        target = None
        match = re.search(r"sized to \(([^)]*)\)", line)
        if match:
            pieces = [piece.strip() for piece in match.group(1).split(",")]
            try:
                target = tuple(float(piece) for piece in pieces)
            except ValueError:
                target = None
        failed = "refused" in line or "no write" in line or "unreadable" in line
        completions.append({"t": timestamp, "target": target, "failed": failed})
    notifications.sort()
    completions.sort(key=lambda entry: entry["t"])
    routes.sort(key=lambda entry: entry["t"])
    events.sort(key=lambda entry: entry["t"])
    return notifications, completions, routes, events


def pair_tiled(births, notifications, completions, routes=None, events=None):
    """Pairs each host birth with the Tiled notification/completion after it."""
    ordered = [birth for birth in births.values() if "order_t" in birth and "num" in birth]
    ordered.sort(key=lambda birth: birth["order_t"])
    routes = routes or []
    events = events or []
    event_index = 0
    notification_index = 0
    completion_index = 0
    route_index = 0
    for birth in ordered:
        while (
            notification_index < len(notifications)
            and notifications[notification_index] < birth["order_t"] - 0.02
        ):
            notification_index += 1
        if notification_index < len(notifications):
            birth["tiled_notify_t"] = notifications[notification_index]
            notification_index += 1
        while (
            completion_index < len(completions)
            and completions[completion_index]["t"] < birth["order_t"]
        ):
            completion_index += 1
        if completion_index < len(completions):
            completion = completions[completion_index]
            birth["tiled_done_t"] = completion["t"]
            birth["tiled_target"] = completion["target"]
            birth["tiled_failed"] = completion["failed"]
            completion_index += 1
        finish = birth.get("tiled_done_t", birth["order_t"] + 1.0)
        while route_index < len(routes) and routes[route_index]["t"] < birth["order_t"] - 0.02:
            route_index += 1
        if route_index < len(routes) and routes[route_index]["t"] <= finish + 0.02:
            birth["tiled_route"] = routes[route_index]["route"]
            route_index += 1
        start = birth.get("tiled_notify_t", birth["order_t"] - 0.02) - 0.02
        end = finish + 0.05
        while event_index < len(events) and events[event_index]["t"] < start:
            event_index += 1
        own_events = []
        probe_index = event_index
        while probe_index < len(events) and events[probe_index]["t"] <= end:
            own_events.append(events[probe_index])
            probe_index += 1
        for event in own_events:
            if event["kind"] == "route" and "tiled_route_t" not in birth:
                birth["tiled_route_t"] = event["t"]
                birth["tiled_route"] = event["route"]
            elif event["kind"] == "listdiff" and "tiled_route_t" not in birth:
                birth["tiled_route_t"] = event["t"]
            elif event["kind"] == "prewrite" and "tiled_prewrite_t" not in birth:
                birth["tiled_prewrite_t"] = event["t"]
            elif event["kind"] == "write" and "tiled_write_t" not in birth:
                birth["tiled_write_t"] = event["t"]
            elif event["kind"] == "sized" and "tiled_sized_t" not in birth:
                birth["tiled_sized_t"] = event["t"]
        event_index = probe_index
    return ordered


def quarter_like(bounds, minimum_width=820.0):
    return bounds is not None and bounds[2] >= minimum_width


def first_quarter_sample(samples):
    for sample in samples:
        if quarter_like(sample["bounds"]):
            return sample
    return None


# --------------------------------------------------------------------------
# Phase 1: baseline births (dev tiled running, read-only AX probe)
# --------------------------------------------------------------------------


def report_phase1(run_dir, out):
    host_info, host_births = parse_host(os.path.join(run_dir, "phase1", "host.log"))
    _, poller_windows = parse_poller(os.path.join(run_dir, "phase1", "poller.log"))
    probe, ax_births = parse_ax(os.path.join(run_dir, "phase1", "ax.log"))
    notifications, completions, routes, events = parse_tiled_births(
        os.path.join(run_dir, "phase1", "tiled.log"))
    ordered = pair_tiled(host_births, notifications, completions, routes, events)
    ax_by_seq = {birth["seq"]: birth for birth in ax_births if birth.get("seq")}
    for birth in ordered:
        for seq, candidate in host_births.items():
            if candidate is birth:
                birth["seq"] = seq
                break

    out.append("")
    out.append("## Phase 1 — baseline births (dev tiled running, read-only AX probe)")
    if host_info.get("visible_frame"):
        visible = host_info["visible_frame"]
        out.append(
            "display: screenFrame=%s visibleFrameAX=%s scale=%s quarter=%.1fx%.1f"
            % (
                fmt_rect(host_info.get("screen_frame")),
                fmt_rect(visible),
                host_info.get("scale"),
                visible[2] / 2.0,
                visible[3] / 2.0,
            ))
    out.append("")
    out.append(
        "| seq | win | order->first ms | first bounds | order->quarter ms | "
        "quarter bounds | samples before quarter | probe notify->done ms | "
        "tiled notify ms | tiled notify->done ms | order->tiled-done ms | tiled route | tiled target |")
    out.append("|---" * 13 + "|")

    intervals_first = []
    intervals_quarter = []
    intervals_settled = []
    probe_totals = []
    probe_notify_latencies = []
    tiled_notify_latencies = []
    tiled_handles = []
    tiled_write_dones = []
    first_ratio = []
    before_quarter_counts = []
    quarter_hits = 0
    first_is_quarter = 0
    read_half = []
    write_half = []
    order_write = []
    after_route_reads = []
    after_route_writes = []
    for birth in ordered:
        sequence = birth.get("seq")
        window = birth["num"]
        samples = [
            sample for sample in poller_windows.get(window, [])
            if sample["t"] >= birth["order_t"] - 0.05]
        first = samples[0] if samples else None
        quarter = first_quarter_sample(samples)
        settled = next(
            (sample for sample in samples
             if sample["bounds"][2] >= 838 and sample["bounds"][3] >= 506),
            None)
        settled_ms = ms(settled["t"], birth["order_t"]) if settled else None
        if settled_ms is not None:
            intervals_settled.append(settled_ms)
        first_ms = ms(first["t"], birth["order_t"]) if first else None
        quarter_ms = ms(quarter["t"], birth["order_t"]) if quarter else None
        before_quarter = (
            len([s for s in samples if s["t"] < quarter["t"]]) if quarter
            else len(samples))
        ax = ax_by_seq.get(sequence, {})
        probe_total = ax.get("totalMs")
        if "tNotify" in ax:
            probe_notify_latencies.append(ms(ax["tNotify"], birth["order_t"]))
        tiled_notify = (
            ms(birth["tiled_notify_t"], birth["order_t"])
            if birth.get("tiled_notify_t") is not None else None)
        tiled_handle = (
            ms(birth["tiled_done_t"], birth["tiled_notify_t"])
            if birth.get("tiled_done_t") is not None
            and birth.get("tiled_notify_t") is not None else None)
        tiled_write_done = (
            ms(birth["tiled_done_t"], birth["order_t"])
            if birth.get("tiled_done_t") is not None else None)
        own = birth.get("order_ax")
        if first and own:
            first_ratio.append(first["bounds"][2] / own[2])
        if first and quarter_like(first["bounds"]):
            first_is_quarter += 1
        # Tiled's own birth path, split where the debug lines allow it. The
        # first logged line after the notification is the route decision
        # (new code) or the pre-write handle log (HEAD); the line that marks
        # the write done is the post-write handle line (new) or the
        # FrameWriter log (HEAD).
        route_t = birth.get("tiled_route_t")
        prewrite_t = birth.get("tiled_prewrite_t")
        write_t = birth.get("tiled_write_t")
        sized_t = birth.get("tiled_sized_t")
        read_mark = route_t or prewrite_t
        if read_mark is not None:
            read_half.append(ms(read_mark, birth["order_t"]))
        write_mark = write_t
        if route_t is not None and sized_t is not None:
            # new code: route line -> post-write handle line (logged after
            # the write completes)
            write_half.append(ms(sized_t, route_t))
            after_route_writes.append(ms(sized_t, route_t))
            order_write.append(ms(sized_t, birth["order_t"]))
        elif prewrite_t is not None and write_t is not None:
            write_half.append(ms(write_t, prewrite_t))
            order_write.append(ms(write_t, birth["order_t"]))
        if route_t is not None:
            after_route_reads.append(ms(route_t, birth["order_t"]))
        if quarter:
            quarter_hits += 1
        for collection, value in (
            (intervals_first, first_ms),
            (intervals_quarter, quarter_ms),
            (probe_totals, probe_total),
            (tiled_notify_latencies, tiled_notify),
            (tiled_handles, tiled_handle),
            (tiled_write_dones, tiled_write_done),
            (before_quarter_counts, before_quarter),
        ):
            if value is not None:
                collection.append(value)
        out.append(
            "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |"
            % (
                sequence,
                window,
                "%.1f" % first_ms if first_ms is not None else "-",
                fmt_rect(first["bounds"]) if first else "-",
                "%.1f" % quarter_ms if quarter_ms is not None else "NO QUARTER",
                fmt_rect(quarter["bounds"]) if quarter else "-",
                before_quarter,
                "%.1f" % probe_total if probe_total is not None else "-",
                "%.1f" % tiled_notify if tiled_notify is not None else "-",
                "%.1f" % tiled_handle if tiled_handle is not None else "-",
                "%.1f" % tiled_write_done if tiled_write_done is not None else "-",
                birth.get("tiled_route") or "-",
                fmt_rect(birth.get("tiled_target")),
            ))
    route_counts = {}
    for birth in ordered:
        route_counts[birth.get("tiled_route") or "-"] = route_counts.get(
            birth.get("tiled_route") or "-", 0) + 1
    out.append("")
    out.append(
        "tiled birth route lines: "
        + ", ".join("%s=%d" % (route, count) for route, count in sorted(route_counts.items())))
    out.append("")
    out.append("First sighting bounds vs the host's own ordered frame (width ratio):")
    out.append("  " + (", ".join("%.3f" % value for value in first_ratio) or "-"))
    out.append("")
    out.append(
        "**(a) orderFront -> first on-screen sighting**: "
        + stat_line(stats(intervals_first)))
    out.append(
        "**(b) first sighting vs host frame**: ratio above (1.0 = already the app's frame)")
    out.append(
        "**(c) orderFront -> first bounds at quarter (w>=820)**: "
        + stat_line(stats(intervals_quarter))
        + "  quarter reached: %d/%d births" % (quarter_hits, len(ordered)))
    if intervals_quarter:
        under = len([value for value in intervals_quarter if value < 16.7])
        over = len([value for value in intervals_quarter if value >= 16.7])
        out.append(
            "  beats first display refresh (<16.7ms): %d/%d; at/after it: %d/%d"
            % (under, len(intervals_quarter), over, len(intervals_quarter)))
        out.append(
            "  bounds samples logged before the quarter: "
            + stat_line(stats(before_quarter_counts), unit=" samples"))
    out.append(
        "orderFront -> settled at the full quarter (w>=838, h>=506): "
        + stat_line(stats(intervals_settled)))
    out.append(
        "first on-screen sighting already at quarter (w>=820): %d/%d births"
        % (first_is_quarter, len(ordered)))
    out.append(
        "orderFront -> tiled's first birth log line (read + decision half): "
        + stat_line(stats(read_half)))
    if after_route_reads:
        out.append(
            "orderFront -> [DEBUG-birth] route= line (new path read half): "
            + stat_line(stats(after_route_reads)))
        out.append(
            "route line -> post-write handle line (new path write half): "
            + stat_line(stats(after_route_writes)))
    out.append(
        "first-log -> write-done (write half): " + stat_line(stats(write_half)))
    out.append(
        "orderFront -> write done (from tiled log): " + stat_line(stats(order_write)))
    out.append(
        "**(d) notification -> AX probe done** (probe-reported total): "
        + stat_line(stats(probe_totals)))
    out.append(
        "  probe notification latency (orderFront -> probe callback): "
        + stat_line(stats(probe_notify_latencies)))
    out.append(
        "  tiled notification latency (orderFront -> tiled's observer): "
        + stat_line(stats(tiled_notify_latencies)))
    out.append(
        "  tiled notify -> birth write done (tiled's own path): "
        + stat_line(stats(tiled_handles)))
    out.append(
        "  orderFront -> tiled birth write done: "
        + stat_line(stats(tiled_write_dones)))
    out.append("")
    out.append("Per-call read costs, phase 1 (contended: tiled reads the same fresh window first):")
    seq_first = [
        birth["readPosMs"] + birth["readSizeMs"]
        for birth in ax_births
        if birth.get("first") == "seq"
        and birth.get("readPosMs", -1) >= 0 and birth.get("readSizeMs", -1) >= 0]
    multi_first = [
        birth.get("firstReadMs") for birth in ax_births
        if birth.get("first") == "multi" and birth.get("firstReadMs") is not None]
    out.append("  first read, two sequential reads (pos+size): " + stat_line(stats(seq_first)))
    out.append("  first read, one CopyMultipleAttributeValues: " + stat_line(stats(multi_first)))
    for key, label in (
        ("firstReadMs", "first read (either variant)"),
        ("readPosMs", "position read"),
        ("readSizeMs", "size read"),
        ("readTitleMs", "title read (later)"),
        ("readNumMs", "window-number read (later)"),
        ("readListMs", "app window-list read"),
    ):
        values = [
            birth.get(key) for birth in ax_births
            if birth.get(key) is not None and birth.get(key, -1) >= 0]
        out.append("  %s: %s" % (label, stat_line(stats(values))))
    out.append("")
    return out


# --------------------------------------------------------------------------
# Phase 2: simulated write-first path (dev tiled absent)
# --------------------------------------------------------------------------


def report_phase2(run_dir, out):
    host_info, host_births = parse_host(os.path.join(run_dir, "phase2", "host.log"))
    _, poller_windows = parse_poller(os.path.join(run_dir, "phase2", "poller.log"))
    probe, ax_births = parse_ax(os.path.join(run_dir, "phase2", "ax.log"))

    out.append("")
    out.append("## Phase 2 — simulated write-first path (dev tiled NOT running, probe is the only AX client)")
    if host_info.get("visible_frame"):
        visible = host_info["visible_frame"]
        out.append(
            "display: visibleFrameAX=%s quarter=%.1fx%.1f"
            % (fmt_rect(visible), visible[2] / 2.0, visible[3] / 2.0))
    out.append("")
    out.append(
        "The probe plays the proposed gateway: on kAXWindowCreatedNotification, read the live "
        "frame once, then write the quarter target immediately. Variants alternate by birth.")
    out.append("")
    out.append(
        "| seq | variant | order->notify ms | notify->read ms | notify->write-done ms | "
        "order->write-done ms | read pos/size ms | setPos ms | setSize ms | "
        "order->first sighting ms | first bounds | order->quarter ms | after==target |")
    out.append("|---" * 13 + "|")

    by_seq = {birth["seq"]: birth for birth in ax_births if birth.get("seq")}
    sequence_by_num = {}
    for seq, birth in host_births.items():
        if "num" in birth:
            sequence_by_num[birth["num"]] = seq
    rows = []
    variant_write_done = {}
    variant_order_done = {}
    variant_quarter = {}
    variant_first = {}
    seq_read_costs = []
    multi_read_costs = []
    set_pos_costs = []
    set_size_costs = []
    verification_ok = 0
    verification_total = 0
    for seq in sorted(host_births):
        host_birth = host_births[seq]
        probe_birth = by_seq.get(seq)
        if probe_birth is None or "order_t" not in host_birth:
            continue
        window = host_birth.get("num")
        samples = [
            sample for sample in poller_windows.get(window, [])
            if sample["t"] >= host_birth["order_t"] - 0.05]
        first = samples[0] if samples else None
        quarter = first_quarter_sample(samples)
        first_ms = ms(first["t"], host_birth["order_t"]) if first else None
        quarter_ms = ms(quarter["t"], host_birth["order_t"]) if quarter else None
        order_notify = ms(probe_birth["tNotify"], host_birth["order_t"])
        order_done = ms(probe_birth["tDone"], host_birth["order_t"])
        variant = probe_birth.get("variant", "?")
        variant_write_done.setdefault(variant, []).append(probe_birth["writeDoneMs"])
        variant_order_done.setdefault(variant, []).append(order_done)
        if quarter_ms is not None:
            variant_quarter.setdefault(variant, []).append(quarter_ms)
        if first_ms is not None:
            variant_first.setdefault(variant, []).append(first_ms)
        if probe_birth.get("readPosMs", -1) >= 0:
            seq_read_costs.append(probe_birth["readPosMs"] + probe_birth["readSizeMs"])
            if probe_birth.get("setPosMs", -1) >= 0:
                set_pos_costs.append(probe_birth["setPosMs"])
        else:
            multi_read_costs.append(probe_birth["readMs"])
        if probe_birth.get("setSizeMs", -1) >= 0:
            set_size_costs.append(probe_birth["setSizeMs"])
        after = probe_birth.get("after")
        target = probe_birth.get("target")
        verified = "-"
        if after and target:
            verification_total += 1
            deviation = max(abs(after[i] - target[i]) for i in range(4))
            verification_ok += 1 if deviation <= 1.0 else 0
            verified = "yes" if deviation <= 1.0 else "no(%.1f)" % deviation
        rows.append(
            "| %s | %s | %.1f | %.1f | %.1f | %.1f | %.1f/%.1f | %s | %.1f | %s | %s | %s | %s |"
            % (
                seq,
                variant,
                order_notify,
                probe_birth["readMs"],
                probe_birth["writeDoneMs"],
                order_done,
                probe_birth.get("readPosMs", -1),
                probe_birth.get("readSizeMs", -1),
                "%.2f" % probe_birth["setPosMs"] if probe_birth.get("setPosMs", -1) >= 0 else "-",
                probe_birth["setSizeMs"],
                "%.1f" % first_ms if first_ms is not None else "-",
                fmt_rect(first["bounds"]) if first else "-",
                "%.1f" % quarter_ms if quarter_ms is not None else "NO QUARTER",
                verified,
            ))
    out.extend(rows)
    out.append("")
    out.append("Per-variant tail (the decisive shape: does the write land before the first refresh?):")
    out.append("")
    out.append("| variant | notify->write-done ms | order->write-done ms | order->first sighting ms | order->quarter ms |")
    out.append("|---|---|---|---|---|")
    for variant in ("seq+pair", "seq+size", "multi+pair", "multi+size"):
        if variant not in variant_write_done:
            continue
        out.append(
            "| %s | %s | %s | %s | %s |"
            % (
                variant,
                stat_line(stats(variant_write_done[variant])),
                stat_line(stats(variant_order_done[variant])),
                stat_line(stats(variant_first.get(variant))),
                stat_line(stats(variant_quarter.get(variant))),
            ))
    out.append("")
    out.append(
        "**Read variant on a fresh window** (first AX call of any client):")
    out.append("  two sequential reads (pos+size): " + stat_line(stats(seq_read_costs)))
    out.append("  one CopyMultipleAttributeValues: " + stat_line(stats(multi_read_costs)))
    out.append("")
    out.append("**Write cost**:")
    out.append("  setPosition: " + stat_line(stats(set_pos_costs)))
    out.append("  setSize: " + stat_line(stats(set_size_costs)))
    out.append("  after == target within 1pt: %d/%d" % (verification_ok, verification_total))
    out.append("")
    return out


# --------------------------------------------------------------------------
# Phase 3: tile + evict (untile) leg
# --------------------------------------------------------------------------


def transition_list(samples, leg_start, leg_end):
    """Bounds changes in [leg_start, leg_end], with the baseline before it."""
    before = [sample for sample in samples if sample["t"] <= leg_start]
    baseline = before[-1] if before else None
    changes = [sample for sample in samples if leg_start < sample["t"] <= leg_end]
    rows = []
    previous_t = baseline["t"] if baseline else leg_start
    previous_bounds = baseline["bounds"] if baseline else None
    for sample in changes:
        rows.append(
            {
                "dt": ms(sample["t"], leg_start),
                "interval": ms(sample["t"], previous_t),
                "from": previous_bounds,
                "to": sample["bounds"],
            }
        )
        previous_t = sample["t"]
        previous_bounds = sample["bounds"]
    return baseline, rows


def report_phase3(run_dir, out):
    host_info, host_births = parse_host(os.path.join(run_dir, "phase3", "host.log"))
    _, poller_windows = parse_poller(os.path.join(run_dir, "phase3", "poller.log"))
    driver_events, driver_frames = parse_driver(os.path.join(run_dir, "phase3", "driver.log"))

    out.append("")
    out.append("## Phase 3 — tile (⌥⇧U) then evict/untile (⌥⇧⌫)")
    events = {event["name"]: event["t"] for event in driver_events}
    if not events:
        out.append("  (no driver log — phase 3 did not run)")
        return out
    out.append(
        "  driver: preResize=%s click=%s tileKey=%s untileKey=%s done=%s"
        % (
            fmt_rect(driver_frames.get(("preResize", "frame"))),
            "%.3f" % events.get("click", 0),
            "%.3f" % events.get("tileKey", 0),
            "%.3f" % events.get("untileKey", 0),
            "%.3f" % events.get("done", 0),
        ))
    out.append(
        "  AX frames: resolved=%s afterPreResize=%s afterTile=%s afterUntile=%s"
        % (
            fmt_rect(driver_frames.get(("start", "frame"))),
            fmt_rect(driver_frames.get(("preResize", "frame"))),
            fmt_rect(driver_frames.get(("tiled", "frame"))),
            fmt_rect(driver_frames.get(("done", "frame"))),
        ))
    out.append(
        "  hotkey to AX-observed tile frame: %.1f ms; hotkey to AX-observed untile frame: %.1f ms"
        % (
            ms(events.get("tiled", 0), events.get("tileKey", 0)),
            ms(events.get("done", 0), events.get("untileKey", 0)),
        ))

    # The polled window is the one the driver targeted: the last birth
    # (the driver targets the last afterOrder window).
    ordered = [birth for birth in host_births.values() if "order_t" in birth and "num" in birth]
    ordered.sort(key=lambda birth: birth["order_t"])
    if ordered:
        window = ordered[-1]["num"]
    samples = poller_windows.get(window, []) if window else []
    out.append("  polled window: %s (%d samples)" % (window, len(samples)))

    tile_key = events.get("tileKey")
    untile_key = events.get("untileKey")
    done = events.get("done", 0) + 0.3
    if tile_key is None or untile_key is None:
        return out

    baseline, tile_changes = transition_list(samples, tile_key, untile_key)
    _, untile_changes = transition_list(samples, untile_key, done)

    def show(label, base, changes):
        out.append("")
        out.append("  %s" % label)
        if base:
            out.append("    start (last sample before the hotkey): %s" % fmt_rect(base["bounds"]))
        if not changes:
            out.append("    NO on-screen bounds change observed")
            return
        for index, change in enumerate(changes, 1):
            out.append(
                "    change %d: +%.1f ms from hotkey (+%.1f ms from previous change): %s -> %s"
                % (
                    index,
                    change["dt"],
                    change["interval"],
                    fmt_rect(change["from"]),
                    fmt_rect(change["to"]),
                ))

    show("TILE leg (⌥⇧U):", baseline, tile_changes)
    # The untile leg's baseline: last sample before the untile hotkey.
    untile_base = [sample for sample in samples if sample["t"] <= untile_key]
    show("UNTILE/EVICT leg (⌥⇧⌫):", untile_base[-1] if untile_base else None, untile_changes)
    out.append("")
    total_changes = len(tile_changes) + len(untile_changes)
    out.append(
        "  on-screen changes: tile leg=%d, untile leg=%d, total=%d"
        % (len(tile_changes), len(untile_changes), total_changes))
    if untile_changes:
        intervals = [change["interval"] for change in untile_changes]
        out.append(
            "  untile leg intervals between consecutive changes: "
            + ", ".join("%.1f ms" % value for value in intervals))
        intermediate = len(untile_changes) > 1
        out.append(
            "  untile passed through %s -> %s"
            % (
                "an intermediate frame" if intermediate else "no intermediate frame",
                "direct single change" if not intermediate else "multiple changes",
            ))
        final = untile_changes[-1]["to"]
        out.append("  final untile bounds: %s" % fmt_rect(final))
    out.append("")
    return out


# --------------------------------------------------------------------------
# Phase 4: birth in an app that already owns a tiled window
# --------------------------------------------------------------------------


def report_phase4(run_dir, out):
    phase = os.path.join(run_dir, "phase4")
    if not os.path.isdir(phase):
        return out
    host_info, host_births = parse_host(os.path.join(phase, "host.log"))
    _, poller_windows = parse_poller(os.path.join(phase, "poller.log"))
    _, ax_births = parse_ax(os.path.join(phase, "ax.log"))
    notifications, completions, routes, events = parse_tiled_births(
        os.path.join(phase, "tiled.log"))
    ordered = pair_tiled(host_births, notifications, completions, routes, events)
    for birth in ordered:
        for seq, candidate in host_births.items():
            if candidate is birth:
                birth["seq"] = seq
                break
    ax_by_seq = {birth["seq"]: birth for birth in ax_births if birth.get("seq")}
    driver_events, driver_frames = parse_driver(os.path.join(phase, "driver.log"))
    events = {event["name"]: event["t"] for event in driver_events}

    out.append("")
    out.append("## Phase 4 — birth in a host app that already owns a managed, tiled window")
    out.append(
        "  window 1 was tiled at t=%.3f (driver tile frame %s); window 2 was born after it."
        % (events.get("tileKey", 0), fmt_rect(driver_frames.get(("tiled", "frame")))))
    out.append("")
    out.append(
        "| seq | order->first ms | first bounds | order->quarter ms | quarter bounds | "
        "tiled route | notify->done ms | order->tiled-done ms |")
    out.append("|---" * 8 + "|")
    for birth in ordered:
        window = birth["num"]
        samples = [
            sample for sample in poller_windows.get(window, [])
            if sample["t"] >= birth["order_t"] - 0.05]
        first = samples[0] if samples else None
        quarter = first_quarter_sample(samples)
        first_ms = ms(first["t"], birth["order_t"]) if first else None
        quarter_ms = ms(quarter["t"], birth["order_t"]) if quarter else None
        ax = ax_by_seq.get(birth.get("seq"), {})
        probe_total = ax.get("totalMs")
        tiled_write_done = (
            ms(birth["tiled_done_t"], birth["order_t"])
            if birth.get("tiled_done_t") is not None else None)
        out.append(
            "| %s | %s | %s | %s | %s | %s | %s | %s |"
            % (
                birth.get("seq"),
                "%.1f" % first_ms if first_ms is not None else "-",
                fmt_rect(first["bounds"]) if first else "-",
                "%.1f" % quarter_ms if quarter_ms is not None else "NO QUARTER",
                fmt_rect(quarter["bounds"]) if quarter else "-",
                birth.get("tiled_route") or "-",
                "%.1f" % probe_total if probe_total is not None else "-",
                "%.1f" % tiled_write_done if tiled_write_done is not None else "-",
            ))
    out.append("")
    return out


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------


def main():
    if len(sys.argv) < 2:
        print("usage: analyze.py <run-dir>")
        return 2
    run_dir = sys.argv[1]
    out = []
    out.append("# Birth-timing run summary")
    out.append("")
    out.append("run: %s" % os.path.abspath(run_dir))
    meta_path = os.path.join(run_dir, "meta.txt")
    for line in read_text(meta_path):
        out.append("  " + line)

    report_phase1(run_dir, out)
    report_phase2(run_dir, out)
    report_phase3(run_dir, out)
    report_phase4(run_dir, out)

    text = "\n".join(out) + "\n"
    with open(os.path.join(run_dir, "summary.txt"), "w") as handle:
        handle.write(text)
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
