"""Aggregate three independent runtime CSVs (Python standard library only)."""
import csv
import hashlib
import math
import os
import re
import statistics
import sys
from pathlib import Path

# Columns written once per Julia process by benchmark/runtime.jl (measure_runtime).
IDENTITY_COLUMNS = ("run_uuid", "julia_version", "fixture_id", "started_unix_ms")
# Conditions that must match across the three processes for a comparable summary.
MATCHED_COLUMNS = ("julia_version", "fixture_id")
# Measurement columns every runtime CSV row must carry.
MEASUREMENT_COLUMNS = ("case", "sample", "variant", "iterations", "seconds", "bytes", "allocations", "gctime",
                       "checksum", "order")
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")


class RunSummaryError(ValueError):
    """Inputs that cannot be summarized as three independent process runs."""


def check_distinct_files(paths):
    """Reject inputs that resolve to the same file (spelling, symbolic or hard link)."""
    if len(paths) != 3:
        raise RunSummaryError(f"three independent process runs required, got {len(paths)} input files")
    resolved = []
    for p in paths:
        real = os.path.realpath(os.path.abspath(p))
        if not os.path.isfile(real):
            raise RunSummaryError(f"input is not a file: {p}")
        for i, other in enumerate(resolved):
            if os.path.normcase(real) == os.path.normcase(other) or os.path.samefile(real, other):
                raise RunSummaryError(f"same file given twice: {paths[i]!r} and {p!r} -> {real}")
        resolved.append(real)


def check_destination(paths, destination):
    """Reject an output that is one of the inputs by path or as the same file (symbolic or hard link).

    Runs before the output is opened for writing, which would truncate the measurement data.
    """
    target = os.path.realpath(os.path.abspath(destination))
    for p in paths:
        real = os.path.realpath(os.path.abspath(p))
        same = os.path.normcase(real) == os.path.normcase(target)
        if not same and os.path.exists(target) and os.path.exists(real):
            same = os.path.samefile(real, target)
        if same:
            raise RunSummaryError(f"output '{destination}' is the same file as input '{p}' -> {real}")


def check_fieldnames(fieldnames, path):
    """Reject ambiguous DictReader headers before row keys can overwrite each other."""
    seen = set()
    for position, column in enumerate(fieldnames or (), 1):
        if not column:
            raise RunSummaryError(f"{path}: empty column name at position {position}")
        if column in seen:
            raise RunSummaryError(f"{path}: duplicate column {column!r} at position {position}")
        seen.add(column)


def run_identity(run, path):
    """Return the identity dict of one process CSV, or None for the legacy layout."""
    columns = set(run[0]) if run else set()
    present = [c for c in IDENTITY_COLUMNS if c in columns]
    if not present:
        return None
    if len(present) != len(IDENTITY_COLUMNS):
        raise RunSummaryError(f"{path}: incomplete identity columns {present}")
    identity = {}
    for column in IDENTITY_COLUMNS:
        values = {r[column] for r in run}
        if len(values) != 1 or not next(iter(values)):
            raise RunSummaryError(f"{path}: {column} must be one non-empty value per process, got {sorted(values)}")
        identity[column] = values.pop()
    if not UUID_RE.match(identity["run_uuid"]):
        raise RunSummaryError(f"{path}: run_uuid is not a lowercase UUID version 4: {identity['run_uuid']!r}")
    return identity


CASES_RE = re.compile(r"(?:^|:)cases=(\d+)(?::|$)")


def check_case_count(fixture_id, run, path):
    """Require the `cases=N` of fixture_id to equal the number of distinct cases in the CSV."""
    m = CASES_RE.search(fixture_id)
    if m is None:
        return
    expected = int(m.group(1))
    actual = len({r["case"] for r in run})
    if actual != expected:
        raise RunSummaryError(f"{path}: fixture_id {fixture_id!r} declares cases={expected} "
                              f"but the CSV has {actual} distinct cases")


def check_independent(runs, paths):
    """Verify three distinct Julia processes with matching conditions; return the identities.

    Returns None when every input uses the legacy layout without identity columns.
    """
    identities = [run_identity(run, p) for run, p in zip(runs, paths)]
    legacy = [p for p, ident in zip(paths, identities) if ident is None]
    if legacy and len(legacy) != len(paths):
        raise RunSummaryError(f"cannot mix legacy CSVs without run identity with identified runs: {legacy}")
    if legacy:
        return None
    uuids = [ident["run_uuid"] for ident in identities]
    if len(set(uuids)) != len(uuids):
        raise RunSummaryError(f"run_uuid repeats across inputs (copies of one process run): {uuids}")
    for column in MATCHED_COLUMNS:
        values = [ident[column] for ident in identities]
        if len(set(values)) != 1:
            raise RunSummaryError(f"{column} differs across process runs: {values}")
    return identities


# Every case of every process carries exactly one row per (sample, variant) of this key set.
SAMPLES = range(1, 10)
VARIANTS = ("plain", "aop")


def require_checksum(raw, where):
    """Reject a checksum that is not a UInt64 decimal (Julia writes t.value::UInt64); the string is left as is."""
    checksum = raw.get("checksum")
    if (not isinstance(checksum, str) or not checksum.isascii() or not checksum.isdigit()
            or int(checksum) >= 2**64):
        raise RunSummaryError(f"{where}: column 'checksum' must be a UInt64 decimal integer, "
                              f"got {checksum!r}")


class Measurement:
    """One CSV row with its numeric columns converted and range-checked once.

    Ranges follow benchmark/runtime.jl: iterations is the positive batch size, seconds the
    wall time of @timed (finite, positive), bytes and allocations non-negative counters, and
    gctime the GC pause time inside the same @timed call (finite, non-negative, at most
    seconds). Explicit raises (not assert) so that the checks also run under python -O.
    """

    __slots__ = ("raw", "line", "sample", "iterations", "seconds", "bytes", "allocations", "gctime", "order")

    def __init__(self, raw, path, line):
        self.raw = raw
        self.line = line
        where = (f"{path}: line {line} case {raw.get('case')!r} sample {raw.get('sample')!r} "
                 f"variant {raw.get('variant')!r}")
        self.sample = number(raw, "sample", int, where)
        for column, value in validate_metrics(raw, where).items():
            setattr(self, column, value)
        self.order = number(raw, "order", int, where)
        require_checksum(raw, where)


def validate_metrics(raw, where):
    """Parse and validate the numeric fields shared by Julia @timed CSV formats."""
    values = {column: number(raw, column, kind, where) for column, kind in (
        ("iterations", int), ("seconds", float), ("bytes", int),
        ("allocations", int), ("gctime", float),
    )}
    require(where, raw, "iterations", values["iterations"] > 0, "a positive integer")
    require(where, raw, "seconds", math.isfinite(values["seconds"]) and values["seconds"] > 0, "finite and positive")
    for column in ("bytes", "allocations"):
        require(where, raw, column, values[column] >= 0, "a non-negative integer")
    require(where, raw, "gctime", math.isfinite(values["gctime"]) and values["gctime"] >= 0, "finite and non-negative")
    require(where, raw, "gctime", values["gctime"] <= values["seconds"],
            f"at most seconds ({raw['seconds']!r}), the @timed wall time that contains it")
    return values


def number(raw, column, kind, where):
    """Convert one numeric column, reporting malformed values as RunSummaryError."""
    try:
        return kind(raw[column])
    except (KeyError, TypeError, ValueError):
        raise RunSummaryError(f"{where}: column {column!r} is not a valid {kind.__name__}: "
                              f"{raw.get(column)!r}") from None


def require(where, raw, column, ok, requirement):
    """Raise RunSummaryError naming the row and column unless ok."""
    if not ok:
        raise RunSummaryError(f"{where}: column {column!r} must be {requirement}, got {raw[column]!r}")


def check_keys(path, rows):
    """Require each case's (sample, variant) keys to equal SAMPLES x VARIANTS exactly.

    One rule covers missing, duplicate, unknown-variant and out-of-range-sample rows.
    """
    seen = {}
    for m in rows:
        case, variant = m.raw["case"], m.raw["variant"]
        where = (f"{path}: line {m.line} case {case!r} sample {m.raw['sample']!r} "
                 f"variant {variant!r}")
        if m.sample not in SAMPLES:
            raise RunSummaryError(f"{where}: column 'sample' must be in 1..9")
        if variant not in VARIANTS:
            raise RunSummaryError(f"{where}: column 'variant' must be one of {list(VARIANTS)}")
        first = seen.setdefault((case, m.sample, variant), m)
        if first is not m:
            raise RunSummaryError(f"{where}: duplicate (case, sample, variant) row; first at line {first.line}")
    for case in dict.fromkeys(m.raw["case"] for m in rows):
        for sample in SAMPLES:
            for variant in VARIANTS:
                if (case, sample, variant) not in seen:
                    raise RunSummaryError(f"{path}: case {case!r} sample {sample} variant {variant!r}: "
                                          f"missing row (column 'sample' / 'variant')")


def index_run(run, path):
    """Validate every row of one process run, then index it by (case, sample), (case, variant)
    and case, keeping file order."""
    measurements = [Measurement(raw, path, line) for line, raw in enumerate(run, 2)]
    check_keys(path, measurements)
    by_sample, by_variant, by_case = {}, {}, {}
    for m in measurements:
        case = m.raw["case"]
        by_sample.setdefault((case, m.sample), []).append(m)
        by_variant.setdefault((case, m.raw["variant"]), []).append(m)
        by_case.setdefault(case, []).append(m.raw)
    return by_sample, by_variant, by_case


def check_run(name, by_sample, path):
    """Validate the nine alternating plain/AOP sample pairs of one case in one process.

    check_keys has already guaranteed one plain and one aop row per sample.
    Explicit raises (not assert) so that the checks also run under python -O.
    """
    for sample in SAMPLES:
        pair = by_sample[(name, sample)]
        raw = [m.raw for m in pair]
        where = f"{path}: case {name!r} sample {sample}"
        variants = [r["variant"] for r in raw]
        if raw[0]["iterations"] != raw[1]["iterations"]:
            raise RunSummaryError(f"{where}: plain and aop iterations differ: "
                                  f"{raw[0]['iterations']!r} != {raw[1]['iterations']!r}")
        if raw[0]["checksum"] != raw[1]["checksum"]:
            raise RunSummaryError(str((name, sample)))
        if "state" in raw[0] and raw[0]["state"] != raw[1]["state"]:
            raise RunSummaryError(str((name, sample, "full final state")))
        expected = ["plain", "aop"] if sample % 2 else ["aop", "plain"]
        if variants != expected:
            raise RunSummaryError(f"{where}: variant order must be {expected}, got {variants}")
        orders = [m.order for m in pair]
        if orders != [1, 2]:
            raise RunSummaryError(f"{where}: order must be [1, 2], got {orders}")


def summarize_variant(row, variant, groups):
    """Fill the variant columns from the per-process row groups; return the process medians."""
    if not all(len(g) == 9 for g in groups):
        raise RunSummaryError(f"case {row['case']!r} {variant}: expected 9 samples per process, "
                              f"got {[len(g) for g in groups]}")
    times_by_process = [[m.seconds * 1e9 / m.iterations for m in g] for g in groups]
    medians = [statistics.median(times) for times in times_by_process]
    row[f"{variant}_ns"] = statistics.median(medians)
    row[f"{variant}_process_min_ns"] = min(medians)
    row[f"{variant}_process_max_ns"] = max(medians)
    row[f"{variant}_min_raw_sample_seconds"] = min(m.seconds for g in groups for m in g)
    for metric in ("bytes", "allocations"):
        row[f"{variant}_{metric}"] = statistics.median(
            statistics.median(getattr(m, metric) / m.iterations for m in g) for g in groups)
    times = [t for process_times in times_by_process for t in process_times]
    row[f"{variant}_sample_min_ns"] = min(times)
    row[f"{variant}_sample_max_ns"] = max(times)
    row[f"{variant}_gc_fraction"] = (sum(m.gctime for g in groups for m in g)
                                     / sum(m.seconds for g in groups for m in g))
    return medians


def aggregate(paths, destination):
    check_distinct_files(paths)
    check_destination(paths, destination)
    runs = []
    for p in paths:
        with Path(p).open(newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            check_fieldnames(reader.fieldnames, p)
            runs.append([dict(r) for r in reader])
        if not runs[-1]:
            raise RunSummaryError(f"{p}: no measurement rows")
        missing = [c for c in MEASUREMENT_COLUMNS if c not in runs[-1][0]]
        if missing:
            raise RunSummaryError(f"{p}: missing measurement columns {missing}")
    identities = check_independent(runs, paths)
    if identities:
        for identity, run, p in zip(identities, runs, paths):
            check_case_count(identity["fixture_id"], run, p)
    names = list(dict.fromkeys(r["case"] for r in runs[0]))
    indexes = [index_run(run, p) for run, p in zip(runs, paths)]
    for run, p, (by_sample, _, _) in zip(runs, paths, indexes):
        cases = list(dict.fromkeys(r["case"] for r in run))
        if cases != names:
            raise RunSummaryError(f"{p}: case order {cases} differs from the first input {names}")
        for name in names:
            check_run(name, by_sample, p)
    rows = []
    for name in names:
        row = {"case": name}
        process_medians = {}
        for variant in ("plain", "aop"):
            groups = [by_variant.get((name, variant), []) for _, by_variant, _ in indexes]
            process_medians[variant] = summarize_variant(row, variant, groups)
        row["ratio"] = row["aop_ns"] / row["plain_ns"]
        row["delta_ns"] = row["aop_ns"] - row["plain_ns"]
        process_ratios = [aop / plain for plain, aop in zip(process_medians["plain"], process_medians["aop"])]
        row["process_ratio_min"] = min(process_ratios)
        row["process_ratio_max"] = max(process_ratios)
        # Keep raw per-process iteration/checksum pairs for durable reports.
        checksum_by_iterations = {}
        for i, (run, (_, _, by_case)) in enumerate(zip(runs, indexes), 1):
            case_rows = by_case[name]
            pairs = {(r["iterations"], r["checksum"]) for r in case_rows}
            if len(pairs) != 1:
                raise RunSummaryError(str((name, i, "changing checksum within a process")))
            iterations, checksum = pairs.pop()
            # Processes tune their own iteration count, so only equal counts must agree.
            first_process, first_checksum = checksum_by_iterations.setdefault(iterations, (i, checksum))
            if first_checksum != checksum:
                raise RunSummaryError(f"case {name!r} iterations {iterations}: checksum differs between "
                                      f"process {first_process} ({first_checksum!r}) and process {i} ({checksum!r})")
            row[f"process{i}_iterations_checksum"] = f"{iterations}:{checksum}"
            if "state" in run[0]:
                states = {r["state"] for r in case_rows}
                if len(states) != 1:
                    raise RunSummaryError(str((name, i, "changing final state within process")))
                row[f"process{i}_state_sha256"] = hashlib.sha256(states.pop().encode("utf-8")).hexdigest()
        payload = "\n".join(row[f"process{i}_iterations_checksum"] for i in range(1, 4))
        row["checksum_sha256"] = hashlib.sha256(payload.encode("utf-8")).hexdigest()
        # Legacy CSVs carry no process identity; independence is then not verified.
        row["independence"] = "verified" if identities else "unverified-legacy"
        for i in range(1, 4):
            row[f"process{i}_run_uuid"] = identities[i - 1]["run_uuid"] if identities else ""
        for column in MATCHED_COLUMNS:
            row[column] = identities[0][column] if identities else ""
        rows.append(row)
    with Path(destination).open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    for row in rows:
        def time(v):
            return f'{row[v+"_ns"]:.2f} [{row[v+"_process_min_ns"]:.2f}, {row[v+"_process_max_ns"]:.2f}]'
        print(f'| {row["case"]} | {time("plain")} | {time("aop")} | {row["ratio"]:.2f} | {row["delta_ns"]:.2f} | {row["plain_bytes"]:.2f} / {row["aop_bytes"]:.2f} | {row["plain_allocations"]:.2f} / {row["aop_allocations"]:.2f} |')


    if not identities:
        print("WARNING: legacy runtime CSVs without run_uuid; process independence is unverified", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit("usage: runtime_summary.py RUN1.csv RUN2.csv RUN3.csv SUMMARY.csv")
    try:
        aggregate(sys.argv[1:4], sys.argv[4])
    except RunSummaryError as e:
        sys.exit(f"runtime_summary: {e}")
