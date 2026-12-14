"""Frozen, serialized startup/weave experiments. Run nothing else on the machine meanwhile.

--prepare-only copies the inputs and writes freeze.json without running Julia.
The sysimage is --sysimage when given, otherwise the standard file of the
release next to --julia (lib/julia/sys.dll, sys.so or sys.dylib for Windows,
Linux or macOS). Every frozen command passes the same image as --sysimage.
--process-timeout-seconds sets each job deadline at preparation (default 180,
positive finite seconds up to 2700). Execution overrides are refused.
--execute-frozen then runs the commands listed there, once per output directory.
No installation, resolution or configuration changes.
"""
import argparse
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import time
import csv


ENVIRONMENT_KEYS = ("JULIA_NUM_THREADS", "JULIA_CPU_TARGET", "JULIA_DEPOT_PATH", "JULIA_PROJECT")
MODES = ("plain", "mutable", "typed", "whole", "pipeline")
FIXTURES = ("startup_weave.jl", "weave_stages.jl", "run_startup_weave.py")
# Standard sysimage of a Julia release, relative to the directory above bin/.
SYSIMAGES = {"Windows": ("lib/julia/sys.dll",), "Linux": ("lib/julia/sys.so",),
             "Darwin": ("lib/julia/sys.dylib",)}


def resolve_sysimage(julia, explicit):
    """Return (sysimage, error). Inspects files only; never starts Julia."""
    if explicit is not None:
        if explicit.is_file():
            return explicit.resolve(strict=True), None
        return None, f"--sysimage {explicit} is not a file"
    system = platform.system()
    candidates = [julia.parent.parent / name for name in SYSIMAGES.get(system, ())]
    for candidate in candidates:
        if candidate.is_file():
            return candidate.resolve(strict=True), None
    if not candidates:
        return None, f"no standard sysimage layout for {system!r}; pass --sysimage PATH"
    return None, ("standard sysimage not found (" + ", ".join(map(str, candidates)) +
                  "); pass --sysimage PATH")


def running_runner():
    return Path(__file__).resolve()


def sha(path):
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1 << 20):
            hasher.update(chunk)
    return hasher.hexdigest()


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n",
                    encoding="utf-8", newline="\n")


def hashes(paths):
    return {str(path): sha(path) for path in paths}


def current_environment():
    """Frozen environment variables; None means unset, which differs from empty."""
    return {k: os.environ.get(k) for k in ENVIRONMENT_KEYS}


def cpu_times():
    if os.name != "nt":
        return None
    idle, kernel, user = (ctypes.c_ulonglong() for _ in range(3))
    ok = ctypes.windll.kernel32.GetSystemTimes(ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user))
    return dict(idle=idle.value, kernel=kernel.value, user=user.value) if ok else None


METRICS = ("seconds", "bytes", "allocations", "gctime", "compile_seconds", "recompile_seconds")


def metric_value(text, metric):
    """A finite non-negative number; the caller treats NA (or no value) before calling this."""
    try:
        value = float(text)
    except (TypeError, ValueError):
        raise ValueError(f"{metric} is not a number: {text!r}") from None
    if not math.isfinite(value) or value < 0:
        raise ValueError(f"{metric} must be finite and non-negative: {text!r}")
    return value


COLUMNS = ("mode", "phase", "sample") + METRICS + ("count", "checksum", "pid")


def output_problem(path, expected_mode=None):
    """Why a measurement CSV cannot count as produced, or None."""
    if not path.is_file():
        return "missing"
    try:
        with path.open(encoding="utf-8", newline="") as stream:
            reader = csv.DictReader(stream)
            rows = list(reader)
            header = reader.fieldnames or []
        missing = [name for name in COLUMNS if name not in header]
        if missing:
            return "header lacks columns: " + ", ".join(missing)
        if not rows:
            return "empty or header only"
        for number, row in enumerate(rows, 2):
            if None in row or any(value is None for value in row.values()):
                return f"row {number} does not have {len(header)} fields"
            if expected_mode is not None and row["mode"] != expected_mode:
                return f"row {number} mode {row['mode']!r} differs from planned mode {expected_mode!r}"
            for metric in METRICS:
                if row[metric] != "NA":
                    metric_value(row[metric], metric)
    except (ValueError, csv.Error, UnicodeDecodeError, OSError) as error:
        return str(error)
    return None


def summarize(output, plan=None):
    if plan is None:
        plan = json.loads((output / "freeze.json").read_text(encoding="utf-8"))["commands"]
    main_outputs = {Path(record["command"][5]): record["command"][6] for record in plan}
    # Only whole produces this companion, with its separate case/probe schema.
    stage_outputs = {Path(str(path) + ".stages.csv") for path, mode in main_outputs.items()
                     if mode == "whole"}
    paths = set(output.glob("*.csv"))
    unexpected = paths - main_outputs.keys() - stage_outputs
    if unexpected:
        raise ValueError("unexpected measurement CSV: " + ", ".join(sorted(p.name for p in unexpected)))
    for path, mode in main_outputs.items():
        problem = output_problem(path, mode)
        if problem:
            raise ValueError(f"invalid planned measurement CSV {path.name}: {problem}")
    grouped = {}
    for path in sorted(paths):
        with path.open(encoding="utf-8", newline="") as stream:
            for row in csv.DictReader(stream):
                key = (row.get("mode", row.get("case")), row.get("phase", row.get("probe")))
                # The same phase can have multiple per-aspect query rows. They
                # remain samples, never a supposed exclusive phase total.
                grouped.setdefault(key, {}).setdefault(path.name, []).append(row)
    report = []
    for (mode, phase), processes in sorted(grouped.items()):
        metrics = {}
        for metric in METRICS:
            values = [[metric_value(r[metric], metric) for r in rows if r.get(metric) not in (None, "NA")]
                      for rows in processes.values()]
            values = [v for v in values if v]
            if not values:
                metrics[metric] = None
                continue
            medians = [statistics.median(v) for v in values]
            flat = [x for v in values for x in v]
            metrics[metric] = dict(median_of_process_medians=statistics.median(medians),
                process_medians=medians, process_median_range=[min(medians), max(medians)],
                sample_range=[min(flat), max(flat)], sample_count=len(flat), process_count=len(values))
        report.append(dict(mode=mode, phase=phase, process_files=list(processes), metrics=metrics))
    save(output / "summary.json", report)


def process_timeout(value):
    """Validate numeric packet seconds without coercing booleans, null or strings."""
    if type(value) not in (int, float):
        raise ValueError("process timeout must be a finite positive number no greater than 2700")
    try:
        valid = math.isfinite(value) and 0 < value <= 2700
    except OverflowError:
        valid = False
    if not valid:
        raise ValueError("process timeout must be a finite positive number no greater than 2700")
    return value


def cli_process_timeout(text):
    try:
        return process_timeout(float(text))
    except ValueError as error:
        raise argparse.ArgumentTypeError(str(error)) from None


def planned_commands(julia, sysimage, snapshot, output, samples, warmup, processes,
                     process_timeout_seconds=180):
    """The frozen plan: every mode once per repetition, startup modes in rotated order."""
    records = []
    startup_orders = [("plain", "mutable", "typed"), ("mutable", "typed", "plain"), ("typed", "plain", "mutable")]
    for repetition in range(1, processes + 1):
        for mode in (*startup_orders[repetition - 1], "whole", "pipeline"):
            label = f"{mode}-{repetition}"
            command = [str(julia), "--startup-file=no", "--sysimage=" + str(sysimage),
                       "--project=" + str(snapshot),
                       str(snapshot / "benchmark/startup_weave.jl"), str(output / (label + ".csv")),
                       mode, str(samples), str(warmup),
                       "yes" if mode == "whole" and repetition == 1 else "no", str(snapshot)]
            records.append(dict(label=label, command=command, cwd=str(snapshot), timeout_seconds=process_timeout_seconds))
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--julia", type=Path, required=True)
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--sysimage", type=Path,
                        help="Julia sysimage to hash and pass to every command (default: standard release file)")
    parser.add_argument("--processes", type=int, choices=(3,), default=3)
    parser.add_argument("--samples", type=int, choices=(5,), default=5)
    parser.add_argument("--warmup", type=int, choices=(2,), default=2)
    parser.add_argument("--process-timeout-seconds", type=cli_process_timeout,
                        help="prepare-only job deadline in seconds (default: 180; positive finite, at most 2700)")
    operation = parser.add_mutually_exclusive_group(required=True)
    operation.add_argument("--prepare-only", action="store_true")
    operation.add_argument("--execute-frozen", action="store_true")
    args = parser.parse_args()
    if args.execute_frozen and args.process_timeout_seconds is not None:
        parser.error("--process-timeout-seconds is only valid with --prepare-only")
    output, source = args.output.resolve(), args.project.resolve(strict=True)
    julia = args.julia.resolve(strict=True)
    if args.prepare_only:
        if output.exists() and any(output.iterdir()):
            parser.error("output directory is populated; keep it and choose a new path")
        # Check every input before the output directory or snapshot exists.
        sysimage, problem = resolve_sysimage(julia, args.sysimage)
        if problem:
            parser.error(problem)
        timing = julia.parent.parent / "share/julia/base/timing.jl"
        source_paths = sorted((source / "src").rglob("*.jl"))
        source_paths += [source / "Project.toml", source / "Manifest.toml"]
        fixture_root = Path(__file__).resolve().parent
        source_paths += [fixture_root / name for name in FIXTURES]
        missing = [str(path) for path in [timing, *source_paths] if not path.is_file()]
        if missing:
            parser.error("missing input files: " + ", ".join(missing))
        before = hashes(source_paths)
        output.mkdir(parents=True, exist_ok=True)
        snapshot = output / "inputs"
        snapshot.mkdir()
        for path in source_paths:
            relative = Path("benchmark") / path.name if path.parent == fixture_root else path.relative_to(source)
            target = snapshot / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, target)
            if sha(target) != before[str(path)]:
                raise RuntimeError(f"snapshot copy differs from its source: {path}")
        if before != hashes(source_paths):
            raise RuntimeError("inputs changed while preparing snapshot")
        frozen_paths = sorted(p for p in snapshot.rglob("*") if p.is_file()) + [julia, timing, sysimage]
        timeout = 180 if args.process_timeout_seconds is None else args.process_timeout_seconds
        records = planned_commands(julia, sysimage, snapshot, output, args.samples, args.warmup,
                                   args.processes, timeout)
        save(output / "freeze.json", dict(source=str(source), sysimage=str(sysimage), source_hashes=before,
            frozen_hashes=hashes(frozen_paths), normalized_lf_hashes={str(p): hashlib.sha256(
                p.read_bytes().replace(b"\r\n", b"\n")).hexdigest() for p in source_paths},
            commands=records, process_timeout_seconds=timeout, fixture_semantics="telemetry256/kernel64 plus existing large1000/1,many100/20,no_match1000/20",
            process_bound=15, profile_calls=12, profile_process="whole-1",
            experiments="Independent whole and reconstructed first-use reference pipeline; warm probes overlap. Never add/subtract timers.",
            python_executable=sys.executable, python_version=sys.version,
            platform=platform.platform(), cpu_count=os.cpu_count(),
            environment=current_environment(),
            limitations="OS/package cache, power/frequency and competing load are not controlled; source dependency tree hashes not collected"))
        print("PREPARED", output / "freeze.json", "processes=15; Julia NOT_RUN")
        return

    packet = json.loads((output / "freeze.json").read_text(encoding="utf-8"))
    try:
        timeout = process_timeout(packet.get("process_timeout_seconds", 180))
    except ValueError as error:
        raise RuntimeError("invalid frozen process_timeout_seconds: " + str(error)) from None
    if (output / "processes.json").exists():
        parser.error("this output directory was already executed; prepare a new one")
    expected = packet["frozen_hashes"]
    if expected != hashes([Path(p) for p in expected]):
        raise RuntimeError("frozen packet drifted before execution")
    # The frozen copy is hash-checked above; the file actually running must be that same code.
    frozen_runner = output / "inputs" / "benchmark" / "run_startup_weave.py"
    running = running_runner()
    if sha(running) != sha(frozen_runner):
        raise RuntimeError(f"running runner differs from the frozen runner: running {running} "
                           f"sha256 {sha(running)}, frozen {frozen_runner} sha256 {sha(frozen_runner)}")
    # Rebuilt from the fixed rules, so an emptied, shortened, duplicated or redirected plan is refused
    # before any child starts. Explicit raise: the check must survive python -O.
    plan = planned_commands(julia, packet.get("sysimage"), output / "inputs", output,
                            args.samples, args.warmup, args.processes, timeout)
    if packet.get("commands") != plan or any(
            type(record.get("timeout_seconds")) not in (int, float)
            for record in packet["commands"]):
        found = packet.get("commands")
        raise RuntimeError("frozen command plan differs from the prepared plan: expected "
                           f"{len(plan)} commands, found {len(found) if isinstance(found, list) else found!r}")
    flag = "--sysimage=" + str(packet.get("sysimage"))
    if packet.get("sysimage") not in expected or any(
            [a for a in r["command"] if a.startswith(("-J", "--sysimage"))] != [flag] for r in packet["commands"]):
        raise RuntimeError("frozen commands do not all use the recorded sysimage")
    if Path(packet["source"]) != source or Path(packet["python_executable"]).resolve() != Path(sys.executable).resolve():
        raise RuntimeError("source/interpreter binding differs from prepared packet")
    if packet["environment"] != current_environment():
        raise RuntimeError("environment differs from prepared packet: prepared "
                           f"{packet['environment']}, current {current_environment()}")
    records = []
    first_drift = None

    def observe(child, boundary):
        nonlocal first_drift
        observed = {}
        for path in expected:
            try:
                observed[path] = sha(Path(path))
            except OSError as exc:
                observed[path] = dict(error=type(exc).__name__, message=str(exc))
        changed = {path: dict(expected=expected[path], observed=observed[path])
                   for path in expected if expected[path] != observed[path]}
        if changed and first_drift is None:
            first_drift = dict(child=child, boundary=boundary, paths=changed)
        save(output / "input-stability.json", dict(
            hashes_unchanged=first_drift is None, first_drift=first_drift, after=observed))
        return observed

    passed = False
    time_exceeded = False
    system_before = cpu_times()
    started = time.perf_counter()
    try:
        for record in packet["commands"]:
            observe(record["label"], "start")
            if first_drift:
                raise RuntimeError("frozen input drifted during execution")
            logpath = output / (record["label"] + ".log")
            print("RUN", record["label"], flush=True)
            process_started = time.perf_counter()
            result = dict(record, outcome="RUNNING")
            records.append(result)
            save(output / "processes.json", records)
            try:
                with logpath.open("w", encoding="utf-8", newline="\n") as log:
                    child = subprocess.run(record["command"], cwd=record["cwd"], stdout=log,
                        stderr=subprocess.STDOUT, timeout=record["timeout_seconds"])
                problem = output_problem(Path(record["command"][5]), record["command"][6]) \
                    if child.returncode == 0 else None
                result.update(exit_code=child.returncode, outcome="FAIL_OUTPUT" if problem
                              else "PASS" if child.returncode == 0 else "FAIL")
                if problem:
                    result.update(output_problem=problem)
            except subprocess.TimeoutExpired:
                result.update(exit_code=None, outcome="TIMEOUT")
                raise
            finally:
                result.update(external_wall_seconds=time.perf_counter() - process_started, log=str(logpath))
                save(output / "processes.json", records)
                observe(record["label"], "end")
            if first_drift:
                raise RuntimeError("frozen input drifted during execution")
            if result["outcome"] != "PASS":
                raise RuntimeError("process failed; outputs kept: " + record["label"])
            if time.perf_counter() - started > 2700:
                time_exceeded = True
                raise RuntimeError("bounded total elapsed time exceeded")
    finally:
        observe(records[-1]["label"] if records else None, "final")
        system_after = cpu_times()
        load = None
        if system_before and system_after:
            total = sum(system_after[k] - system_before[k] for k in ("kernel", "user"))
            idle = system_after["idle"] - system_before["idle"]
            load = (total - idle) / total if total else None
        passed = len(records) == len(packet["commands"]) and all(r["outcome"] == "PASS" for r in records) \
            and not time_exceeded and first_drift is None
        save(output / "execution.json", dict(elapsed_seconds=time.perf_counter() - started,
            python_executable=sys.executable, environment=current_environment(),
            system_cpu_busy_including_julia=load,
            cpu_before=system_before, cpu_after=system_after,
            external_wall_definition="Julia process + script/output; no empty-process subtraction",
            all_processes_passed=passed and len(records) == 15))
        if passed:
            summarize(output, plan)
        if first_drift:
            raise RuntimeError("frozen input drifted during execution")
    if not passed:
        raise RuntimeError("not all frozen processes passed; outputs kept")


if __name__ == "__main__":
    main()
