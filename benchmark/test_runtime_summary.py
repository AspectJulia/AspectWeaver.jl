"""Regression tests for runtime_summary.py (Python standard library only).

Run: python benchmark/test_runtime_summary.py (also under python -O; the checks must not
depend on assert statements).
"""
import contextlib
import csv
import hashlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import runtime_summary  # noqa: E402

BASE = ["case", "sample", "variant", "iterations", "seconds", "bytes", "allocations", "gctime", "checksum", "order"]
IDENTITY = ["run_uuid", "julia_version", "fixture_id", "started_unix_ms"]


def write_run(path, run_uuid=None, julia_version="1.11.0", fixture_id="fixture-a", started=1, scale=1.0):
    """Write a valid synthetic runtime CSV; run_uuid=None writes the legacy layout."""
    header = BASE + (IDENTITY if run_uuid is not None else [])
    with Path(path).open("w", newline="", encoding="utf-8") as f:
        writer = csv.writer(f, lineterminator="\n")
        writer.writerow(header)
        for case in ("alpha", "beta"):
            for sample in range(1, 10):
                variants = ("plain", "aop") if sample % 2 else ("aop", "plain")
                for order, variant in enumerate(variants, 1):
                    seconds = scale * (0.010 if variant == "plain" else 0.012) * (1 + sample / 100)
                    row = [case, sample, variant, 100, seconds, 0, 0, 0.0, 7, order]
                    if run_uuid is not None:
                        row += [run_uuid, julia_version, fixture_id, started]
                    writer.writerow(row)


def edit_run(path, edit):
    """Rewrite a runtime CSV after edit(rows) changes its list of row dicts in place."""
    with Path(path).open(newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        header, rows = list(reader.fieldnames), list(reader)
    edit(rows)
    if rows and "state" in rows[0] and "state" not in header:
        header.insert(BASE.index("order") + 1, "state")
    with Path(path).open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=header, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def find(rows, case, sample, variant=None):
    """Return the rows of one (case, sample), optionally only one variant."""
    return [r for r in rows if r["case"] == case and r["sample"] == str(sample)
            and (variant is None or r["variant"] == variant)]


def set_field(case, sample, variant, field, value):
    def edit(rows):
        for r in find(rows, case, sample, variant):
            r[field] = value
    return edit


def swap_pair(case, sample):
    def edit(rows):
        a, b = find(rows, case, sample)
        i, j = rows.index(a), rows.index(b)
        rows[i], rows[j] = rows[j], rows[i]
    return edit


def drop_sample(case, sample):
    def edit(rows):
        rows[:] = [r for r in rows if not (r["case"] == case and r["sample"] == str(sample))]
    return edit


def extra_sample(case, sample):
    def edit(rows):
        last = max(i for i, r in enumerate(rows) if r["case"] == case)
        rows[last + 1:last + 1] = [dict(r, sample=str(sample)) for r in find(rows, case, 1)]
    return edit


def add_row(at_case, at_sample, at_variant, **fields):
    """Insert a copy of the (case, sample, variant) row right after it, with fields changed."""
    def edit(rows):
        source = find(rows, at_case, at_sample, at_variant)[0]
        rows.insert(rows.index(source) + 1, dict(source, **fields))
    return edit


def reverse_cases(rows):
    rows.sort(key=lambda r: r["case"] != "beta")


def set_all(case, samples, field, value):
    def edit(rows):
        for r in rows:
            if r["case"] == case and int(r["sample"]) in samples:
                r[field] = value
    return edit


# Malformed inputs: (name, file index 0-2, edit, message fragment, needs a state column).
# Each must be rejected with RunSummaryError before the summary file is created, also
# under python -O. Fragments of the former assert messages are kept verbatim.
MALFORMED = [
    ("checksum_differs_in_pair", 1, set_field("alpha", 2, "aop", "checksum", "999"), "('alpha', 2)", False),
    ("state_differs_in_pair", 2, set_field("beta", 4, "plain", "state", "other"),
     "('beta', 4, 'full final state')", True),
    ("iterations_differ_in_pair", 0, set_field("alpha", 3, "aop", "iterations", "101"), "iterations", False),
    ("variant_pair_not_plain_aop", 0, set_field("alpha", 5, "aop", "variant", "plain"), "variant", False),
    ("variant_order_not_alternating", 1, swap_pair("beta", 2), "variant", False),
    ("order_not_1_2", 0, set_field("alpha", 1, "plain", "order", "2"), "order", False),
    ("unexpected_order_value", 0, set_field("alpha", 6, "aop", "order", "3"), "order", False),
    ("zero_iterations", 2, set_field("alpha", 7, None, "iterations", "0"), "iterations", False),
    ("nonpositive_seconds", 1, set_field("beta", 8, "plain", "seconds", "0"), "seconds", False),
    ("nan_seconds", 1, set_field("beta", 9, "aop", "seconds", "nan"), "seconds", False),
    ("non_numeric_seconds", 0, set_field("alpha", 1, "aop", "seconds", "fast"), "seconds", False),
    ("non_numeric_sample", 0, set_field("beta", 3, "plain", "sample", "x"), "sample", False),
    ("non_numeric_order", 2, set_field("beta", 3, "plain", "order", "first"), "order", False),
    ("missing_sample", 1, drop_sample("alpha", 9), "sample", False),
    ("unexpected_sample", 0, extra_sample("beta", 10), "sample", False),
    ("case_order_differs", 2, reverse_cases, "case", False),
    ("checksum_changes_within_process", 0, set_all("alpha", range(4, 10), "checksum", "8"),
     "('alpha', 1, 'changing checksum within a process')", False),
    ("state_changes_within_process", 1, set_all("beta", range(6, 10), "state", "moved"),
     "('beta', 2, 'changing final state within process')", True),
    # Measurement ranges: every row, also those hidden by the per-process medians.
    ("nan_gctime", 0, set_field("alpha", 1, "plain", "gctime", "nan"), "column 'gctime'", False),
    ("inf_gctime", 0, set_field("alpha", 1, "plain", "gctime", "inf"), "column 'gctime'", False),
    ("negative_gctime", 0, set_field("alpha", 1, "plain", "gctime", "-0.0001"), "column 'gctime'", False),
    ("gctime_exceeds_seconds", 1, set_field("beta", 4, "aop", "gctime", "1.5"), "column 'gctime'", False),
    ("negative_bytes", 0, set_field("alpha", 1, "plain", "bytes", "-100"), "column 'bytes'", False),
    ("negative_allocations", 0, set_field("alpha", 1, "plain", "allocations", "-1"),
     "column 'allocations'", False),
    ("non_integer_bytes", 2, set_field("alpha", 2, "aop", "bytes", "1.5"), "column 'bytes'", False),
    ("negative_iterations", 2, set_field("beta", 5, None, "iterations", "-100"), "column 'iterations'", False),
    ("inf_seconds", 1, set_field("alpha", 6, "plain", "seconds", "inf"), "column 'seconds'", False),
    # Every row must belong to the {1..9} x {plain, aop} key set of its case.
    ("unvalidated_row_sample_10", 0,
     add_row("alpha", 9, "aop", sample="10", variant="unvalidated", seconds="nan", bytes="-1",
             allocations="-1", gctime="nan", order="3"), "line 20", False),
    ("unknown_variant_sample_10_valid_values", 0,
     add_row("alpha", 9, "aop", sample="10", variant="unvalidated", order="3"), "column 'sample'", False),
    ("unknown_variant_in_sample", 1, add_row("beta", 3, "aop", variant="other", order="3"),
     "column 'variant'", False),
    ("sample_zero", 2, add_row("alpha", 1, "aop", sample="0"), "column 'sample'", False),
    ("duplicate_row", 0, add_row("beta", 7, "plain", order="3"), "duplicate", False),
    # The checksum is a UInt64 decimal integer, as Julia writes t.value::UInt64.
    ("empty_checksum", 0, set_field("alpha", 1, None, "checksum", ""), "column 'checksum'", False),
    ("non_numeric_checksum", 1, set_field("beta", 2, None, "checksum", "abc"), "column 'checksum'", False),
    ("negative_checksum", 2, set_field("alpha", 3, None, "checksum", "-1"), "column 'checksum'", False),
    ("fractional_checksum", 0, set_field("alpha", 4, None, "checksum", "1.5"), "column 'checksum'", False),
    ("hex_checksum", 0, set_field("alpha", 5, None, "checksum", "0xff"), "column 'checksum'", False),
    ("overflow_checksum", 1, set_field("alpha", 6, None, "checksum", str(2**64)), "column 'checksum'", False),
    ("missing_one_row", 1, lambda rows: rows.remove(find(rows, "alpha", 4, "plain")[0]), "missing", False),
]

# sha256 of (summary CSV bytes, stdout) for valid inputs, produced by the version before
# the assert-to-RunSummaryError change; the change must not alter valid output.
GOLDEN = {
    "identified": ("94b89330b6fb57073ac49aa7baf3db171946e1085988fb7fd4973cff25b5e2da",
                   "eb758150a98abd510cab1db6dfecdee10ea429a1aa472cb2423942512a4cdbd1"),
    "legacy": ("114360bde65bb25dcad34395d48e00c2aabbec765589f628ddd0d38c8465b57b",
               "6a9b10652b685ddcc6660c11a7ada27fcacf9d4caf4d2e35b81c5dae91e1c4ab"),
}
SCRIPT = Path(runtime_summary.__file__).resolve()

UUIDS = [
    "0f0e7f6c-1a2b-4c3d-8e4f-5a6b7c8d9e01",
    "1f0e7f6c-1a2b-4c3d-8e4f-5a6b7c8d9e02",
    "2f0e7f6c-1a2b-4c3d-8e4f-5a6b7c8d9e03",
]


class RuntimeSummaryTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="runtime-summary-"))
        self.out = self.dir / "summary.csv"

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def run_aggregate(self, paths):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            runtime_summary.aggregate([str(p) for p in paths], str(self.out))
        with self.out.open(newline="", encoding="utf-8") as f:
            return list(csv.DictReader(f))

    def assert_rejected(self, paths, fragment):
        with self.assertRaises(runtime_summary.RunSummaryError) as ctx:
            self.run_aggregate(paths)
        self.assertIn(fragment, str(ctx.exception))
        self.assertFalse(self.out.exists(), "no summary file may be written on rejection")

    def duplicate_header(self, path, column):
        with path.open(newline="", encoding="utf-8") as f:
            rows = list(csv.reader(f))
        if column in rows[0]:
            position = rows[0].index(column)
        else:
            position = len(rows[0])
            rows[0].append(column)
            for row in rows[1:]:
                row.append("optional")
        rows[0].insert(position + 1, column)
        for row in rows[1:]:
            row.insert(position + 1, row[position])
        with path.open("w", newline="", encoding="utf-8") as f:
            csv.writer(f, lineterminator="\n").writerows(rows)

    def test_duplicate_and_empty_headers_rejected_before_output(self):
        for column in ("seconds", "checksum", "case", "run_uuid", "state"):
            with self.subTest(column=column):
                paths = self.new_runs()
                self.duplicate_header(paths[0], column)
                existing = self.dir / "preserved.csv"
                existing.write_text("keep me\n", encoding="utf-8")
                with self.assertRaises(runtime_summary.RunSummaryError) as ctx:
                    runtime_summary.aggregate(list(map(str, paths)), str(existing))
                message = str(ctx.exception)
                self.assertIn(str(paths[0]), message)
                self.assertIn(f"column {column!r}", message)
                self.assertIn("position", message)
                self.assertEqual(existing.read_text(encoding="utf-8"), "keep me\n")
                self.assertFalse(self.out.exists())
        paths = self.new_runs()
        with paths[0].open(newline="", encoding="utf-8") as f:
            rows = list(csv.reader(f))
        rows[0][rows[0].index("seconds")] = ""
        with paths[0].open("w", newline="", encoding="utf-8") as f:
            csv.writer(f, lineterminator="\n").writerows(rows)
        with self.assertRaises(runtime_summary.RunSummaryError) as ctx:
            runtime_summary.aggregate(list(map(str, paths)), str(self.out))
        self.assertIn(str(paths[0]), str(ctx.exception))
        self.assertIn("empty column name", str(ctx.exception))
        self.assertIn("position", str(ctx.exception))
        self.assertFalse(self.out.exists())

    def new_runs(self, overrides=None):
        overrides = overrides or {}
        paths = []
        for i, uuid in enumerate(UUIDS, 1):
            p = self.dir / f"run{i}.csv"
            kwargs = {"run_uuid": uuid, "started": i}
            kwargs.update(overrides.get(i, {}))
            write_run(p, **kwargs)
            paths.append(p)
        return paths

    def test_same_file_three_times_rejected(self):
        p = self.new_runs()[0]
        self.assert_rejected([p, p, p], "same file")

    def test_relative_and_absolute_spelling_rejected(self):
        paths = self.new_runs()
        rel = os.path.relpath(paths[0], Path.cwd()) if paths[0].drive == Path.cwd().drive else None
        if rel is None:
            self.skipTest("temporary directory on a different drive")
        self.assert_rejected([paths[0], rel, paths[1]], "same file")
        dotted = paths[0].parent / "." / ".." / paths[0].parent.name / paths[0].name
        self.assert_rejected([paths[0], dotted, paths[1]], "same file")

    def test_hard_link_rejected(self):
        paths = self.new_runs()
        link = self.dir / "hard.csv"
        try:
            os.link(paths[0], link)
        except OSError as e:
            self.skipTest(f"hard links unavailable: {e}")
        self.assert_rejected([paths[0], paths[1], link], "same file")

    def test_symbolic_link_rejected(self):
        paths = self.new_runs()
        link = self.dir / "sym.csv"
        try:
            os.symlink(paths[0], link)
        except (OSError, NotImplementedError) as e:
            self.skipTest(f"symbolic links unavailable: {e}")
        self.assert_rejected([paths[0], paths[1], link], "same file")

    def test_symbolic_link_to_distinct_run_accepted(self):
        paths = self.new_runs()
        link = self.dir / "sym.csv"
        try:
            os.symlink(paths[0], link)
        except (OSError, NotImplementedError) as e:
            self.skipTest(f"symbolic links unavailable: {e}")
        rows = self.run_aggregate([link, paths[1], paths[2]])
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(row["independence"] == "verified" for row in rows))

    def test_checksum_uint64_bounds_accepted(self):
        paths = self.new_runs()
        for p in paths:
            edit_run(p, set_all("alpha", range(1, 10), "checksum", str(2**64 - 1)))
        self.assertEqual(len(self.run_aggregate(paths)), 2)

    def test_fixture_case_count_matches_accepted(self):
        paths = self.new_runs({i: {"fixture_id": "runtime.jl:crc32c=0123abcd:cases=2"} for i in (1, 2, 3)})
        self.assertEqual(len(self.run_aggregate(paths)), 2)

    def test_fixture_case_count_mismatch_rejected(self):
        for count in (1, 3):
            paths = self.new_runs({i: {"fixture_id": f"runtime.jl:crc32c=0123abcd:cases={count}"}
                                   for i in (1, 2, 3)})
            self.assert_rejected(paths, f"declares cases={count} but the CSV has 2 distinct cases")

    def test_legacy_without_identity_ignores_case_count(self):
        paths = []
        for i in (1, 2, 3):
            p = self.dir / f"legacy{i}.csv"
            write_run(p)
            paths.append(p)
        rows = self.run_aggregate(paths)
        self.assertTrue(all(r["independence"] == "unverified-legacy" for r in rows))

    def test_checksum_differs_between_processes_with_same_iterations_rejected(self):
        paths = self.new_runs()
        edit_run(paths[1], set_all("alpha", range(1, 10), "checksum", "999"))
        self.assert_rejected(paths, "process 2")
        self.assert_rejected(paths, "'alpha' iterations 100")

    def test_checksum_may_differ_between_processes_with_different_iterations(self):
        paths = self.new_runs()
        edit_run(paths[1], set_all("alpha", range(1, 10), "checksum", "999"))
        edit_run(paths[1], set_all("alpha", range(1, 10), "iterations", "200"))
        rows = self.run_aggregate(paths)
        alpha = next(r for r in rows if r["case"] == "alpha")
        self.assertEqual([alpha[f"process{i}_iterations_checksum"] for i in (1, 2, 3)], ["100:7", "200:999", "100:7"])

    def test_output_that_is_an_input_is_rejected_and_input_kept(self):
        paths = self.new_runs()
        links = []
        hard, sym = self.dir / "hard.csv", self.dir / "sym.csv"
        for make, link in ((os.link, hard), (os.symlink, sym)):
            try:
                make(paths[0], link)
                links.append(link)
            except (OSError, NotImplementedError):
                pass
        before = [p.read_bytes() for p in paths]
        for destination in (paths[0], paths[2], self.dir / "." / paths[0].name, *links):
            with self.subTest(destination=str(destination)):
                with self.assertRaises(runtime_summary.RunSummaryError) as caught:
                    with contextlib.redirect_stdout(io.StringIO()):
                        runtime_summary.aggregate([str(p) for p in paths], str(destination))
                self.assertIn(str(destination), str(caught.exception))
                self.assertEqual([p.read_bytes() for p in paths], before)

    def test_renamed_copy_of_same_run_not_independent(self):
        paths = self.new_runs()
        copy = self.dir / "copy-of-run1.csv"
        shutil.copyfile(paths[0], copy)
        self.assert_rejected([paths[0], paths[1], copy], "run_uuid")

    def test_distinct_runs_with_identical_values_accepted(self):
        paths = self.new_runs()
        rows = self.run_aggregate(paths)
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertEqual(row["independence"], "verified")
            self.assertEqual(row["plain_process_min_ns"], row["plain_process_max_ns"])
            self.assertEqual([row[f"process{i}_run_uuid"] for i in range(1, 4)], UUIDS)

    def test_distinct_runs_with_different_values_accepted(self):
        paths = self.new_runs({2: {"scale": 1.1}, 3: {"scale": 0.9}})
        rows = self.run_aggregate(paths)
        self.assertTrue(all(r["independence"] == "verified" for r in rows))
        self.assertLess(float(rows[0]["plain_process_min_ns"]), float(rows[0]["plain_process_max_ns"]))

    def test_legacy_files_accepted_with_mark(self):
        paths = []
        for i in range(1, 4):
            p = self.dir / f"legacy{i}.csv"
            write_run(p, run_uuid=None)
            paths.append(p)
        rows = self.run_aggregate(paths)
        for row in rows:
            self.assertEqual(row["independence"], "unverified-legacy")
            self.assertEqual(row["process1_run_uuid"], "")

    def test_legacy_same_file_still_rejected(self):
        p = self.dir / "legacy.csv"
        write_run(p, run_uuid=None)
        self.assert_rejected([p, p, p], "same file")

    def test_mixed_legacy_and_identified_rejected(self):
        paths = self.new_runs()
        write_run(paths[2], run_uuid=None)
        self.assert_rejected(paths, "legacy")

    def test_different_julia_version_rejected(self):
        paths = self.new_runs({3: {"julia_version": "1.12.0"}})
        self.assert_rejected(paths, "julia_version")

    def test_different_fixture_rejected(self):
        paths = self.new_runs({2: {"fixture_id": "fixture-b"}})
        self.assert_rejected(paths, "fixture_id")

    def test_mixed_run_uuid_within_file_rejected(self):
        paths = self.new_runs()
        with paths[1].open(encoding="utf-8") as f:
            text = f.read()
        lines = text.splitlines()
        lines[-1] = lines[-1].replace(UUIDS[1], UUIDS[2])
        paths[1].write_text("\n".join(lines) + "\n", encoding="utf-8")
        self.assert_rejected(paths, "run_uuid")

    def test_malformed_run_uuid_rejected(self):
        paths = self.new_runs({1: {"run_uuid": "not-a-uuid"}})
        self.assert_rejected(paths, "run_uuid")

    def test_wrong_count_rejected_before_output(self):
        paths = self.new_runs()
        self.assert_rejected(paths[:2], "three")

    def malformed_runs(self, index, edit, state):
        paths = self.new_runs()
        for i, p in enumerate(paths):
            def change(rows, i=i):
                if state:
                    for r in rows:
                        r["state"] = f"state-{r['case']}"
                if i == index:
                    edit(rows)
            edit_run(p, change)
        return paths

    def test_valid_runs_with_state_accepted(self):
        rows = self.run_aggregate(self.malformed_runs(None, None, True))
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(r["process1_state_sha256"] for r in rows))

    def test_malformed_inputs_rejected_before_output(self):
        for name, index, edit, fragment, state in MALFORMED:
            with self.subTest(name):
                self.assert_rejected(self.malformed_runs(index, edit, state), fragment)

    def test_rejection_names_file_line_case_sample_variant_column(self):
        paths = self.malformed_runs(1, set_field("beta", 4, "aop", "bytes", "-7"), False)
        with self.assertRaises(runtime_summary.RunSummaryError) as ctx:
            self.run_aggregate(paths)
        line = 2 + 18 + 2 * 3  # header, alpha rows, beta samples 1-3; sample 4 starts with aop
        self.assertIn(f"{paths[1]}: line {line} case 'beta' sample '4' variant 'aop'", str(ctx.exception))
        self.assertIn("column 'bytes'", str(ctx.exception))
        paths = self.malformed_runs(0, add_row("alpha", 9, "aop", sample="10", variant="x"), False)
        with self.assertRaises(runtime_summary.RunSummaryError) as ctx:
            self.run_aggregate(paths)
        self.assertIn(f"{paths[0]}: line 20 case 'alpha' sample '10' variant 'x'", str(ctx.exception))

    def test_gctime_equal_to_seconds_accepted(self):
        def edit(rows):
            for r in rows:
                r["gctime"] = r["seconds"]
        rows = self.run_aggregate(self.malformed_runs(0, edit, False))
        self.assertEqual(len(rows), 2)

    def run_cli(self, paths, optimize):
        flags = ["-B"] + (["-O"] if optimize else [])
        return subprocess.run([sys.executable, *flags, str(SCRIPT), *map(str, paths), str(self.out)],
                              capture_output=True, text=True)

    def test_malformed_inputs_rejected_by_cli_also_under_optimize(self):
        for optimize in (False, True):
            for name, index, edit, fragment, state in MALFORMED:
                with self.subTest(name, optimize=optimize):
                    p = self.run_cli(self.malformed_runs(index, edit, state), optimize)
                    self.assertEqual(p.returncode, 1, p.stderr)
                    self.assertTrue(p.stderr.startswith("runtime_summary: "), p.stderr)
                    self.assertNotIn("Traceback", p.stderr)
                    self.assertIn(fragment, p.stderr)
                    self.assertEqual(p.stdout, "")
                    self.assertFalse(self.out.exists(), "no summary file may be written on rejection")

    def test_missing_column_rejected_before_output(self):
        paths = self.new_runs()
        lines = paths[1].read_text(encoding="utf-8").splitlines()
        cut = BASE.index("variant")
        lines = [",".join(c for j, c in enumerate(line.split(",")) if j != cut) for line in lines]
        paths[1].write_text("\n".join(lines) + "\n", encoding="utf-8")
        self.assert_rejected(paths, "missing measurement columns ['variant']")

    def golden_paths(self, label):
        if label == "legacy":
            paths = [self.dir / f"legacy{i}.csv" for i in range(1, 4)]
            for p in paths:
                write_run(p, run_uuid=None)
            return paths
        return self.new_runs({2: {"scale": 1.1}, 3: {"scale": 0.9}})

    def test_valid_output_unchanged(self):
        for label, (csv_digest, stdout_digest) in GOLDEN.items():
            with self.subTest(label):
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
                    runtime_summary.aggregate([str(p) for p in self.golden_paths(label)], str(self.out))
                self.assertEqual(hashlib.sha256(self.out.read_bytes()).hexdigest(), csv_digest)
                self.assertEqual(hashlib.sha256(stdout.getvalue().encode()).hexdigest(), stdout_digest)
                self.out.unlink()

    def test_valid_output_unchanged_by_cli_also_under_optimize(self):
        for optimize in (False, True):
            for label, (csv_digest, stdout_digest) in GOLDEN.items():
                with self.subTest(label, optimize=optimize):
                    p = self.run_cli(self.golden_paths(label), optimize)
                    self.assertEqual(p.returncode, 0, p.stderr)
                    self.assertEqual(hashlib.sha256(self.out.read_bytes()).hexdigest(), csv_digest)
                    stdout = p.stdout.replace("\r\n", "\n")
                    self.assertEqual(hashlib.sha256(stdout.encode()).hexdigest(), stdout_digest)
                    self.out.unlink()


if __name__ == "__main__":
    unittest.main(verbosity=2)
