"""Run fixed-input probes serially and summarize their results.

Uses an existing resolved environment and a fixed output directory.
"""
import argparse
from collections import Counter
import csv
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import time

if __package__:
    from .runtime_summary import validate_metrics
    from .sample_environment import sample_environment, environment_configuration, validate_environment
else:
    from runtime_summary import validate_metrics
    from sample_environment import sample_environment, environment_configuration, validate_environment

ROOT = Path(__file__).resolve().parents[1]
OLD = ROOT / ".tmp/2026-10-24-sample-performance/B01"
DEFAULT_OUT = ROOT / ".tmp/2026-10-24-sample-improvements/P01"
COHORT = [".sample/CSV.jl/src/tables.jl",
          ".sample/DataFrames.jl/src/groupeddataframe/show.jl",
          ".sample/Optim.jl/src/multivariate/precon.jl"]


def require(ok, message):
    """Raise RuntimeError unless ok; unlike assert, this also runs under python -O."""
    if not ok:
        raise RuntimeError(message)


def count_or_blank(row, column, where, blank_ok):
    value = row[column]
    ok = (value == "" and blank_ok) or (value.isascii() and value.isdecimal())
    require(ok, f"{where}: column {column} must be {'empty or ' if blank_ok else ''}a non-negative decimal integer, got {value!r}")


def check_empty(row, columns, where):
    for column in columns:
        require(row[column] == "", f"{where}: column {column} must be empty, got {row[column]!r}")


def check_census_row(row, where):
    api, status, stage = row["api"], row["status"], row["stage"]
    require(api in ("ordinary", "support", "both"), f"{where}: column api has unknown value {api!r}")
    require(row["strict"] in ("true", "false"), f"{where}: column strict must be true or false, got {row['strict']!r}")
    if api == "support":
        require(stage in ("preparation", "indexing", "selection"), f"{where}: column stage has unknown value {stage!r} for a support row")
        require(status in ("success", "error", "not_run"), f"{where}: column status has unknown value {status!r}")
        count_or_blank(row, "diagnostics", where, False)
        count_or_blank(row, "selected", where, True)
    elif status == "success":
        require(api == "ordinary" and stage == "selection", f"{where}: column status success is only valid for an ordinary selection row, got api {api!r} stage {stage!r}")
        count_or_blank(row, "selected", where, False)
        count_or_blank(row, "diagnostics", where, False)
    else:
        require(status == "error", f"{where}: column status has unknown value {status!r}")
        check_empty(row, ("selected", "diagnostics"), where)
        require((api, stage) in (("ordinary", "public_call"), ("both", "parse")),
                f"{where}: column stage has unknown value {stage!r} for {api}")


def check_representative_row(row, where):
    status = row["status"]
    require(status in ("success", "error"), f"{where}: column status has unknown value {status!r}")
    if status == "success":
        for column in ("selected", "applied", "issues"):
            count_or_blank(row, column, where, False)
    else:
        check_empty(row, ("selected", "applied"), where)
        count_or_blank(row, "issues", where, False)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, value):
    path.write_bytes((json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def source_hashes():
    return {p.relative_to(ROOT).as_posix(): sha(p) for p in sorted((ROOT / "src").rglob("*.jl"))}


def fingerprint(extra=()):
    paths = [ROOT / "Project.toml", OLD / "environment/Project.toml", OLD / "environment/Manifest.toml",
             ROOT / "benchmark/sample_improvements.jl", ROOT / "benchmark/sample_environment.py",
             Path(__file__).resolve(), *extra]
    return {**source_hashes(), **{p.relative_to(ROOT).as_posix() if p.is_relative_to(ROOT) else p.as_posix(): sha(p) for p in paths}}


def inventory():
    inv = read_json(OLD / "inventory.json")
    require(len(inv["files"]) == 96, "historical inventory must list 96 files")
    require(sha(OLD / "inventory.json") == "c446826553a81f1aa407e1c88f852b69c61e66eefd9d43ab7d28e254e98f8c3a", "historical inventory.json hash differs from the recorded value")
    for entry in inv["files"]:
        p = ROOT / entry["path"]
        require(p.stat().st_size == entry["bytes"] and sha(p) == entry["sha256"], entry["path"])
    return inv


def prepare(out, fallback_depot=None):
    env = sample_environment(OLD, fallback_depot)
    dest = out / "fixed-input.json"
    if dest.exists():
        validate_environment(read_json(dest), env, fallback_depot is not None)
    inv = inventory()
    historical = read_json(OLD / "census-fingerprint.json")
    historical_sources = {p: h for p, h in historical.items() if p.startswith("src/")}
    historical_source_hash = hashlib.sha256("".join(f"{p}\t{historical_sources[p]}\n" for p in sorted(historical_sources)).encode()).hexdigest()
    require(historical_source_hash == "12b5b49a25fc9e19f0af01588d4ec7780d8e2aeab54a75893459f002158509f6", "historical source fingerprint differs from the recorded value")
    historical_csv_hashes = {"census-1.csv": "613555258541460e50cce2b76aa2b26a715814c3a705b1f8a735ea58ee578b01",
                             "census-2.csv": "e0a5abb9428658953a7e471ab521b1a08549033e9bc9cb1d9528bc40b9d93f51",
                             "census-3.csv": "e66b6a0585a644adbb0a0c530e99fa62c3b767a06daaa9009a36131e7ab8c3d9"}
    for name, expected in historical_csv_hashes.items():
        require(sha(OLD / name) == expected, name)
    fixed = {"sample_environment": environment_configuration(env),"historical_inventory_sha256": sha(OLD / "inventory.json"),
             "historical_source_fingerprint": "12b5b49a25fc9e19f0af01588d4ec7780d8e2aeab54a75893459f002158509f6",
             "files": inv["files"], "cohort": [{"path": p, "sha256": sha(ROOT / p)} for p in COHORT],
             "representatives": [x["path"] for x in inv["files"] if x["timing_selected"]],
             "timing": {"warmups": 2, "trials": 7, "target_seconds": .050, "max_iterations": 64,
                        "processes": 3, "repeats": [1, 5, 20]},
             "historical_baseline": {"strict_true": 44, "strict_false": 44, "denominator": 96,
                                      "execution": "historical only; no timing comparison"}}
    dest = out / "fixed-input.json"
    if dest.exists():
        require(read_json(dest) == fixed, "fixed input drift")
    else:
        out.mkdir(parents=True, exist_ok=True)
        save(dest, fixed)
    for index in range(3):
        (out / f"census-{index+1}.txt").write_bytes(
            ("\n".join(x["path"] for x in inv["files"][index*32:(index+1)*32]) + "\n").encode())
    (out / "representatives.txt").write_bytes(("\n".join(fixed["representatives"]) + "\n").encode())
    (out / "cohort.txt").write_bytes(("\n".join(COHORT) + "\n").encode())
    save(out / "readiness-static.json", {"status": "PASS", "inventory_sha256": sha(OLD / "inventory.json"),
                                        "historical_source_hash_verified": historical_source_hash,
                                        "historical_csv_hashes_verified": historical_csv_hashes,
                                        "fingerprint": fingerprint(), "julia_execution": "NOT_RUN"})
    print("STATIC_INPUT_PASS", len(inv["files"]))


def command(out, label, julia, project, check_script=None):
    if label.startswith("census-"):
        stage, args = "census", [out / f"{label}.txt", out / f"{label}.csv"]
    elif label == "representatives":
        stage, args = label, [out / "representatives.txt", out / "representatives.csv"]
    elif label.startswith("timing-"):
        process_index = label.removeprefix("timing-").split("-")[0]
        stage, args = "timing", [out / "cohort.txt", out / f"{label}.csv", process_index]
    elif label.startswith("checks-"):
        require(check_script and check_script.is_file(), "exact check script is required")
        stage, args = "checks", [check_script.resolve()]
    else:
        raise ValueError(label)
    return [julia, "--startup-file=no", "--history-file=no",
            "--project=" + str(project), str(ROOT / "benchmark/sample_improvements.jl"),
            str(out / f"start-{label}"), stage, *map(str, args)]


def bound_inputs(args, out):
    paths = [out / "fixed-input.json", args.project / "Project.toml"]
    manifest = args.project / "Manifest.toml"
    if manifest.exists():
        paths.append(manifest)
    require(Path(args.julia).is_file(), "use a fixed absolute Julia executable")
    paths.append(Path(args.julia))
    if args.check_script:
        paths.append(args.check_script)
    paths.extend(args.input)
    if args.label.startswith("census-"):
        paths.append(out / f"{args.label}.txt")
    elif args.label == "representatives":
        paths.append(out / "representatives.txt")
    elif args.label.startswith("timing-"):
        paths.append(out / "cohort.txt")
    return paths


def publish(path, text):
    """Make a complete file appear under its final name in one step."""
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_bytes(text.encode())
    os.replace(temporary, path)


def await_pid(path, proc, start):
    """Wait until the handshake file holds exactly the child's PID; a shorter prefix is still being written."""
    expected = str(proc.pid)
    while True:
        try:
            content = path.read_text().strip() if path.exists() else None
        except OSError:
            content = None
        if content == expected:
            return
        if content is not None and not expected.startswith(content):
            raise RuntimeError("child handshake PID mismatch")
        if proc.poll() is not None:
            raise RuntimeError("process exited before PID handshake")
        if time.monotonic() - start >= 300:
            raise subprocess.TimeoutExpired(proc.args, 300)
        time.sleep(.05)


def run(args, out):
    inventory()
    label = args.label
    require(label, "--label is required")
    env = sample_environment(OLD, getattr(args, "fallback_depot", None))
    validate_environment(read_json(out / "fixed-input.json"), env, getattr(args, "fallback_depot", None) is not None)
    cmd = command(out, label, args.julia, args.project, args.check_script)
    extras = bound_inputs(args, out)
    before = fingerprint(extras)
    prefix = out / f"start-{label}"
    require(not any(Path(str(prefix) + suffix).exists() for suffix in (".ready", ".release")), "start handshake files already exist; use a new label")
    for suffix in ("stdout.log", "stderr.log", "execution.json"):
        require(not (out / f"{label}.{suffix}").exists(), "output already exists; use a new label")
    save(out / f"{label}.input.json", {"hashes": before, "command": cmd,
         "environment": {key: env[key] for key in ("JULIA_DEPOT_PATH", "JULIA_PKG_OFFLINE", "JULIA_PKG_PRECOMPILE_AUTO", "JULIA_NUM_THREADS", "OPENBLAS_NUM_THREADS")}})
    start = time.monotonic()
    record = {"label": label, "command": cmd, "limit_seconds": 300, "status": "launching",
              "sample_environment": environment_configuration(env)}
    with (out / f"{label}.stdout.log").open("wb") as stdout, (out / f"{label}.stderr.log").open("wb") as stderr:
        proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=stdout, stderr=stderr)
        record.update(pid=proc.pid, start_unix=time.time(), status="waiting_for_handshake")
        save(out / f"{label}.execution.json", record)
        try:
            await_pid(Path(str(prefix) + ".ready"), proc, start)
            record["status"] = "registered_before_substantive_work"
            save(out / f"{label}.execution.json", record)
            publish(Path(str(prefix) + ".release"), str(proc.pid))
            record["status"] = proc.wait(timeout=max(.001, 300 - (time.monotonic() - start)))
        except BaseException as exc:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
            record["status"] = "TIMEOUT" if isinstance(exc, subprocess.TimeoutExpired) else "FAIL"
            record["launcher_error"] = repr(exc)
        finally:
            record["elapsed_seconds"] = time.monotonic() - start
            record["input_unchanged"] = before == fingerprint(extras)
            save(out / f"{label}.execution.json", record)
    inventory()
    if not run_succeeded(record):
        raise RuntimeError(f"run failed: {record}")
    print(label, "PASS", round(record["elapsed_seconds"], 3))


def run_succeeded(record):
    status = record.get("status")
    return type(status) is int and status == 0 and record.get("input_unchanged") is True


def check_executions(out, timing_labels):
    baseline = None
    for label in timing_labels:
        path = out / f"{label}.execution.json"
        if not path.is_file():
            raise RuntimeError(f"{label}: execution record is missing")
        record = read_json(path)
        if record.get("label") != label:
            raise RuntimeError(f"{label}: execution record belongs to {record.get('label')!r}")
        if not any(Path(str(part)).name == f"{label}.csv" for part in record.get("command", [])):
            raise RuntimeError(f"{label}: execution record does not measure {label}.csv")
        if not run_succeeded(record):
            raise RuntimeError(f"{label}: execution failed: status={record.get('status')!r} "
                               f"input_unchanged={record.get('input_unchanged')!r}")
        input_path = out / f"{label}.input.json"
        require(input_path.is_file(), f"{label}: {input_path.name} is missing")
        inputs = read_json(input_path)
        hashes, env, cmd = (inputs.get(key) for key in ("hashes", "environment", "command"))
        require(isinstance(hashes, dict) and bool(hashes), f"{label}: {input_path.name}: missing recorded hashes")
        require(isinstance(env, dict) and bool(env), f"{label}: {input_path.name}: missing effective environment")
        require(isinstance(cmd, list) and bool(cmd), f"{label}: {input_path.name}: missing Julia command")
        julia = Path(cmd[0]).resolve()
        require(julia == Path(record["command"][0]).resolve(),
                f"{label}: {input_path.name}: resolved Julia differs from execution record")
        if baseline is None:
            baseline = (label, hashes, env, julia)
            continue
        first, first_hashes, first_env, first_julia = baseline
        for path in sorted(hashes.keys() | first_hashes.keys()):
            require(path in hashes and path in first_hashes and hashes[path] == first_hashes[path],
                    f"{label}: {input_path.name}: recorded hash for {path} differs from {first}")
        require(julia == first_julia, f"{label}: {input_path.name}: resolved Julia differs from {first}")
        for key in sorted(env.keys() | first_env.keys()):
            require(key in env and key in first_env and env[key] == first_env[key],
                    f"{label}: {input_path.name}: effective environment {key} differs from {first}")


def summarize(out, timing_labels):
    fixed = read_json(out / "fixed-input.json")
    if len(timing_labels) != 3 or len(set(timing_labels)) != 3:
        raise RuntimeError("exactly three distinct timing labels are required")
    check_executions(out, timing_labels)
    census = []
    for n in range(1, 4):
        name = f"census-{n}.csv"
        with (out / name).open(encoding="utf-8", newline="") as f:
            for line, r in enumerate(csv.DictReader(f), 2):
                check_census_row(r, f"{name}: line {line} {r['path']}")
                census.append(r)
    # A parse failure replaces both APIs; parsed inputs emit all three support stages.
    ordinary = [r for r in census if r["api"] in ("ordinary", "both")]
    require(len(ordinary) == 192, f"expected 192 ordinary census rows, got {len(ordinary)}")
    expected = {(x["path"], str(strict).lower()) for x in fixed["files"] for strict in (True, False)}
    require({(r["path"], r["strict"]) for r in ordinary} == expected, "ordinary census rows do not cover every file and strictness exactly once")
    expected_support = Counter((r["path"], r["strict"], stage)
                               for r in ordinary if r["api"] == "ordinary"
                               for stage in ("preparation", "indexing", "selection"))
    actual_support = Counter((r["path"], r["strict"], r["stage"])
                             for r in census if r["api"] == "support")
    for key in sorted(expected_support.keys() | actual_support.keys()):
        require(actual_support[key] == expected_support[key],
                f"census support {key[0]} strict={key[1]} stage={key[2]}: "
                f"expected {expected_support[key]} rows, got {actual_support[key]}")
    summary = {"census": {strict: {"success": sum(r["status"] == "success" for r in ordinary if r["strict"] == strict),
                                  "total": 96} for strict in ("true", "false")}, "timing": []}
    summary["census_per_library"] = []
    for library in ("CSV.jl", "DataFrames.jl", "Optim.jl"):
        for strict in ("true", "false"):
            rs = [r for r in ordinary if r["path"].split("/")[1] == library and r["strict"] == strict]
            summary["census_per_library"].append({"library": library, "strict": strict, "total": len(rs),
                "success": sum(r["status"] == "success" for r in rs), "errors": sum(r["status"] == "error" for r in rs),
                "known_diagnostics_total": sum(int(r["diagnostics"]) for r in rs if r["diagnostics"]),
                "unknown_diagnostic_rows": sum(not r["diagnostics"] for r in rs)})
    summary["support_stage_groups"] = [{"strict": key[0], "stage": key[1], "status": key[2], "exception_type": key[3], "rows": count}
        for key, count in sorted(Counter((r["strict"], r["stage"], r["status"], r["exception_type"]) for r in census if r["api"] == "support").items())]
    with (out / "representatives.csv").open(encoding="utf-8", newline="") as f:
        representatives = list(csv.DictReader(f))
    for line, r in enumerate(representatives, 2):
        check_representative_row(r, f"representatives.csv: line {line} {r['path']} {r['matrix']}")
    require(len(representatives) == 24, f"expected 24 representative rows, got {len(representatives)}")
    require({(r["path"], r["matrix"]) for r in representatives} == {(p, m) for p in fixed["representatives"] for m in ("empty", "no_match", "match", "match4")}, "representative rows do not cover every representative and matrix exactly once")
    summary["representatives"] = representatives
    all_rows = []
    summary["timing_labels"] = timing_labels
    summary["retained_timing_attempts"] = [
        {"label": "timing-1", "status": "FAIL", "reason": "exact generated-name comparator; 70 select rows retained, preview meaning failure; never pooled"},
        {"label": "timing-1-repair2", "status": "PROTOCOL_LIMITED", "reason": "420 success rows but pair variant order did not alternate; never pooled"},
        {"label": "timing-2-repair2", "status": "NOT_RUN", "reason": "cancelled before launch after schedule audit"},
        {"label": "timing-3-repair2", "status": "NOT_RUN", "reason": "superseded schedule before launch"}]
    for n, label in enumerate(timing_labels, 1):
        with (out / f"{label}.csv").open(encoding="utf-8", newline="") as f:
            rows = list(csv.DictReader(f))
        require(all(r["status"] == "success" for r in rows), f"{label}: every timing row must have status success")
        require(len(rows) == 3 * 2 * 10 * 7, f"{label}: expected 420 timing rows, got {len(rows)}")
        jobs = [("creation", "0", "context"), ("first_use", "1", "context"),
                ("warm_operation", "1", "ordinary"), ("warm_operation", "1", "context"),
                *(("lifecycle", str(repeats), variant) for repeats in (1, 5, 20) for variant in ("ordinary", "context"))]
        groups = [[0], [1], [2, 3], [4, 5], [6, 7], [8, 9]]
        for path in COHORT:
            for api in ("select", "preview"):
                for trial in range(1, 8):
                    actual = [r for r in rows if (r["path"], r["api"], int(r["trial"])) == (path, api, trial)]
                    rotation = (trial + n - 2) % len(groups)
                    rotated = groups[-rotation:] + groups[:-rotation] if rotation else groups
                    expected_jobs = [jobs[i] for group in rotated for i in (list(reversed(group)) if (trial + n) % 2 else group)]
                    require([(r["scope"], r["repeats"], r["variant"]) for r in actual] == expected_jobs, f"{label}: timing rows for {path} {api} trial {trial} are not in the scheduled order")
        for line, r in enumerate(rows, 2):
            where = f"{label}.csv: line {line} {r['path']} {r['api']} trial {r['trial']}"
            iterations = validate_metrics(r, where)["iterations"]
            require(1 <= iterations <= 64, f"{where}: iterations must be between 1 and 64, got {r['iterations']!r}")
            for column in ("under_target", "at_cap"):
                require(r[column] in ("true", "false"),
                        f"{where}: column {column} must be 'true' or 'false', got {r[column]!r}")
            require((r["under_target"] == "true") == (float(r["seconds"]) < .050), f"{label}: under_target contradicts seconds for {r['path']} {r['api']} trial {r['trial']}")
            require((r["at_cap"] == "true") == (int(r["iterations"]) == 64), f"{label}: at_cap contradicts iterations for {r['path']} {r['api']} trial {r['trial']}")
        for r in rows:
            r["process"] = n
        all_rows.extend(rows)
    keys = sorted({(r["path"], r["api"], r["scope"], r["repeats"], r["variant"]) for r in all_rows})
    for key in keys:
        selected = [r for r in all_rows if (r["path"], r["api"], r["scope"], r["repeats"], r["variant"]) == key]
        process_stats = []
        for n in range(1, 4):
            rs = [r for r in selected if r["process"] == n]
            require(sorted(int(r["trial"]) for r in rs) == list(range(1, 8)), f"process {n}: trials for {key} are not exactly 1..7")
            values = [float(r["seconds"]) / int(r["iterations"]) for r in rs]
            q = statistics.quantiles(values, n=4, method="inclusive")
            process_stats.append({"process": n, "median_seconds": statistics.median(values), "iqr_seconds": q[2] - q[0],
                                  "median_bytes": statistics.median(float(r["bytes"]) / int(r["iterations"]) for r in rs),
                                  "median_allocations": statistics.median(float(r["allocations"]) / int(r["iterations"]) for r in rs),
                                  "median_gctime": statistics.median(float(r["gctime"]) / int(r["iterations"]) for r in rs),
                                  "min_batch_seconds": min(float(r["seconds"]) for r in rs),
                                  "max_batch_seconds": max(float(r["seconds"]) for r in rs),
                                  "under_target": sum(r["under_target"] == "true" for r in rs),
                                  "at_cap": sum(r["at_cap"] == "true" for r in rs)})
        medians = [x["median_seconds"] for x in process_stats]
        summary["timing"].append({"path": key[0], "api": key[1], "scope": key[2], "repeats": int(key[3]), "variant": key[4],
                                  "median_seconds": statistics.median(medians), "range_seconds": [min(medians), max(medians)],
                                  "processes": process_stats})
    summary["paired_ratios"] = []
    for path, api, scope, repeats, variant in keys:
        if variant != "ordinary":
            continue
        ratios = []
        for n in range(1, 4):
            paired = []
            for trial in range(1, 8):
                rs = [r for r in all_rows if (r["path"], r["api"], r["scope"], r["repeats"], r["process"], int(r["trial"])) == (path, api, scope, repeats, n, trial)]
                require(len(rs) == 2 and len({r["iterations"] for r in rs}) == 1, f"process {n} trial {trial}: {path} {api} {scope} {repeats} needs one ordinary and one context row with equal iterations")
                variants = {r["variant"]: float(r["seconds"]) for r in rs}
                paired.append(variants["context"] / variants["ordinary"])
            q = statistics.quantiles(paired, n=4, method="inclusive")
            ratios.append({"process": n, "median": statistics.median(paired), "iqr": q[2] - q[0]})
        summary["paired_ratios"].append({"path": path, "api": api, "scope": scope, "repeats": int(repeats),
                                           "context_over_ordinary": statistics.median(r["median"] for r in ratios), "processes": ratios})
    artifacts = {(p.relative_to(ROOT) if p.is_relative_to(ROOT) else p).as_posix(): sha(p) for p in sorted(out.iterdir()) if p.is_file() and p.name != "summary.json"}
    summary["artifact_hashes"] = artifacts
    save(out / "summary.json", summary)
    print("SUMMARY_PASS", len(summary["timing"]), "groups")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "run", "summarize"))
    parser.add_argument("--output", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--label")
    parser.add_argument("--julia", default="julia")
    parser.add_argument("--project", type=Path, default=OLD / "environment")
    parser.add_argument("--check-script", type=Path)
    parser.add_argument("--input", type=Path, action="append", default=[], help="transitive test/doc inputs, repeatable")
    parser.add_argument("--timing-label", action="append", help="the three timing process labels, in order")
    parser.add_argument("--fallback-depot", type=Path)
    args = parser.parse_args()
    if args.action == "summarize" and args.fallback_depot is not None:
        parser.error("--fallback-depot is only for prepare/run")
    out = args.output.resolve()
    if args.action == "prepare":
        prepare(out, args.fallback_depot)
    elif args.action == "run":
        run(args, out)
    else:
        require(args.timing_label, "pass the three timing labels with --timing-label")
        summarize(out, args.timing_label)


if __name__ == "__main__":
    main()
