#!/usr/bin/env python3
"""Run the Debug timeline preview on an unlocked Mac with a visible display."""
import argparse
import json
import math
import os
from pathlib import Path
import plistlib
import shutil
import statistics
import subprocess
import sys
import uuid

def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * fraction) - 1]


def trace_records(log, prefix):
    for line in log.read_text().splitlines():
        if line.startswith(prefix):
            yield dict(item.split("=", 1) for item in line.split() if "=" in item)


def check_latency(log):
    latency = {"cold": [], "warm": []}
    attempts = {"cold": 0, "warm": 0}
    temperature = None
    first_cold = None
    for record in trace_records(log, "timeline-"):
        if "sample" in record:
            temperature = record["sample"]
            attempts[temperature] += 1
        if "sample-failure" in record:
            temperature = None
        if "latency_ms" in record:
            if temperature is None or int(record["frame"]) <= int(record["start"]):
                raise ValueError("First advance lacks a valid playback request")
            value = float(record["latency_ms"])
            if temperature == "cold" and attempts[temperature] == 1:
                first_cold = value
            latency[temperature].append(value)
            temperature = None
    errors = []
    for temperature, limit in (("cold", 1000), ("warm", 200)):
        values = latency[temperature]
        failed = attempts[temperature] - len(values)
        unattempted = 20 - attempts[temperature]
        print(f"{temperature}: succeeded={len(values)} failed={failed} unattempted={unattempted}")
        if temperature == "cold" and attempts[temperature] > 0:
            if first_cold is not None:
                print(f"first start in the process={first_cold:.1f} ms")
            else:
                print("first start in the process: no measured advance")
        if len(values) != 20 or min(values) <= 0:
            errors.append(f"{temperature}: incomplete round; P95 unavailable")
            continue
        p95 = percentile(values, 0.95)
        print(f"{temperature}: median={statistics.median(values):.1f} ms "
              f"P95={p95:.1f} ms max={max(values):.1f} ms")
        if p95 > limit:
            errors.append(f"{temperature}: P95 exceeds {limit} ms")
    if errors:
        raise ValueError(". ".join(errors))


def check_playback(log, output, audio_configured):
    layout, = trace_records(log, "timeline-verification layout ")
    records = [record for record in trace_records(log, "timeline-preview ")
               if "frame" in record and float(record.get("presented", "0")) > 0]
    count = int(layout["frames"])
    indices = [int(record["frame"]) for record in records]
    if len(indices) < 2:
        raise ValueError(f"Metal presentation timing unavailable: {len(indices)} confirmed advancing frames")
    if indices != sorted(set(indices)) or indices[-1] >= count:
        raise ValueError("Expected strictly increasing Metal presentation frame indices within the export")
    terminal_confirmed = indices[-1] == count - 1
    first, last = records[0], records[-1]
    drift = ((float(last["presented"]) - float(first["presented"]))
             - (float(last["media"]) - float(first["media"]))) * 1000
    lateness = [float(record["late_ms"]) for record in records]
    print(f"Presented {len(records)} advances of {count - 1}. "
          f"P95 lateness={percentile(lateness, 0.95):.1f} ms. "
          f"First-to-last confirmed drift={drift:.1f} ms.")
    if not terminal_confirmed:
        tail = count - 1 - indices[-1]
        print(f"Unconfirmed tail: {tail} frames ({tail / float(layout['fps']):.3f} s) "
              f"after frame {indices[-1]} through frame {count - 1}.")
    gaps = [
        (prior_index, next_index, (float(current["presented"]) - float(prior["presented"])) * 1000)
        for prior_index, next_index, prior, current in zip(indices, indices[1:], records, records[1:])
    ]
    longest = max(gap for _, _, gap in gaps)
    largest_skip = max(current - prior - 1 for prior, current in zip([0, *indices], indices))
    print(f"Longest presentation interval={longest:.1f} ms. Largest consecutive skip={largest_skip} frames.")
    if abs(drift) > 100:
        raise ValueError("First-to-last presentation drift exceeds 100 ms")

    if audio_configured:
        audio_offsets = [abs(float(record["audio_minus_video_ms"])) for record in records
                         if "audio_minus_video_ms" in record]
        if len(audio_offsets) != len(records):
            raise ValueError("Missing audio clock samples")
        audio_p95 = percentile(audio_offsets, 0.95)
        print(f"A/V timebase offset P95={audio_p95:.1f} ms")
        if audio_p95 > 100:
            raise ValueError("A/V timebase offset P95 exceeds 100 ms")

    captures = sorted(output.glob("*.png"))
    captured_indices = {int(path.stem.rsplit("-", 1)[1]) for path in captures}
    if not captured_indices <= set(indices):
        raise ValueError("A drawable capture has no corresponding presentation")
    groups = list(trace_records(log, "timeline-verification group="))
    if not groups:
        raise ValueError("Missing boundary ranges derived from the export timeline")
    coverage = [(group["group"], range(int(group["first"]), int(group["last"]) + 1)) for group in groups]
    fade_ranges = [frames for label, frames in coverage if "-fade-" in label]
    dip_ranges = [frames for label, frames in coverage if label.endswith("-dip")]
    motion = layout.get("motion") == "true"
    fade_gaps, static_gaps, motion_gaps = [], [], []
    for prior, current, gap in gaps:
        touches_fade = any(prior < frames.stop and current >= frames.start for frames in fade_ranges)
        within_dip = any(prior in frames and current in frames for frames in dip_ranges)
        touches_dip = any(prior < frames.stop and current >= frames.start for frames in dip_ranges)
        if touches_fade:
            fade_gaps.append(gap)
        if motion and not within_dip:
            motion_gaps.append(gap)
        if within_dip or (not motion and not touches_fade and not touches_dip):
            static_gaps.append(gap)
    def report_gaps(label, values):
        if values:
            print(f"{label}: longest interval={max(values):.1f} ms, P95={percentile(values, 0.95):.1f} ms")
    report_gaps("Intervals touching a fade", fade_gaps)
    report_gaps("Intervals with unchanged pixels", static_gaps)
    report_gaps("Motion-enabled intervals outside background holds", motion_gaps)

    presented_set = set(indices)
    boundary = [(label, frames) for label, frames in coverage if "-motion-" not in label]
    missed = [label for label, frames in boundary if not presented_set.intersection(frames)]
    no_pixels = [label for label, frames in coverage if not captured_indices.intersection(frames)]
    boundary_pixels = sum(bool(captured_indices.intersection(frames)) for _, frames in boundary)
    print(f"Boundary pixel coverage={boundary_pixels}/{len(boundary)}. Entire intervals missed={len(missed)}.")
    errors = []
    if not terminal_confirmed:
        errors.append(f"No drawable presentation confirmed for final frame {count - 1}")
    if missed:
        errors.append("Entire intervals without a presented frame: " + ", ".join(missed))
    if no_pixels:
        errors.append("Intervals without a captured drawable: " + ", ".join(no_pixels))
    if not terminal_confirmed:
        raise ValueError(". ".join(errors))

    motion_pairs = []
    if motion:
        sections = dict(coverage)
        for label, frames in coverage:
            if label.endswith("-motion-early"):
                early = captured_indices.intersection(frames)
                late = captured_indices.intersection(sections[label.removesuffix("early") + "late"])
                if early and late:
                    motion_pairs.append([min(early), min(late)])
        print(f"Motion pairs captured={len(motion_pairs)}/{sum(label.endswith('-motion-early') for label in sections)}.")
    script = Path(__file__).with_name("compare-timeline-preview.swift")
    subprocess.run(
        ["swift", str(script), str(output / "reference.mp4"), layout["fps"], str(count),
         layout["width"], layout["height"], *(str(path) for path in captures)],
        check=True,
        env={**os.environ, "REELFLOW_PREVIEW_MOTION_PAIRS": json.dumps(motion_pairs)},
    )
    if errors:
        raise ValueError(". ".join(errors))


def check_window_samples(log, output):
    layout, = trace_records(log, "timeline-verification layout ")
    samples = list(trace_records(log, "timeline-window sample="))
    groups = list(trace_records(log, "timeline-verification group="))
    if not samples:
        raise ValueError("No ScreenCaptureKit samples from the visible verification window")
    group_ranges = {group["group"]: (int(group["first"]), int(group["last"])) for group in groups}
    plan = []
    for sample in samples:
        name = sample["sample"]
        first, last = int(sample["first"]), int(sample["last"])
        group_first, group_last = group_ranges[name]
        if not group_first <= first <= last <= group_last:
            raise ValueError(f"Window sample bracket is outside its group: {name}")
        plan.append({"group": name, "file": str(output / "window-samples" / sample["file"]),
                     "first": first, "last": last})
    fallbacks = list(trace_records(log, "timeline-preview presentation-fallback "))
    first_fallback = min((int(event["media-frame"]) for event in fallbacks), default=None)
    appkit_samples = sum(first_fallback is not None and int(sample["before"]) >= first_fallback for sample in samples)
    print(f"Window samples={len(plan)}. Samples at or after AppKit fallback={appkit_samples}. "
          "Metal presentation timing is assessed separately.")
    script = Path(__file__).with_name("compare-timeline-preview.swift")
    subprocess.run(
        ["swift", str(script), str(output / "reference.mp4"), layout["fps"], layout["frames"],
         layout["width"], layout["height"]],
        check=True,
        env={**os.environ, "REELFLOW_PREVIEW_WINDOW_PLAN": json.dumps({"samples": plan, "groups": list(group_ranges)})},
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("debug_app", type=Path, help="path to the built Debug ReelFlow.app")
    parser.add_argument("fixtures", type=Path, help="directory with exactly 20 JPEGs, sorted by file name")
    parser.add_argument("output", type=Path, help="new directory for the traces and comparison artifacts")
    parser.add_argument("--rounds", type=int, default=2, help="complete cold/warm rounds in separate app processes")
    parser.add_argument("--template", type=Path, help="use the render settings from a ReelFlow JSON template")
    parser.add_argument("--only", choices=("latency", "playback", "motion"), help="run one verification phase")
    parser.add_argument("--with-motion", action="store_true", help="also verify a full playback with Ken Burns enabled")
    parser.add_argument("--window-samples", action="store_true", help="also compare actual own-window pixels independently of Metal timing")
    parser.add_argument("--music", type=Path, help="local music to loop in the full playback comparison")
    parser.add_argument("--shutter", action="store_true", help="include the built-in shutter in the full comparison")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True)
    app = output / "ReelFlow-Verification.app"
    shutil.copytree(args.debug_app.resolve(), app, symlinks=True)
    info = app / "Contents/Info.plist"
    with info.open("rb") as stream:
        metadata = plistlib.load(stream)
    metadata["CFBundleIdentifier"] += ".TimelineVerification." + uuid.uuid4().hex
    with info.open("wb") as stream:
        plistlib.dump(metadata, stream)
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)

    if args.rounds < 1:
        parser.error("--rounds requires a positive integer")
    modes = []
    if args.only in (None, "latency"):
        modes.extend(("latency", f"latency-{step}") for step in range(1, args.rounds + 1))
    if args.only in (None, "playback"):
        modes.append(("playback", "playback"))
    if args.only == "motion" or (args.with_motion and args.only != "latency"):
        modes.append(("motion", "motion"))
    failures = []
    for mode, directory in modes:
        print(f"Running {directory}")
        run_dir = output / directory
        run_dir.mkdir()
        env = dict(REELFLOW_PREVIEW_FIXTURES=str(args.fixtures.resolve()),
                   REELFLOW_PREVIEW_VERIFICATION_OUTPUT=str(run_dir),
                   LLVM_PROFILE_FILE=str(run_dir / "coverage-%p.profraw"),
                   NSQuitAlwaysKeepsWindows="NO")
        arguments = ["-verify-timeline-preview", "-timeline-preview-trace",
                     "-timeline-preview-quit-when-done", "-ApplePersistenceIgnoreState", "YES"]
        if args.template:
            env["REELFLOW_PREVIEW_TEMPLATE"] = str(args.template.resolve())
        if mode in ("playback", "motion"):
            arguments += ["-timeline-preview-trace-frames"]
            env["REELFLOW_PREVIEW_CAPTURE_DIRECTORY"] = str(run_dir)
            if args.window_samples:
                env["REELFLOW_PREVIEW_WINDOW_CAPTURE_DIRECTORY"] = str(run_dir / "window-samples")
            if mode == "motion":
                env["REELFLOW_PREVIEW_MOTION"] = "1"
            if args.music:
                env["REELFLOW_PREVIEW_MUSIC"] = str(args.music.resolve())
            if args.shutter:
                env["REELFLOW_PREVIEW_SHUTTER"] = "1"

        log = run_dir / "trace.log"
        log.touch()
        errors = run_dir / "app-stderr.log"
        errors.touch()
        command = ["open", "-n", "-F", "-W", "-a", str(app), "--stdout", str(log), "--stderr", str(errors)]
        for key, value in env.items():
            command.extend(["--env", f"{key}={value}"])
        try:
            subprocess.run([*command, "--args", *arguments], check=True, timeout=180)
        except subprocess.SubprocessError as error:
            failures.append(directory + " (app completion)")
            print(f"App launch or completion error: {error}")
        complete = "timeline-verification done" in log.read_text()
        try:
            if mode == "latency":
                check_latency(log)
            elif complete:
                check_playback(log, run_dir, bool(args.music or args.shutter))
            if not complete:
                raise ValueError("Verification ended early")
        except (ValueError, subprocess.SubprocessError) as error:
            failures.append(directory + (" (Metal)" if mode != "latency" else ""))
            print(f"{error}. Raw trace: {log}")
        if args.window_samples and mode != "latency":
            try:
                if not complete:
                    raise ValueError("Visible window playback ended early")
                check_window_samples(log, run_dir)
            except (ValueError, subprocess.SubprocessError) as error:
                failures.append(directory + " (window pixels)")
                print(f"{error}. Raw trace: {log}")
        if "environment-blocked:" in log.read_text():
            print("Desktop verification stopped because the ordinary window lost active visibility.")
            break
    if failures:
        sys.exit("Unsuccessful phases: " + ", ".join(failures))



if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
