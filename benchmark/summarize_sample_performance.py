"""Validate complete raw outputs and summarize per-operation and paired results."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
import statistics as st

if __package__:
    from .runtime_summary import RunSummaryError, number, require_checksum, validate_metrics
else:
    from runtime_summary import RunSummaryError, number, require_checksum, validate_metrics


def validate_trials(key, runs, expected):
    if set(runs) != {1, 2, 3}:
        raise RunSummaryError(f"{key}: expected three process runs")
    for run, rows in runs.items():
        trials = set()
        for row in rows:
            where = f"{key}: run {run} trial {row.get('trial')!r}"
            trial = number(row, "trial", int, where)
            if trial in trials:
                raise RunSummaryError(f"{where}: duplicate trial")
            trials.add(trial)
            validate_metrics(row, where)
        if trials != set(range(1, expected + 1)):
            raise RunSummaryError(f"{key}: run {run}: expected trial IDs 1..{expected}")


def distribution(values):
    q = st.quantiles(values, n=4, method="inclusive") if len(values) > 1 else [values[0]] * 3
    return {"median": st.median(values), "q1": q[0], "q3": q[2], "iqr": q[2]-q[0],
            "min": min(values), "max": max(values), "n": len(values)}


INDEPENDENT_PROBES = ("parse_preloaded_string", "prepare_copy_includes_attr", "select_inclusive")
MATRIX_LABELS = ("empty", "no_match", "match", "match4")
MATRIX_PROBES = ("weave_inclusive", "preview_inclusive")
EXPECTED_CELLS = ({("independent", probe) for probe in INDEPENDENT_PROBES}
                  | {(label, probe) for label in MATRIX_LABELS for probe in MATRIX_PROBES})


def check_cells(run, rows):
    """Every source of one process run must account for each expected (matrix, probe) cell exactly once."""
    for path in sorted({r["path"] for r in rows}):
        passed, failed = set(), set()
        for row in (r for r in rows if r["path"] == path):
            cell = (row["matrix"], row["probe"])
            where = f"{path}: run {run}: {cell}"
            if row["status"] == "PASS":
                if cell not in EXPECTED_CELLS:
                    raise RunSummaryError(f"{where}: unknown measurement cell")
                passed.add(cell)
            elif row["status"] == "FAIL":
                if cell not in EXPECTED_CELLS and not (cell[0] in MATRIX_LABELS and cell[1] == "diagnostics"):
                    raise RunSummaryError(f"{where}: unknown failure cell")
                if cell in failed:
                    raise RunSummaryError(f"{where}: duplicate failure row")
                failed.add(cell)
            else:
                raise RunSummaryError(f"{where}: unknown status {row['status']!r}")
        # A failed matrix diagnostics pass replaces both probes of that matrix.
        failed_cells = {c for c in failed if c[1] != "diagnostics"}
        failed_cells |= {(m, probe) for m, p in failed if p == "diagnostics" for probe in MATRIX_PROBES}
        if passed & failed_cells:
            raise RunSummaryError(f"{path}: run {run}: cell both measured and failed: {sorted(passed & failed_cells)}")
        missing = EXPECTED_CELLS - passed - failed_cells
        if missing:
            raise RunSummaryError(f"{path}: run {run}: missing measurement cells {sorted(missing)}")


def validate_source_diagnostics(rows, filename):
    """Check counts where Julia has a summary, and blanks where no summary is available."""
    for line, row in enumerate(rows, 2):
        matrix, probe, status = (row.get(k) for k in ("matrix", "probe", "status"))
        if matrix in MATRIX_LABELS and probe in MATRIX_PROBES:
            numeric = {"selected", "applied", "issues"}
        elif status == "PASS" and (matrix, probe) == ("independent", "select_inclusive"):
            numeric = {"selected", "issues"}
        else:
            numeric = set()
        for column in ("selected", "applied", "issues"):
            value = row.get(column)
            valid = (isinstance(value, str) and re.fullmatch(r"[0-9]+", value)
                     if column in numeric else value == "")
            if not valid:
                expected = "a non-negative decimal integer" if column in numeric else "blank"
                raise RunSummaryError(f"{filename}: line {line}: path {row.get('path')!r}: "
                                      f"column '{column}' must be {expected}, got {value!r}")


def collect_source(out, name, paths, failures):
    """Read the three process CSVs of a source stage; return PASS rows grouped by cell and run."""
    groups = {}
    allrows = []
    for run in range(1, 4):
        with (out / name.format(run=run)).open(encoding="utf-8", newline="") as handle:
            rows = list(csv.DictReader(handle))
        if {r["path"] for r in rows} != paths:
            raise RunSummaryError(f"run {run}: paths differ from inventory")
        check_cells(run, rows)
        validate_source_diagnostics(rows, out / name.format(run=run))
        for row in rows:
            row["run"] = run
            if row["status"] != "PASS":
                failures.append(row)
                continue
            groups.setdefault((row["path"], row["matrix"], row["probe"]), {}).setdefault(run, []).append(row)
            allrows.append(row)
    return groups, allrows


CENSUS_FILES = ("census-1.csv", "census-2.csv", "census-3.csv")
CENSUS_STATUSES = ("PASS", "FAIL")
CENSUS_STRICTS = ("true", "false")


def validate_census(rows, inventory_paths, origins=None):
    """Require exactly one strict=true and one strict=false row per inventory path, with valid values.

    origins[i] names where rows[i] was read (file and line) for the error text.
    """
    inventory_paths = set(inventory_paths)
    expected = 2 * len(inventory_paths)
    if len(rows) != expected:
        raise RunSummaryError(f"census: expected {expected} rows, got {len(rows)}")
    seen = set()
    for index, row in enumerate(rows):
        origin = origins[index] if origins else f"row {index + 1}"
        path, status, strict = row.get("path"), row.get("status"), row.get("strict")
        where = f"census: {origin}: path {path!r}"
        if path not in inventory_paths:
            raise RunSummaryError(f"{where}: path is not in the inventory")
        if strict not in CENSUS_STRICTS:
            raise RunSummaryError(f"{where}: column 'strict' must be one of {CENSUS_STRICTS}, got {strict!r}")
        if status not in CENSUS_STATUSES:
            raise RunSummaryError(f"{where}: column 'status' must be one of {CENSUS_STATUSES}, got {status!r}")
        selected = row.get("selected")
        # Julia writes a non-negative decimal count; a failed execution records no count.
        if not (isinstance(selected, str) and (re.fullmatch(r"[0-9]+", selected) or (status == "FAIL" and selected == ""))):
            raise RunSummaryError(f"{where}: column 'selected' must be an integer, got {selected!r}")
        if (path, strict) in seen:
            raise RunSummaryError(f"{where}: duplicate row for strict={strict}")
        seen.add((path, strict))
    # With the count, membership and uniqueness checks above every path has exactly one row per strictness.
    for path in sorted(inventory_paths):
        for strict in CENSUS_STRICTS:
            if (path, strict) not in seen:
                raise RunSummaryError(f"census: path {path!r}: missing strict={strict} row")


def load_census(out, inventory_paths):
    """Read the three census CSVs of an output directory and return their validated rows."""
    missing = [name for name in CENSUS_FILES if not (out / name).is_file()]
    if missing:
        raise RunSummaryError(f"census: missing files {missing}")
    extra = sorted(p.name for p in out.glob("census-*.csv") if p.name not in CENSUS_FILES)
    if extra:
        raise RunSummaryError(f"census: unexpected files {extra}")
    inventory_paths = list(inventory_paths)
    rows, origins = [], []
    for index, name in enumerate(CENSUS_FILES):
        start = len(rows)
        with (out / name).open(encoding="utf-8", newline="") as handle:
            for line, row in enumerate(csv.DictReader(handle), 2):
                rows.append(row)
                origins.append(f"{name} line {line}")
        expected = set(inventory_paths[index * 32:(index + 1) * 32])
        found = {row.get("path") for row in rows[start:]}
        if found != expected:
            raise RunSummaryError(f"census: {name}: paths differ from inventory partition "
                                  f"(missing {sorted(expected - found)}, extra {sorted(found - expected)})")
    validate_census(rows, inventory_paths, origins)
    return rows


# Julia lists the variants in this order and rotates it by trial; counters of the counting variants equal iterations.
RUNTIME_VARIANTS = ("baseline", "manual", "noop", "woven")
COUNTING_VARIANTS = ("manual", "woven")
RUNTIME_CASES = {"csv_read": "library_boundary", "csv_write": "library_boundary", "df_group": "library_boundary",
                 "df_transform": "library_boundary", "optim_solve": "library_boundary",
                 "internal_csv": "extracted_helper", "internal_dataframes": "extracted_helper",
                 "internal_optim": "extracted_helper"}


def validate_runtime_rows(rows):
    """Check the case/category names, measurement order and counters of the runtime rows of three runs."""
    keys = {run: set() for run in (1, 2, 3)}
    for row in rows:
        run, case, category, variant = (row.get(k) for k in ("run", "case", "category", "variant"))
        where = f"runtime: run {run} case {case!r} variant {variant!r} trial {row.get('trial')!r}"
        require_checksum(row, where)
        if RUNTIME_CASES.get(case) != category:
            raise RunSummaryError(f"{where}: unknown case or category {category!r}")
        if variant not in RUNTIME_VARIANTS:
            raise RunSummaryError(f"{where}: unknown variant")
        trial, iterations, order, counter = (number(row, column, int, where)
                                             for column in ("trial", "iterations", "order", "counter"))
        index = RUNTIME_VARIANTS.index(variant)
        expected_order = (index + (trial - 1) % len(RUNTIME_VARIANTS)) % len(RUNTIME_VARIANTS) + 1
        if order != expected_order:
            raise RunSummaryError(f"{where}: order {order} differs from the rotation position {expected_order}")
        expected_counter = iterations if variant in COUNTING_VARIANTS else 0
        if counter != expected_counter:
            raise RunSummaryError(f"{where}: counter differs from the expected {expected_counter}: got {counter}")
        keys[run].add((case, category, variant))
    expected_keys = {(case, category, variant) for case, category in RUNTIME_CASES.items()
                     for variant in RUNTIME_VARIANTS}
    for run, found in keys.items():
        if found != expected_keys:
            raise RunSummaryError(f"runtime: run {run}: cases differ from the expected set "
                                  f"(missing {sorted(expected_keys - found)}, unexpected {sorted(found - expected_keys)})")


def group_record(key, runs, expected, cap):
    validate_trials(key, runs, expected)
    for run, rows in runs.items():
        counts = {int(r["iterations"]) for r in rows}
        if len(counts) != 1:
            raise RunSummaryError(f"{key}: run {run}: iterations vary between trials: {sorted(counts)}")
        if max(counts) > cap:
            raise RunSummaryError(f"{key}: run {run}: iterations {max(counts)} exceed the repetition cap {cap}")
    record = {"key": key, "processes": {}, "across_processes": {}}
    for metric in ("seconds", "bytes", "allocations", "gctime"):
        medians = []
        for run, rows in runs.items():
            stat = distribution([float(r[metric])/int(r["iterations"]) for r in rows])
            record["processes"].setdefault(run, {})[metric] = stat
            medians.append(stat["median"])
        record["across_processes"][metric] = distribution(medians)
    record["batch_seconds"] = distribution([float(r["seconds"]) for rs in runs.values() for r in rs])
    record["under_target_samples"] = sum(float(r["seconds"]) < .020 for rs in runs.values() for r in rs)
    record["at_repetition_cap_samples"] = sum(int(r["iterations"]) == cap for rs in runs.values() for r in rs)
    return record


def run_diagnostics(runs):
    """Return each run's distinct selection results and whether every trial of every run agrees."""
    columns = ("selected", "applied", "issues")
    by_run = {run: sorted({tuple(row[k] for k in columns) for row in rows}) for run, rows in runs.items()}
    consistent = len(set().union(*by_run.values())) == 1
    return {run: [dict(zip(columns, values)) for values in distinct] for run, distinct in by_run.items()}, consistent


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--supplement", action="store_true")
    args = parser.parse_args()
    out = args.output
    if args.supplement:
        manifest = json.loads((out / "supplemental-inventory.json").read_text())
        selected = {r["path"] for r in manifest["chosen"]}
        failures = []
        groups, _ = collect_source(out, "supplement-run-{run}.source.csv", selected, failures)
        coverage = {p: False for p in selected}
        inconsistent = []
        records = []
        for key, runs in groups.items():
            record = group_record(key, runs, 7, 64)
            record["diagnostics"], consistent = run_diagnostics(runs)
            record["diagnostics_consistent"] = consistent
            records.append(record)
            path, matrix, probe = key
            if matrix == "match" and probe == "weave_inclusive":
                coverage[path] = consistent and int(runs[1][0]["applied"] or 0) > 0
                if not consistent:
                    inconsistent.append(path)
        result={"category":"separate selection-passing supplemental cohort; not representative or replacement", "source":records,"failures":failures,"matching_weave_coverage":coverage,"matching_weave_inconsistent":sorted(inconsistent),
            "raw_hashes":{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.glob("supplement-run-*.source.csv"))},
            "manifest_sha256":hashlib.sha256((out / "supplemental-inventory.json").read_bytes()).hexdigest(),"summarizer_sha256":hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
            "validation_sha256":hashlib.sha256(Path(__file__).with_name("runtime_summary.py").read_bytes()).hexdigest()}
        (out / "supplement-summary.json").write_bytes((json.dumps(result,indent=2)+"\n").encode())
        print("PASS supplement_groups=",len(records),"failures=",len(failures),"matching_coverage=",coverage,"matching_inconsistent=",sorted(inconsistent))
        return
    inventory = json.loads((out / "inventory.json").read_text())
    census = load_census(out, [r["path"] for r in inventory["files"]])
    results = {"census": census, "runtime": [], "source": [], "paired_runtime_ratios": [], "paired_source_ratios": [], "failures": []}
    for kind in ("runtime", "source"):
        if kind == "source":
            groups, allrows = collect_source(out, "run-{run}.source.csv",
                                             {r["path"] for r in inventory["files"] if r["timing_selected"]}, results["failures"])
        else:
            groups = {}
            allrows = []
            for run in range(1, 4):
                with (out / f"run-{run}.runtime.csv").open(encoding="utf-8", newline="") as handle:
                    for row in csv.DictReader(handle):
                        row["run"] = run
                        allrows.append(row)
            validate_runtime_rows(allrows)
            for row in allrows:
                groups.setdefault(tuple(row[k] for k in ("case", "category", "variant")), {}).setdefault(row["run"], []).append(row)
        for key, runs in groups.items():
            record = group_record(key, runs, 9 if kind == "runtime" else 7, 65536 if kind == "runtime" else 64)
            if kind == "source":
                record["diagnostics"] = [{k:r[k] for k in ("selected", "applied", "issues")} for r in [runs[1][0]]]
            record["repetitions"] = sorted({int(r["iterations"]) for rs in runs.values() for r in rs})
            results[kind].append(record)
        if kind=="source":
            by={(r["path"],r["matrix"],r["probe"],r["run"],r["trial"]):r for r in allrows}
            for path,matrix,probe in groups:
                if matrix in ("empty","independent") or (path,"empty",probe) not in groups:
                    continue
                processes={}
                for run in range(1,4):
                    ratios=[]
                    for trial in map(str,range(1,8)):
                        a=by[path,matrix,probe,run,trial]; b=by[path,"empty",probe,run,trial]
                        ratios.append((float(a["seconds"])/int(a["iterations"]))/(float(b["seconds"])/int(b["iterations"])))
                    processes[run]=distribution(ratios)
                results["paired_source_ratios"].append({"path":path,"matrix":matrix,"denominator":"empty","probe":probe,
                    "processes":processes,"across_process_medians":distribution([v["median"] for v in processes.values()])})
        if kind == "runtime":
            by = {(r["case"],r["variant"],r["run"],r["trial"]):r for r in allrows}
            for case in sorted({r["case"] for r in allrows}):
                for variant, denominator in (("noop","baseline"),("manual","baseline"),("woven","baseline"),("woven","manual")):
                    processes = {}
                    for run in range(1,4):
                        ratios=[]
                        for trial in map(str,range(1,10)):
                            a=by[case,variant,run,trial]; b=by[case,denominator,run,trial]
                            where = f"{case}: run {run} trial {trial}: {variant} vs {denominator}"
                            if a["iterations"] != b["iterations"]:
                                raise RunSummaryError(f"{where}: iterations differ")
                            if a["checksum"] != b["checksum"]:
                                raise RunSummaryError(f"{where}: checksum differs")
                            ratios.append(float(a["seconds"])/float(b["seconds"]))
                        processes[run]=distribution(ratios)
                    results["paired_runtime_ratios"].append({"case":case,"variant":variant,"denominator":denominator,
                        "processes":processes,"across_process_medians":distribution([v["median"] for v in processes.values()])})
    results["census_totals"] = {mode:{"pass":sum(r["status"]=="PASS" and r["strict"]==mode for r in census),
        "fail":sum(r["status"]=="FAIL" and r["strict"]==mode for r in census)} for mode in ("true","false")}
    results["raw_hashes"] = {p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.glob("*.csv"))}
    if len(results["runtime"]) != 32:
        raise RunSummaryError(f"expected 32 runtime groups, got {len(results['runtime'])}")
    results["summarizer_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    results["validation_sha256"] = hashlib.sha256(Path(__file__).with_name("runtime_summary.py").read_bytes()).hexdigest()
    (out / "summary.json").write_bytes((json.dumps(results,indent=2)+"\n").encode())
    print("PASS census=192 runtime_groups=",len(results["runtime"]),"source_groups=",len(results["source"]),"source_failures=",len(results["failures"]))


if __name__ == "__main__":
    main()
