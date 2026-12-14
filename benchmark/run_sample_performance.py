"""Sequential bounded runner; uses an already resolved temporary environment."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import time

if __package__:
    from .sample_environment import sample_environment, environment_configuration, validate_environment
else:
    from sample_environment import sample_environment, environment_configuration, validate_environment

ROOT = Path(__file__).resolve().parents[1]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprint(out, stage):
    """Hash every input of a stage; repository files and output files use separate key namespaces."""
    paths = {}
    for path in (ROOT / "benchmark/sample_performance.jl", ROOT / "benchmark/sample_environment.py",
                 Path(__file__).resolve(), ROOT / "Project.toml"):
        paths[path.relative_to(ROOT).as_posix()] = path
    for directory in (ROOT / "src", *(ROOT / ".sample" / name for name in ("CSV.jl", "DataFrames.jl", "Optim.jl"))):
        for path in directory.rglob("*"):
            if path.is_file() and (path.suffix == ".jl" or path.name in ("Project.toml", "Manifest.toml")):
                paths[path.relative_to(ROOT).as_posix()] = path
    names = ["inventory.json", "environment/Project.toml", "environment/Manifest.toml"]
    if stage == "supplement":
        names += ["supplemental-inventory.json", "supplemental.txt"]
    for name in names:
        paths["output/" + name] = out / name
    return {key: sha256(path) for key, path in paths.items()}


def changed_keys(before, after):
    return sorted(key for key in before.keys() | after.keys() if before.get(key) != after.get(key))


def verify_inventory(items):
    for item in items:
        if sha256(ROOT / item["path"]) != item["sha256"]:
            raise SystemExit(f"input drift: {item['path']}")


def supplemental_inventory(out):
    manifest = out / "supplemental-inventory.json"
    source_list = out / "supplemental.txt"
    primary = out / "inventory.json"
    try:
        supplement = json.loads(manifest.read_text(encoding="utf-8"))
        with source_list.open(encoding="utf-8") as handle:
            paths = [line.removesuffix("\n") for line in handle]
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise SystemExit(f"supplemental binding: {manifest} / {source_list}: {exc}") from exc
    if not supplement["chosen"]:
        raise SystemExit(f"{manifest}: chooses no sources")
    if paths != [item["path"] for item in supplement["chosen"]]:
        raise SystemExit(f"{source_list}: path sequence differs from {manifest} chosen sequence")
    if supplement.get("primary_inventory_sha256") != sha256(primary):
        raise SystemExit(f"{manifest}: primary_inventory_sha256 differs from {primary}")
    return supplement


def output_paths(arguments):
    mode = arguments[0]
    if mode == "measure":
        paths = [Path(arguments[2] + ".source.csv"), Path(arguments[2] + ".runtime.csv")]
    elif mode in ("internal", "check"):
        paths = [Path(arguments[1])]
    else:
        paths = [Path(arguments[2])]
    return paths


def set_aside_outputs(args, arguments):
    """Rename earlier CSVs so that this attempt starts from a clean path."""
    for path in output_paths(arguments):
        if not path.exists():
            continue
        target = path.with_name(f"{path.name}.before-attempt{args.attempt}")
        if target.exists():
            raise SystemExit(f"earlier output already set aside: {target.name}")
        path.rename(target)


CENSUS_COLUMNS = "path strict status raw_nodes expanded_nodes raw_macrocalls expanded_macrocalls selected issues error".split()
SOURCE_COLUMNS = "path matrix probe trial status iterations seconds bytes allocations gctime selected applied issues error".split()
RUNTIME_COLUMNS = "case category variant trial order iterations seconds bytes allocations gctime checksum counter target_achieved".split()
INTERNAL_COLUMNS = "library path start_line end_line excerpt_sha256 status selected applied baseline_value woven_value counter bindings error".split()


def output_errors(arguments):
    mode = arguments[0]
    errors = []
    for path in output_paths(arguments):
        columns = (CENSUS_COLUMNS if mode == "census" else INTERNAL_COLUMNS if mode == "internal"
                   else RUNTIME_COLUMNS if mode == "check" or path.name.endswith(".runtime.csv")
                   else SOURCE_COLUMNS)
        try:
            with path.open(encoding="utf-8", newline="") as handle:
                reader = csv.DictReader(handle, strict=True)
                header = reader.fieldnames or []
                missing = sorted(set(columns) - set(header))
                if missing:
                    reason = "missing required columns: " + ", ".join(missing)
                elif any(not name for name in header) or len(header) != len(set(header)):
                    reason = "empty or duplicate column names"
                else:
                    found = False
                    for row in reader:
                        if None in row or any(row.get(column) is None for column in columns):
                            continue
                        if mode == "census":
                            valid = row["path"] and row["strict"] in ("true", "false") and row["status"] in ("PASS", "FAIL")
                        elif mode == "internal":
                            valid = row["library"] and row["path"] and row["status"] in ("PASS", "FAIL")
                        elif columns is SOURCE_COLUMNS:
                            valid = all(row[key] for key in ("path", "matrix", "probe", "trial")) and row["status"] in ("PASS", "FAIL")
                        else:
                            valid = all(row[key] for key in ("case", "category", "variant", "trial"))
                        if valid:
                            found = True
                            break
                    # Semantic-check mode writes only the runtime header; assertions fail the child.
                    reason = None if found or mode == "check" else "no stage-appropriate data or diagnostic row"
        except (OSError, UnicodeError, csv.Error) as exc:
            reason = str(exc)
        if reason:
            errors.append({"file": str(path), "reason": reason})
    return errors


def write_json(path, value):
    path.write_bytes((json.dumps(value, indent=2) + "\n").encode())



def recover_child(process):
    """Recover only the directly owned child, including an already-exited child."""
    if process.poll() is None:
        process.kill()
    process.wait(timeout=10)


def record_parent_failure(out, args, process, current, start, command, env, records, exc):
    # Cleanup precedes every fallible diagnostic operation; retain the original exception.
    cleanup_error = None
    try:
        recover_child(process)
    except BaseException as failure:
        cleanup_error = f"{type(failure).__name__}: {failure}"
        exc.add_note("child cleanup failed: " + cleanup_error)
    record = {**current, "pid": process.pid, "elapsed_seconds": time.time() - start,
              "status": "INTERRUPTED" if isinstance(exc, (KeyboardInterrupt, SystemExit)) else "ERROR",
              "reason": f"{type(exc).__name__}: {exc}", "command": command,
              "completed": cleanup_error is None, "sample_environment": environment_configuration(env)}
    if cleanup_error is not None:
        record["cleanup_error"] = cleanup_error
    if records and records[-1]["label"] == current["label"]:
        records[-1] = record
    else:
        records.append(record)
    def save_current():
        write_json(out / "current-process.json", record)
    def save_executions():
        write_json(out / (args.stage + f"-attempt{args.attempt}-executions.json"), records)
    def save_fingerprint():
        write_json(out / (args.stage + "-fingerprint.json"), fingerprint(out, args.stage))
    for save in (save_current, save_executions, save_fingerprint):
        try:
            save()
        except BaseException as failure:
            exc.add_note(f"failure evidence unavailable: {type(failure).__name__}: {failure}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--stage", choices=("census", "internal", "check", "measure", "supplement"), required=True)
    parser.add_argument("--attempt", type=int, default=1)
    parser.add_argument("--fallback-depot", type=Path)
    args = parser.parse_args()
    out = args.output.resolve()
    env = sample_environment(out, args.fallback_depot)
    inventory = json.loads((out / "inventory.json").read_text())
    validate_environment(inventory, env, args.fallback_depot is not None)
    files = inventory["files"]
    verify_inventory(files)
    selected = out / "selected.txt"
    selected.write_bytes(("\n".join(x["path"] for x in files if x["timing_selected"]) + "\n").encode())
    jobs = []
    if args.stage == "census":
        for index in range(3):
            path = out / f"census-{index + 1}.txt"
            path.write_bytes(("\n".join(x["path"] for x in files[index*32:(index+1)*32]) + "\n").encode())
            jobs.append((f"census-{index+1}", ["census", str(path), str(out / f"census-{index+1}.csv")]))
    elif args.stage == "internal":
        jobs.append(("internal", ["internal", str(out / "internal.csv")]))
    elif args.stage == "check":
        jobs.append(("check", ["check", str(out / "check.csv")]))
    elif args.stage == "supplement":
        supplement = supplemental_inventory(out)
        verify_inventory(supplement["chosen"])
        for index in range(3):
            jobs.append((f"supplement-run-{index+1}",["source",str(out / "supplemental.txt"),str(out / f"supplement-run-{index+1}.source.csv"),str(index+1)]))
    else:
        for index in range(3):
            jobs.append((f"run-{index+1}", ["measure", str(selected), str(out / f"run-{index+1}"), str(index+1)]))
    for _, arguments in jobs:
        set_aside_outputs(args, arguments)
    records = []
    observed_drift = None
    start_hashes = fingerprint(out, args.stage)
    write_json(out / (args.stage + f"-attempt{args.attempt}-input.json"), start_hashes)
    for label, arguments in jobs:
        if args.attempt != 1:
            label += f"-attempt{args.attempt}"
        command = ["julia", "--startup-file=no", "--history-file=no", "--compiled-modules=existing",
                   "--project=" + str(out / "environment"), str(ROOT / "benchmark/sample_performance.jl"), *arguments]
        start = time.time()
        with (out / f"{label}.stdout.log").open("wb") as stdout, (out / f"{label}.stderr.log").open("wb") as stderr:
            current = {"label": label, "start_unix": start, "limit_seconds": 300}
            process = subprocess.Popen(command, cwd=ROOT, env=env, stdout=stdout, stderr=stderr)
            try:
                current["pid"] = process.pid
                write_json(out / "current-process.json", current)
                try:
                    status = process.wait(timeout=300)
                except subprocess.TimeoutExpired:
                    recover_child(process)
                    status = "TIMEOUT"
                errors = output_errors(arguments) if status == 0 else []
                record = {**current, "elapsed_seconds": time.time()-start, "status": status, "command": command,
                          "sample_environment": environment_configuration(env)}
                if errors:
                    status = "OUTPUT_ERROR"
                    record.update(status=status, process_status=0, output_errors=errors)
                records.append(record)
                (out / "current-process.json").write_bytes((json.dumps({**current,"completed":True,"status":status},indent=2)+"\n").encode())
                (out / (args.stage + f"-attempt{args.attempt}-executions.json")).write_bytes((json.dumps(records, indent=2) + "\n").encode())
                print(label, status, round(time.time()-start, 2), flush=True)
                observed = fingerprint(out, args.stage)
                changed = changed_keys(start_hashes, observed)
                if changed:
                    # Kept even if the content is restored later: the run saw changed inputs.
                    observed_drift = {"changed": changed, "after": label, "observed": observed}
                if status != 0 or changed:
                    break  # Stop at the first failure or input change and keep its logs.
            except BaseException as exc:
                record_parent_failure(out, args, process, current, start, command, env, records, exc)
                raise
    final_hashes = fingerprint(out, args.stage)
    write_json(out / (args.stage + "-fingerprint.json"), final_hashes)
    drift = changed_keys(start_hashes, final_hashes)
    if drift or observed_drift:
        report = {"changed": drift or observed_drift["changed"], "start": start_hashes, "end": final_hashes,
                  "failed": [x["label"] for x in records if x["status"] != 0]}
        if observed_drift:
            report["intermediate"] = observed_drift
        write_json(out / (args.stage + f"-attempt{args.attempt}-drift.json"), report)
        message = "input drift: " + ", ".join(report["changed"])
        if report["failed"]:
            message += "; failed processes: " + ", ".join(report["failed"])
        raise SystemExit(message)
    verify_inventory(files)
    if any(x["status"] != 0 for x in records):
        raise SystemExit(1)
    if len(records) != len(jobs):
        raise SystemExit(f"incomplete run: {len(records)} of {len(jobs)} processes finished")


if __name__ == "__main__":
    main()
