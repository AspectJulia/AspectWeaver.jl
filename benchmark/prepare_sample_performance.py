"""Prepare local-only sample benchmark inputs; never downloads or changes sources."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import tomllib

if __package__:
    from .sample_environment import sample_environment, environment_configuration, validate_environment
    from .summarize_sample_performance import load_census, run_diagnostics, validate_source_diagnostics
else:
    from sample_environment import sample_environment, environment_configuration, validate_environment
    from summarize_sample_performance import load_census, run_diagnostics, validate_source_diagnostics

ROOT = Path(__file__).resolve().parents[1]
LIBRARIES = {"CSV": ("CSV.jl", "1.3.0"), "DataFrames": ("DataFrames.jl", "1.8.3"), "Optim": ("Optim.jl", "2.3.2")}


def save(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        if path.read_bytes() != data:
            raise RuntimeError(f"Refusing to replace different fixed input: {path}")
    else:
        path.write_bytes(data)


def json_bytes(value):
    return (json.dumps(value, indent=2) + "\n").encode()


_TOML_ESCAPES = {"\\": "\\\\", '"': '\\"', "\b": "\\b", "\t": "\\t", "\n": "\\n", "\f": "\\f", "\r": "\\r"}


def toml_string(value):
    """Serialize text as a TOML basic string; controls other than the short escapes use \\uXXXX."""
    return '"' + "".join(_TOML_ESCAPES.get(c) or (f"\\u{ord(c):04x}" if ord(c) < 32 or ord(c) == 127 else c)
                         for c in value) + '"'


def environment_project(projects, roots, destination):
    """Return the environment Project.toml bytes, read back so that a damaged file is never saved.

    Raises RuntimeError (not assert, so that python -O keeps the check) naming the file and the path.
    """
    text = "[deps]\n" + "".join(f"{n} = {toml_string(p['uuid'])}\n" for n, p in projects.items())
    text += "\n[sources]\n" + "".join(f"{n} = {{path = {toml_string(p.as_posix())}}}\n" for n, p in roots.items())
    try:
        loaded = tomllib.loads(text)
        ok = (loaded["deps"] == {n: p["uuid"] for n, p in projects.items()}
              and {n: s["path"] for n, s in loaded["sources"].items()} == {n: p.as_posix() for n, p in roots.items()})
    except (tomllib.TOMLDecodeError, KeyError, TypeError) as err:
        raise RuntimeError(f"Generated {destination} is not valid TOML for paths "
                           f"{[p.as_posix() for p in roots.values()]!r}: {err}") from None
    if not ok:
        raise RuntimeError(f"Generated {destination} does not read back as the intended deps and source paths "
                           f"{[p.as_posix() for p in roots.values()]!r}")
    return text.encode()


def prepare(out, inventory_only, fallback_depot=None):
    env = sample_environment(out, fallback_depot)
    if (out / "inventory.json").exists():
        validate_environment(json.loads((out / "inventory.json").read_text(encoding="utf-8")), env, fallback_depot is not None)
    roots = {"AspectWeaver": ROOT, **{name: ROOT / ".sample" / spec[0] for name, spec in LIBRARIES.items()}}
    projects = {name: tomllib.loads((path / "Project.toml").read_text(encoding="utf-8")) for name, path in roots.items()}
    for name, (_, expected) in LIBRARIES.items():
        actual = projects[name].get("version")
        if actual != expected:
            raise RuntimeError(f"{name}: expected library version {expected}, found {actual!r} "
                               f"in {roots[name] / 'Project.toml'}")
    selected = set()
    allfiles = []
    for name in LIBRARIES:
        files = sorted((roots[name] / "src").rglob("*.jl"), key=lambda p: (p.stat().st_size, p.relative_to(ROOT).as_posix()))
        if not files:
            raise RuntimeError(f"{name}: no .jl source files under {roots[name] / 'src'}")
        selected.update((files[-1], files[(len(files)-1)//2]))
        allfiles.extend(files)
    rows = [{"path": p.relative_to(ROOT).as_posix(), "bytes": p.stat().st_size,
             "sha256": hashlib.sha256(p.read_bytes()).hexdigest(), "timing_selected": p in selected}
            for p in sorted(allfiles)]
    save(out / "inventory.json", json_bytes({"selection_rule": "largest and lower size median per library; chosen before parse/support outcomes", "files": rows, "sample_environment": environment_configuration(env)}))
    save(out / "environment/Project.toml", environment_project(projects, roots, out / "environment/Project.toml"))
    save(out / "selected.txt", ("\n".join(r["path"] for r in rows if r["timing_selected"]) + "\n").encode())
    print("INVENTORY_PASS", len(rows), "selected", len(selected), flush=True)
    if inventory_only:
        return
    depot = out / "depot"
    depot.mkdir(exist_ok=True)
    checks = []
    for label, code in [
        ("prepare-resolve", 'VERSION == v"1.13.1" || error("Julia 1.13.1 is required, found $VERSION"); using Pkg; Pkg.offline(true); Pkg.resolve(); println("OFFLINE_RESOLVE_PASS")'),
        ("prepare-load", 'VERSION == v"1.13.1" || error("Julia 1.13.1 is required, found $VERSION"); using AspectWeaver,CSV,DataFrames,Optim; for m in (AspectWeaver,CSV,DataFrames,Optim); println(nameof(m),"|",pkgversion(m),"|",pathof(m)); end; println("LOAD_PASS")'),
    ]:
        command = ["julia", "--startup-file=no", "--history-file=no", "--compiled-modules=existing", "--project=" + str(out / "environment"), "-e", code]
        try:
            run = subprocess.run(command, cwd=ROOT, env=env, capture_output=True, timeout=240)
            status, stdout, stderr = run.returncode, run.stdout, run.stderr
        except subprocess.TimeoutExpired as err:
            status, stdout, stderr = "TIMEOUT", err.stdout or b"", err.stderr or b""
        (out / f"{label}.stdout.log").write_bytes(stdout)
        (out / f"{label}.stderr.log").write_bytes(stderr)
        checks.append({"stage": label, "command": command, "status": status, "sample_environment": environment_configuration(env)})
        (out / "preparation-executions.json").write_bytes(json_bytes(checks))
        print(label, status, flush=True)
        if status != 0:
            raise SystemExit("Offline preparation failed; inspect logs for missing cache, compatibility or artifacts. No network fallback was attempted.")


def stably_applied(by_run, path):
    """True when one fixed file applied the same non-zero selection in all 3 runs and all 7 trials, all PASS."""
    runs = {}
    for run in (1, 2, 3):
        cell = [r for r in by_run[run] if r["path"] == path and r["matrix"] == "match" and r["probe"] == "weave_inclusive"]
        diagnostics = [r for r in by_run[run] if r["path"] == path and r["matrix"] == "match" and r["probe"] == "diagnostics"]
        if diagnostics or sorted(r["trial"] for r in cell) != [str(t) for t in range(1, 8)] \
                or any(r["status"] != "PASS" for r in cell):
            return False
        runs[run] = cell
    _, consistent = run_diagnostics(runs)
    return consistent and int(runs[1][0]["applied"] or 0) > 0


def supplement(out, fallback_depot=None):
    env = sample_environment(out, fallback_depot)
    inventory = json.loads((out / "inventory.json").read_text())
    validate_environment(inventory, env, fallback_depot is not None)
    by_run = {}
    for run in (1, 2, 3):
        with (out / f"run-{run}.source.csv").open(encoding="utf-8", newline="") as handle:
            by_run[run] = list(csv.DictReader(handle))
        validate_source_diagnostics(by_run[run], out / f"run-{run}.source.csv")
    # Coverage needs one fixed primary file, so successes of different files never add up.
    coverage = {spec[0]: any(stably_applied(by_run, r["path"]) for r in inventory["files"]
                             if r.get("timing_selected") and r["path"].split("/")[1] == spec[0])
                for spec in LIBRARIES.values()}
    census = load_census(out, [r["path"] for r in inventory["files"]])
    eligible = {r["path"] for r in census if r["strict"] == "false" and r["status"] == "PASS" and int(r["selected"]) > 0}
    chosen, groups = [], {}
    for lib, covered in coverage.items():
        if covered:
            continue
        candidates = sorted((r for r in inventory["files"] if r["path"] in eligible and r["path"].split("/")[1] == lib), key=lambda r: (r["bytes"], r["path"]))
        groups[lib] = candidates
        if candidates:
            chosen.append(candidates[(len(candidates)-1)//2])
    report = {"primary_matching_coverage": coverage,
              "selection_rule": "lower size median (bytes,path) among census PASS strict=false with named execution selected>0; at most one per missing library; separate supplemental cohort; no replacement",
              "eligible": groups, "chosen": chosen,
              "primary_inventory_sha256": hashlib.sha256((out / "inventory.json").read_bytes()).hexdigest()}
    save(out / "supplemental-inventory.json", json_bytes(report))
    save(out / "supplemental.txt", ("\n".join(r["path"] for r in chosen) + "\n").encode())
    print("SUPPLEMENT_CHOICES", [r["path"] for r in chosen])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--inventory-only", action="store_true")
    parser.add_argument("--supplement", action="store_true")
    parser.add_argument("--fallback-depot", type=Path)
    args = parser.parse_args()
    destination = args.output.resolve()
    supplement(destination, args.fallback_depot) if args.supplement else prepare(destination, args.inventory_only, args.fallback_depot)


if __name__ == "__main__":
    main()
