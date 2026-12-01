#!/usr/bin/env python3
"""Run the Debug timeline preview on an unlocked Mac with a visible display."""
import argparse
import math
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
    records = [record for record in trace_records(log, "timeline-preview ") if "frame" in record]
    count = int(layout["frames"])
    indices = [int(record["frame"]) for record in records]
    if len(indices) < 2 or indices[-1] != count - 1 or indices != sorted(set(indices)):
        raise ValueError("Presented frame indices must advance through the last sample")
    first, last = records[0], records[-1]
    drift = ((float(last["presented"]) - float(first["presented"]))
             - (float(last["media"]) - float(first["media"]))) * 1000
    lateness = [float(record["late_ms"]) for record in records]
    print(f"Presented {len(records)} advances of {count - 1}. "
          f"P95 lateness={percentile(lateness, 0.95):.1f} ms. "
          f"First-to-last drift={drift:.1f} ms.")
    longest = max(
        (float(current["presented"]) - float(prior["presented"])) * 1000
        for prior, current in zip(records, records[1:])
    )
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
    presented_set = set(indices)
    missed = [label for label, frames in coverage if not presented_set.intersection(frames)]
    no_pixels = [label for label, frames in coverage if not captured_indices.intersection(frames)]
    print(f"Boundary pixel coverage={len(groups) - len(no_pixels)}/{len(groups)}. "
          f"Entire intervals missed={len(missed)}.")
    errors = []
    if missed:
        errors.append("Entire intervals without a presented frame: " + ", ".join(missed))
    if no_pixels:
        errors.append("Intervals without a captured drawable: " + ", ".join(no_pixels))
    if longest > 200:
        errors.append("Visible playback exceeded a 200 ms frame interval")
    if len(records) < (count - 1) * 0.9:
        errors.append("Visible playback fell below 90% of output cadence")
    script = Path(__file__).with_name("compare-timeline-preview.swift")
    subprocess.run(
        ["swift", str(script), str(output / "reference.mp4"), layout["fps"], str(count),
         layout["width"], layout["height"], *(str(path) for path in captures)],
        check=True,
    )
    if errors:
        raise ValueError(". ".join(errors))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("debug_app", type=Path, help="path to the built Debug ReelFlow.app")
    parser.add_argument("fixtures", type=Path, help="directory with exactly 20 JPEGs, sorted by file name")
    parser.add_argument("output", type=Path, help="new directory for the traces and comparison artifacts")
    parser.add_argument("--rounds", type=int, default=2, help="complete cold/warm rounds in separate app processes")
    parser.add_argument("--template", type=Path, help="use the render settings from a ReelFlow JSON template")
    parser.add_argument("--only", choices=("latency", "playback"), help="run one verification phase")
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
    if args.only != "playback":
        modes.extend(("latency", f"latency-{step}") for step in range(1, args.rounds + 1))
    if args.only != "latency":
        modes.append(("playback", "playback"))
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
        if mode == "playback":
            arguments += ["-timeline-preview-trace-frames"]
            env["REELFLOW_PREVIEW_CAPTURE_DIRECTORY"] = str(run_dir)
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
            print(f"App launch or completion error: {error}")
        try:
            if mode == "latency":
                check_latency(log)
            elif "timeline-verification done" in log.read_text():
                check_playback(log, run_dir, bool(args.music or args.shutter))
            if "timeline-verification done" not in log.read_text():
                raise ValueError("Verification ended early")
        except (ValueError, subprocess.SubprocessError) as error:
            failures.append(directory)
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
