import argparse
import contextlib
import csv
import io
import json
import os
import re
from pathlib import Path, PurePosixPath, PureWindowsPath
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from benchmark import prepare_sample_performance as prepare
from benchmark import run_sample_performance as runner
from benchmark import sample_environment as environment
from benchmark import sample_improvements as improvements
from benchmark import summarize_sample_performance as summary
from benchmark.runtime_summary import RunSummaryError


SOURCE_CELLS = ([("independent", probe) for probe in summary.INDEPENDENT_PROBES]
                + [(label, probe) for label in summary.MATRIX_LABELS for probe in summary.MATRIX_PROBES])


def source_rows(path, cells=SOURCE_CELLS):
    return [dict(path=path, matrix=matrix, probe=probe, trial=str(trial), status="PASS", iterations="2",
                 seconds="0.025", bytes="64", allocations="1", gctime="0", selected="1" if matrix != "independent" or probe == "select_inclusive" else "",
                 applied="1" if matrix != "independent" else "",
                 issues="0" if matrix != "independent" or probe == "select_inclusive" else "", error="")
            for matrix, probe in cells for trial in range(1, 8)]


def failure_row(path, matrix, probe):
    counts = matrix in summary.MATRIX_LABELS and probe in summary.MATRIX_PROBES
    return dict(path=path, matrix=matrix, probe=probe, trial="0", status="FAIL", iterations="0",
                seconds="0", bytes="0", allocations="0", gctime="0", selected="1" if counts else "",
                applied="1" if counts else "", issues="0" if counts else "", error="boom")


def write_source_csv(path, rows):
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


CENSUS_COLUMNS = ["path", "strict", "status", "selected"]


def census_rows(paths, selected=lambda path: "1"):
    """Every path with one PASS row per strictness, as the census of a complete run."""
    return [dict(path=p, strict=strict, status="PASS", selected=selected(p))
            for p in paths for strict in ("true", "false")]


def write_census(out, rows):
    """Write the contiguous 32-path slices used by the runner."""
    for n in range(3):
        with (out / f"census-{n + 1}.csv").open("w", encoding="utf-8", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=CENSUS_COLUMNS)
            writer.writeheader()
            writer.writerows(rows[n * 64:(n + 1) * 64] if n < 2 else rows[128:])


# Julia's case names and categories, and the variants in the order that Julia rotates.
CASE_CATEGORIES = {"csv_read": "library_boundary", "csv_write": "library_boundary", "df_group": "library_boundary",
                   "df_transform": "library_boundary", "optim_solve": "library_boundary",
                   "internal_csv": "extracted_helper", "internal_dataframes": "extracted_helper",
                   "internal_optim": "extracted_helper"}
VARIANT_ORDER = ("baseline", "manual", "noop", "woven")


def rotation_position(variant, trial):
    """1-based position of a variant in Julia's circshift(collect(1:4), (trial-1)%4)."""
    shift = (trial - 1) % 4
    rotated = list(range(1, 5))
    rotated = rotated[-shift:] + rotated[:-shift] if shift else rotated
    return rotated.index(VARIANT_ORDER.index(variant) + 1) + 1


def runtime_rows(iterations="4"):
    return [dict(case=case, category=category, variant=variant, trial=str(trial),
                 order=str(rotation_position(variant, trial)), iterations=iterations, seconds="0.01",
                 bytes="8", allocations="1", gctime="0", checksum="7",
                 counter=iterations if variant in ("manual", "woven") else "0")
            for case, category in CASE_CATEGORIES.items() for variant in VARIANT_ORDER for trial in range(1, 10)]


def write_runner_outputs(command):
    arguments = command[6:]
    mode = arguments[0]
    if mode == "measure":
        outputs = [(Path(arguments[2] + ".source.csv"), "source"),
                   (Path(arguments[2] + ".runtime.csv"), "runtime")]
    else:
        outputs = [(Path(arguments[1] if mode in ("check", "internal") else arguments[2]), mode)]
    for path, shape in outputs:
        if shape == "census":
            row = dict(path="sample.jl", strict="true", status="PASS", raw_nodes="1", expanded_nodes="1",
                       raw_macrocalls="0", expanded_macrocalls="0", selected="1", issues="0", error="")
        elif shape == "internal":
            row = dict(library="CSV", path="CSV.jl/src/tables.jl", start_line="1", end_line="2",
                       excerpt_sha256="abc", status="PASS", selected="1", applied="1", baseline_value="1",
                       woven_value="1", counter="1", bindings="Base.Broadcast", error="")
        elif shape == "source":
            row = source_rows("sample.jl")[0]
        else:
            row = dict(runtime_rows()[0], target_achieved="true")
        with path.open("w", encoding="utf-8", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=list(row))
            writer.writeheader()
            if shape != "check":
                writer.writerow(row)
    return [path for path, _ in outputs]


class SampleEnvironmentTests(unittest.TestCase):
    def test_platform_separators_and_current_home(self):
        for sep, out, home in (
            (":", PurePosixPath("/tmp/perf"), PurePosixPath("/home/test")),
            (";", PureWindowsPath("D:/perf"), PureWindowsPath("C:/Users/test")),
        ):
            with self.subTest(separator=sep), mock.patch.object(environment.os, "pathsep", sep), \
                    mock.patch.object(environment.Path, "home", return_value=home):
                env = environment.sample_environment(out)
                self.assertEqual(env["JULIA_DEPOT_PATH"].split(sep),
                                 [str(out / "depot"), str(home / ".julia")])
                self.assertEqual(env["JULIA_PKG_OFFLINE"], "true")
                self.assertEqual(env["JULIA_NUM_THREADS"], "1")

    def test_preparation_and_runner_launch_with_same_environment(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "output"
            out.mkdir()
            (root / "benchmark").mkdir()
            (root / "benchmark/sample_performance.jl").write_text("", encoding="utf-8")
            (root / "benchmark/sample_environment.py").write_text("", encoding="utf-8")
            (root / "Project.toml").write_text('uuid = "root"\n', encoding="utf-8")
            for name, (folder, version) in prepare.LIBRARIES.items():
                library = root / ".sample" / folder
                (library / "src").mkdir(parents=True)
                (library / "Project.toml").write_text(
                    f'uuid = "{name}"\nversion = "{version}"\n', encoding="utf-8")
                (library / "src/input.jl").write_text("identity(1)\n", encoding="utf-8")
            environments = []

            def prepare_run(*args, **kwargs):
                environments.append(kwargs["env"])
                return subprocess.CompletedProcess(args, 0, b"", b"")

            def launch(*args, **kwargs):
                environments.append(kwargs["env"])
                write_runner_outputs(args[0])
                return mock.Mock(pid=42, wait=mock.Mock(return_value=0))

            # The runner fingerprints its own source relative to ROOT.
            runner_path = root / "benchmark/run_sample_performance.py"
            runner_path.write_text("", encoding="utf-8")
            with mock.patch.object(prepare, "ROOT", root), \
                    mock.patch.object(prepare.subprocess, "run", side_effect=prepare_run), \
                    contextlib.redirect_stdout(io.StringIO()):
                prepare.prepare(out, False)
            (out / "environment/Manifest.toml").write_text("", encoding="utf-8")
            with mock.patch.object(runner, "ROOT", root), \
                    mock.patch.object(runner, "__file__", str(runner_path)), \
                    mock.patch.object(runner.subprocess, "Popen", side_effect=launch), \
                    mock.patch.object(sys, "argv", ["runner", str(out), "--stage", "check"]), \
                    contextlib.redirect_stdout(io.StringIO()):
                runner.main()
            self.assertEqual(len(environments), 3)
            self.assertEqual(environments[0], environments[1])
            self.assertEqual(environments[1], environments[2])
            self.assertEqual(environments[0]["JULIA_DEPOT_PATH"].split(os.pathsep),
                             [str(out / "depot"), str(Path.home() / ".julia")])


class SampleSummaryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)
        (self.out / "supplemental-inventory.json").write_text(
            json.dumps({"chosen": [{"path": "sample.jl"}]}), encoding="utf-8")

    def write_runs(self, change=None):
        for run in range(1, 4):
            rows = source_rows("sample.jl")
            if run == 1 and change:
                change(rows)
            write_source_csv(self.out / f"supplement-run-{run}.source.csv", rows)

    def summarize(self):
        with mock.patch.object(sys, "argv", ["summary", str(self.out), "--supplement"]), \
                contextlib.redirect_stdout(io.StringIO()):
            summary.main()

    def test_valid_data(self):
        self.write_runs()
        self.summarize()
        result = json.loads((self.out / "supplement-summary.json").read_text())
        self.assertEqual(result["source"][0]["processes"]["1"]["seconds"]["n"], 7)
        self.assertEqual(result["source"][0]["processes"]["1"]["seconds"]["median"], .0125)

    def test_bad_metrics_and_trial_ids_are_rejected(self):
        for column, value in (
            ("trial", "2"), ("trial", "8"), ("trial", "1.0"),
            ("iterations", "0"), ("iterations", "1.5"),
            ("seconds", "-0.025"), ("seconds", "0"), ("seconds", "nan"), ("seconds", "inf"),
            ("bytes", "-1"), ("bytes", "nan"), ("allocations", "-1"),
            ("gctime", "nan"), ("gctime", "-1"), ("gctime", "0.026"),
        ):
            with self.subTest(column=column, value=value):
                self.write_runs(lambda rows: rows[0].update({column: value}))
                with self.assertRaises(RunSummaryError):
                    self.summarize()
                self.assertFalse((self.out / "supplement-summary.json").exists())

    def test_missing_trial_is_rejected(self):
        self.write_runs(lambda rows: rows.pop())
        with self.assertRaisesRegex(RunSummaryError, "trial IDs"):
            self.summarize()

    def test_repetitions_above_the_cap_or_varying_within_a_run_are_rejected(self):
        def above_cap(rows):
            for row in rows[:7]:
                row["iterations"] = "65"

        for change, message in ((above_cap, "exceed the repetition cap 64"),
                                (lambda rows: rows[0].update(iterations="3"), "iterations vary between trials")):
            with self.subTest(message=message):
                self.write_runs(change)
                with self.assertRaisesRegex(RunSummaryError, message):
                    self.summarize()
                self.assertFalse((self.out / "supplement-summary.json").exists())

    def test_repetitions_at_the_cap_and_differing_between_runs_are_accepted(self):
        for run in range(1, 4):
            rows = source_rows("sample.jl")
            for row in rows:
                row["iterations"] = "64" if run == 1 else "2"
            write_source_csv(self.out / f"supplement-run-{run}.source.csv", rows)
        self.summarize()
        result = json.loads((self.out / "supplement-summary.json").read_text())
        self.assertEqual({r["at_repetition_cap_samples"] for r in result["source"]}, {7})

    def test_validation_survives_optimized_python(self):
        self.write_runs(lambda rows: rows[0].update(seconds="nan"))
        result = subprocess.run(
            [sys.executable, "-O", "-m", "benchmark.summarize_sample_performance", str(self.out), "--supplement"],
            capture_output=True, text=True, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("finite and positive", result.stderr)
        self.assertFalse((self.out / "supplement-summary.json").exists())


class SupplementCoverageTests(SampleSummaryTests):
    KEY = ["sample.jl", "match", "weave_inclusive"]

    def summarize_applied(self, applied):
        """Write three runs where applied(run, trial) sets the match/weave_inclusive selection count."""
        for run in range(1, 4):
            rows = source_rows("sample.jl")
            for row in rows:
                if [row["path"], row["matrix"], row["probe"]] == self.KEY:
                    row["applied"] = row["selected"] = str(applied(run, int(row["trial"])))
            write_source_csv(self.out / f"supplement-run-{run}.source.csv", rows)
        self.summarize()
        result = json.loads((self.out / "supplement-summary.json").read_text())
        record = next(r for r in result["source"] if r["key"] == self.KEY)
        return result, record

    def assert_coverage(self, result, covered, inconsistent):
        self.assertEqual(result["matching_weave_coverage"], {"sample.jl": covered})
        self.assertEqual(result["matching_weave_inconsistent"], ["sample.jl"] if inconsistent else [])

    def test_applied_in_every_run_is_covered(self):
        result, record = self.summarize_applied(lambda run, trial: 1)
        self.assert_coverage(result, True, False)
        self.assertTrue(record["diagnostics_consistent"])
        self.assertEqual(sorted(record["diagnostics"]), ["1", "2", "3"])

    def test_applied_in_one_run_is_inconsistent(self):
        result, record = self.summarize_applied(lambda run, trial: 1 if run == 1 else 0)
        self.assert_coverage(result, False, True)
        self.assertFalse(record["diagnostics_consistent"])
        self.assertEqual(record["diagnostics"]["1"], [{"selected": "1", "applied": "1", "issues": "0"}])
        self.assertEqual(record["diagnostics"]["3"], [{"selected": "0", "applied": "0", "issues": "0"}])

    def test_applied_in_no_run_is_consistently_uncovered(self):
        result, record = self.summarize_applied(lambda run, trial: 0)
        self.assert_coverage(result, False, False)
        self.assertTrue(record["diagnostics_consistent"])

    def test_trial_disagreement_is_inconsistent(self):
        result, record = self.summarize_applied(lambda run, trial: 2 if trial == 1 else 1)
        self.assert_coverage(result, False, True)
        self.assertEqual(len(record["diagnostics"]["2"]), 2)


class PrimaryCoverageTests(unittest.TestCase):
    """supplement() counts a library as covered only through one fixed primary file."""

    LIBS = ("CSV.jl", "DataFrames.jl", "Optim.jl")

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)
        self.primary = {lib: [f".sample/{lib}/src/{n}.jl" for n in "ab"] for lib in self.LIBS}
        self.extra = {lib: f".sample/{lib}/src/c.jl" for lib in self.LIBS}
        files = [dict(path=p, bytes=i, timing_selected=True) for ps in self.primary.values() for i, p in enumerate(ps)]
        files += [dict(path=p, bytes=9, timing_selected=False) for p in self.extra.values()]
        files += [dict(path=f".sample/CSV.jl/src/filler-{i:02}.jl", bytes=99, timing_selected=False)
                  for i in range(87)]
        (self.out / "inventory.json").write_text(json.dumps({"files": files}), encoding="utf-8")
        self.paths = [f["path"] for f in files]
        write_census(self.out, census_rows(self.paths, lambda p: "1" if p in self.extra.values() else "0"))

    def supplement(self, applied, failing=()):
        """applied(path, run, trial) gives the match/weave_inclusive count; failing lists (path, run) with FAIL rows."""
        self.write_runs(applied, failing)
        return self.run_supplement()

    def run_supplement(self):
        with contextlib.redirect_stdout(io.StringIO()):
            prepare.supplement(self.out)
        report = json.loads((self.out / "supplemental-inventory.json").read_text())
        return report["primary_matching_coverage"], [r["path"] for r in report["chosen"]]

    def write_runs(self, applied, failing=()):
        for run in range(1, 4):
            rows = []
            for lib in self.LIBS:
                for path in self.primary[lib]:
                    mine = source_rows(path)
                    for row in mine:
                        if (row["matrix"], row["probe"]) == ("match", "weave_inclusive"):
                            row["applied"] = row["selected"] = str(applied(path, run, int(row["trial"])))
                    if (path, run) in failing:
                        mine = [r for r in mine if (r["matrix"], r["probe"]) != ("match", "weave_inclusive")]
                        mine += [failure_row(path, "match", "weave_inclusive"), failure_row(path, "match", "diagnostics")]
                    rows += mine
            write_source_csv(self.out / f"run-{run}.source.csv", rows)

    def test_different_files_succeeding_in_different_runs_do_not_count(self):
        a, b = self.primary["CSV.jl"]
        coverage, chosen = self.supplement(
            lambda p, run, trial: 1 if p not in (a, b) or (p == a) == (run != 2) else 0)
        self.assertFalse(coverage["CSV.jl"])
        self.assertTrue(coverage["DataFrames.jl"] and coverage["Optim.jl"])
        self.assertEqual(chosen, [self.extra["CSV.jl"]])

    def test_one_file_applied_in_every_run_and_trial_counts(self):
        coverage, chosen = self.supplement(lambda p, run, trial: 1 if p.endswith("/a.jl") else 0)
        self.assertEqual(set(coverage.values()), {True})
        self.assertEqual(chosen, [])

    def test_single_run_trial_disagreement_does_not_count(self):
        a = self.primary["Optim.jl"][0]
        coverage, chosen = self.supplement(
            lambda p, run, trial: 0 if p == a and (run, trial) == (2, 4) else 1 if p.endswith("/a.jl") else 0)
        self.assertEqual(coverage, {"CSV.jl": True, "DataFrames.jl": True, "Optim.jl": False})
        self.assertEqual(chosen, [self.extra["Optim.jl"]])

    def test_zero_everywhere_and_fail_rows_do_not_count(self):
        a = self.primary["DataFrames.jl"][0]
        coverage, chosen = self.supplement(lambda p, run, trial: 0 if p.startswith(".sample/CSV.jl") else 1,
                                           failing={(a, 3)})
        self.assertEqual(coverage, {"CSV.jl": False, "DataFrames.jl": True, "Optim.jl": True})
        self.assertEqual(chosen, [self.extra["CSV.jl"]])
        coverage, _ = self.supplement(lambda p, run, trial: 1, failing={(self.primary["CSV.jl"][0], 1),
                                                                      (self.primary["CSV.jl"][1], 2)})
        self.assertFalse(coverage["CSV.jl"])

    def test_failed_primary_rows_are_kept_in_the_source_data(self):
        a = self.primary["CSV.jl"][0]
        self.supplement(lambda p, run, trial: 1, failing={(a, 1)})
        with (self.out / "run-1.source.csv").open(encoding="utf-8", newline="") as handle:
            statuses = {r["status"] for r in csv.DictReader(handle) if r["path"] == a}
        self.assertEqual(statuses, {"PASS", "FAIL"})

    def census(self):
        return census_rows(self.paths, lambda p: "1" if p in self.extra.values() else "0")

    def assert_census_rejected(self, message):
        self.write_runs(lambda p, run, trial: 1)
        with self.assertRaisesRegex(RunSummaryError, message):
            self.run_supplement()
        self.assertEqual(sorted(p.name for p in self.out.glob("supplemental*")), [])

    def test_incomplete_or_damaged_census_is_rejected_before_saving(self):
        def duplicate(rows):
            rows[1]["strict"] = "true"

        def unknown(rows):
            rows[0]["path"] = ".sample/CSV.jl/src/unknown.jl"

        for change, message in (
                (lambda rows: rows.pop(), "expected 192 rows, got 191"),
                (lambda rows: rows.append(dict(rows[-1])), "expected 192 rows, got 193"),
                (duplicate, "duplicate row for strict=true"),
                (unknown, "paths differ from inventory partition"),
                (lambda rows: rows[0].update(status="SKIP"), "column 'status'"),
                (lambda rows: rows[0].update(strict="tru"), "column 'strict'"),
                (lambda rows: rows[0].update(selected="many"), "column 'selected'"),
                (lambda rows: rows[0].update(status="FAIL", selected="many"), "column 'selected'")):
            with self.subTest(message=message):
                rows = self.census()
                change(rows)
                write_census(self.out, rows)
                self.assert_census_rejected(message)

    def test_missing_or_extra_census_file_is_rejected_before_saving(self):
        for n in (1, 2, 3):
            with self.subTest(missing=n):
                write_census(self.out, self.census())
                (self.out / f"census-{n}.csv").unlink()
                self.assert_census_rejected(f"missing files \\['census-{n}.csv'\\]")
        write_census(self.out, self.census())
        (self.out / "census-4.csv").write_text("path,strict,status,selected\n", encoding="utf-8")
        self.assert_census_rejected("unexpected files")

    def test_valid_failures_are_accepted_and_not_eligible(self):
        rows = self.census()
        for row in rows:
            if row["path"] == self.extra["CSV.jl"]:
                row.update(status="FAIL", selected="")
        write_census(self.out, rows)
        coverage, chosen = self.supplement(lambda p, run, trial: 0 if p.startswith(".sample/CSV.jl") else 1)
        self.assertFalse(coverage["CSV.jl"])
        self.assertEqual(chosen, [])


class SampleCellCoverageTests(SampleSummaryTests):
    def test_omitted_probe_or_matrix_is_rejected(self):
        for omitted in (("no_match", "preview_inclusive"), ("independent", "select_inclusive"),
                        ("match4", "weave_inclusive")):
            cells = [c for c in SOURCE_CELLS if c != omitted]
            with self.subTest(omitted=omitted):
                for run in range(1, 4):
                    write_source_csv(self.out / f"supplement-run-{run}.source.csv",
                                     source_rows("sample.jl", cells))
                with self.assertRaisesRegex(RunSummaryError, "missing measurement cells"):
                    self.summarize()
                self.assertFalse((self.out / "supplement-summary.json").exists())

    def test_whole_matrix_missing_is_rejected(self):
        cells = [c for c in SOURCE_CELLS if c[0] != "match"]
        for run in range(1, 4):
            write_source_csv(self.out / f"supplement-run-{run}.source.csv", source_rows("sample.jl", cells))
        with self.assertRaisesRegex(RunSummaryError, "missing measurement cells"):
            self.summarize()

    def test_explicit_failures_are_counted_not_missing(self):
        cells = [c for c in SOURCE_CELLS if c[0] not in ("match4", "no_match") and c[1] != "select_inclusive"]
        for run in range(1, 4):
            rows = source_rows("sample.jl", cells) + [
                failure_row("sample.jl", "independent", "select_inclusive"),
                failure_row("sample.jl", "match4", "diagnostics"),
                failure_row("sample.jl", "no_match", "weave_inclusive"),
                failure_row("sample.jl", "no_match", "preview_inclusive")]
            write_source_csv(self.out / f"supplement-run-{run}.source.csv", rows)
        self.summarize()
        result = json.loads((self.out / "supplement-summary.json").read_text())
        self.assertEqual(len(result["failures"]), 12)
        self.assertEqual(len(result["source"]), 6)

    def test_unknown_duplicate_and_conflicting_rows_are_rejected(self):
        extra = [
            (lambda rows: rows[0].update(probe="surprise"), "unknown measurement cell"),
            (lambda rows: rows.append(failure_row("sample.jl", "empty", "surprise")), "unknown failure cell"),
            (lambda rows: rows.extend([failure_row("sample.jl", "x", "diagnostics")]), "unknown failure cell"),
            (lambda rows: rows.extend([failure_row("sample.jl", "empty", "diagnostics")] * 2), "duplicate failure"),
            (lambda rows: rows.append(failure_row("sample.jl", "empty", "weave_inclusive")), "both measured and failed"),
            (lambda rows: rows.append(failure_row("sample.jl", "empty", "diagnostics")), "both measured and failed"),
            (lambda rows: rows[0].update(status="SKIP"), "unknown status"),
            (lambda rows: rows.extend(source_rows("other.jl")), "paths differ"),
        ]
        for change, message in extra:
            with self.subTest(message=message):
                self.write_runs(change)
                with self.assertRaisesRegex(RunSummaryError, message):
                    self.summarize()
                self.assertFalse((self.out / "supplement-summary.json").exists())


class MainSummaryTests(unittest.TestCase):
    PATHS = [f".sample/lib/src/{i:02}.jl" for i in range(96)]

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)

    def write(self, name, rows):
        write_source_csv(self.out / name, rows)

    def populate(self, runtime_change=None, census_change=None, runs=(1,)):
        """Write complete inputs; runtime_change edits the runtime rows of the given runs (default: run 1)."""
        files = [dict(path=p, timing_selected=i < 6) for i, p in enumerate(self.PATHS)]
        (self.out / "inventory.json").write_text(json.dumps({"files": files}), encoding="utf-8")
        census = census_rows(self.PATHS)
        if census_change:
            census_change(census)
        write_census(self.out, census)
        for run in range(1, 4):
            runtime = runtime_rows()
            if run in runs and runtime_change:
                runtime_change(runtime)
            self.write(f"run-{run}.runtime.csv", runtime)
            self.write(f"run-{run}.source.csv", [r for p in self.PATHS[:6] for r in source_rows(p)])

    def summarize(self, optimized=False):
        return subprocess.run(
            [sys.executable, *(["-O"] if optimized else []), "-m", "benchmark.summarize_sample_performance",
             str(self.out)], capture_output=True, text=True, check=False)

    def test_complete_input_is_summarized_in_both_modes(self):
        self.populate()
        for optimized in (False, True):
            with self.subTest(optimized=optimized):
                (self.out / "summary.json").unlink(missing_ok=True)
                result = self.summarize(optimized)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("runtime_groups= 32 source_groups= 66", result.stdout)

    def test_semantic_mismatch_is_rejected_in_both_modes(self):
        def woven_checksum(rows):
            next(r for r in rows if r["variant"] == "woven")["checksum"] = "999"

        def woven_iterations(rows):
            # A whole case of one run with another, constant repetition count, so that only the pairing differs.
            for r in rows:
                if r["case"] == "csv_read" and r["variant"] == "woven":
                    r["iterations"] = r["counter"] = "5"

        def counter(rows):
            next(r for r in rows if r["variant"] == "woven")["counter"] = "3"

        for change, message in ((woven_checksum, "checksum differs"), (woven_iterations, "iterations differ"),
                                (counter, "counter differs")):
            self.populate(runtime_change=change)
            self.assert_rejected(message)

    def test_checksum_must_be_a_uint64_decimal(self):
        def common(value):
            def change(rows):
                for r in rows:
                    r["checksum"] = value
            return change

        for value in ("", "not-a-number", "-1", "18446744073709551616"):
            self.populate(runtime_change=common(value), runs=(1, 2, 3))
            (self.out / "summary.json").unlink(missing_ok=True)
            self.assert_rejected("column 'checksum' must be a UInt64 decimal integer")
            self.assert_rejected(f"got {value!r}")
            self.assert_rejected("run 1 case")
            self.assertFalse((self.out / "summary.json").exists())

    def test_checksum_boundary_values_are_accepted(self):
        for value in ("0", "18446744073709551615"):
            self.populate(runtime_change=lambda rows, v=value: [r.update(checksum=v) for r in rows],
                          runs=(1, 2, 3))
            result = self.summarize()
            self.assertEqual(result.returncode, 0, result.stderr)

    def assert_rejected(self, message):
        for optimized in (False, True):
            with self.subTest(message=message, optimized=optimized):
                result = self.summarize(optimized)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertNotIn("PASS", result.stdout)
                self.assertFalse((self.out / "summary.json").exists())

    def test_census_and_group_count_defects_are_rejected_in_both_modes(self):
        self.populate(census_change=lambda rows: rows.pop())
        self.assert_rejected("expected 192 rows")
        self.populate(runtime_change=lambda rows: [rows.pop() for _ in range(9)])
        self.assert_rejected("cases differ from the expected set")

    def test_damaged_census_is_rejected_in_both_modes(self):
        def duplicate(rows):
            rows[1]["strict"] = "true"

        def unknown(rows):
            rows[0]["path"] = ".sample/lib/src/unknown.jl"

        for change, message in (
                (lambda rows: rows[0].update(status="SKIP"), "column 'status'"),
                (lambda rows: rows[0].update(strict="tru"), "column 'strict'"),
                (lambda rows: rows[0].update(selected=""), "column 'selected'"),
                (lambda rows: rows[0].update(selected="1.5"), "column 'selected'"),
                (lambda rows: rows[0].update(selected='-1'), "column 'selected'"),
                (lambda rows: rows[0].update(selected='+1'), "column 'selected'"),
                (lambda rows: rows[0].update(selected=' 1'), "column 'selected'"),
                (lambda rows: rows[0].update(selected='1_0'), "column 'selected'"),
                (lambda rows: rows[0].update(status="FAIL", selected="-1"), "column 'selected'"),
                (duplicate, "duplicate row for strict=true"),
                (unknown, "paths differ from inventory partition")):
            self.populate(census_change=change)
            self.assert_rejected(message)

    def test_missing_or_extra_census_file_is_rejected_in_both_modes(self):
        for n in (1, 2, 3):
            self.populate()
            (self.out / f"census-{n}.csv").unlink()
            self.assert_rejected("missing files")
        self.populate()
        (self.out / "census-4.csv").write_text("path,strict,status,selected\n", encoding="utf-8")
        self.assert_rejected("unexpected files")

    def test_julia_written_selected_values_are_accepted(self):
        def values(rows):
            rows[0]["selected"] = "0"
            rows[1]["selected"] = "1234567890"

        self.populate(census_change=values)
        result = self.summarize()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_failed_census_rows_are_valid_and_counted(self):
        def failing(rows):
            for row in rows[:5]:
                row.update(status="FAIL", selected="")

        self.populate(census_change=failing)
        result = self.summarize()
        self.assertEqual(result.returncode, 0, result.stderr)
        totals = json.loads((self.out / "summary.json").read_text())["census_totals"]
        self.assertEqual(totals, {"true": {"pass": 93, "fail": 3}, "false": {"pass": 94, "fail": 2}})

    def test_counters_must_follow_the_variant_in_both_categories(self):
        for case in ("csv_read", "internal_csv"):
            for variant, value in (("baseline", "1"), ("noop", "4"), ("manual", "0"), ("manual", ""),
                                   ("woven", "x"), ("woven", "3")):
                def change(rows):
                    next(r for r in rows if r["case"] == case and r["variant"] == variant)["counter"] = value

                with self.subTest(case=case, variant=variant, value=value):
                    self.populate(runtime_change=change)
                    self.assert_rejected(f"case {case!r} variant {variant!r}")

    def test_order_must_follow_the_rotation(self):
        def drop_column(rows):
            for r in rows:
                del r["order"]

        def swap(rows):
            a, b = [r for r in rows if r["case"] == "df_group" and r["trial"] == "2"][:2]
            a["order"], b["order"] = b["order"], a["order"]

        def duplicate(rows):
            [r for r in rows if r["case"] == "df_group" and r["trial"] == "1" and r["variant"] == "noop"][0]["order"] = "1"

        def trial_one_everywhere(rows):
            for r in rows:
                r["order"] = str(VARIANT_ORDER.index(r["variant"]) + 1)

        for change, message in (
                (drop_column, "column 'order' is not a valid int"),
                (lambda rows: rows[0].update(order=""), "column 'order' is not a valid int"),
                (lambda rows: rows[0].update(order="x"), "column 'order' is not a valid int"),
                (lambda rows: rows[0].update(order="0"), "differs from the rotation position"),
                (lambda rows: rows[0].update(order="5"), "differs from the rotation position"),
                (swap, "differs from the rotation position"),
                (duplicate, "differs from the rotation position"),
                (trial_one_everywhere, "differs from the rotation position")):
            self.populate(runtime_change=change)
            self.assert_rejected(message)

    def test_rotation_matches_julia_circshift(self):
        # circshift([1,2,3,4], 1) == [4,1,2,3]: in trial 2 the woven variant runs first, baseline second.
        self.assertEqual([rotation_position(v, 2) for v in VARIANT_ORDER], [2, 3, 4, 1])
        self.assertEqual([rotation_position(v, 5) for v in VARIANT_ORDER], [1, 2, 3, 4])
        self.assertEqual([rotation_position(v, 4) for v in VARIANT_ORDER], [4, 1, 2, 3])

    def test_unknown_or_mismatched_case_names_are_rejected_even_with_32_groups(self):
        def rename(rows):
            for r in rows:
                if r["case"] == "csv_read":
                    r.update(case="unexpected_case", category="unexpected_category")

        def wrong_category(rows):
            for r in rows:
                if r["case"] == "csv_read":
                    r["category"] = "extracted_helper"

        for change, message in ((rename, "unknown case or category"), (wrong_category, "unknown case or category")):
            self.populate(runtime_change=change, runs=(1, 2, 3))
            self.assert_rejected(message)

    def test_repetitions_above_the_cap_or_varying_within_a_run_are_rejected(self):
        def above_cap(rows):
            for r in rows:
                if r["case"] == "csv_read":
                    r["iterations"] = "65537"
                    r["counter"] = "65537" if r["variant"] in ("manual", "woven") else "0"

        def vary(rows):
            for r in rows:
                if r["case"] == "csv_read" and r["trial"] == "2":
                    r["iterations"] = "8"
                    r["counter"] = "8" if r["variant"] in ("manual", "woven") else "0"

        for change, message in ((above_cap, "exceed the repetition cap 65536"), (vary, "iterations vary between trials")):
            self.populate(runtime_change=change, runs=(1, 2, 3))
            self.assert_rejected(message)

    def test_repetitions_at_the_cap_and_differing_between_runs_are_accepted(self):
        def at_cap(rows):
            for r in rows:
                if r["case"] == "csv_read":
                    r["iterations"] = "65536"
                    r["counter"] = "65536" if r["variant"] in ("manual", "woven") else "0"

        self.populate(runtime_change=at_cap)
        result = self.summarize()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_source_cell_is_rejected(self):
        self.populate()
        cells = [c for c in SOURCE_CELLS if c != ("no_match", "preview_inclusive")]
        for run in range(1, 4):
            self.write(f"run-{run}.source.csv", [r for p in self.PATHS[:6] for r in source_rows(p, cells)])
        result = self.summarize()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing measurement cells", result.stderr)
        self.assertFalse((self.out / "summary.json").exists())

    def test_census_count_error_is_explicit(self):
        self.populate(census_change=lambda rows: rows.pop())
        result = self.summarize(optimized=True)
        self.assertIn("expected 192 rows", result.stderr)


class ProjectTomlTests(unittest.TestCase):
    NAMES = ("checkout with spaces", 'checkout"quote', "back\\slash", "uni\u00e9\u65e5", "line\nbreak", "tab\tbell\x07del\x7f")

    def roots(self, name):
        return {"AspectWeaver": PurePosixPath("/tmp") / name, "CSV": PurePosixPath("/tmp/plain")}

    def test_paths_round_trip_through_toml(self):
        projects = {"AspectWeaver": {"uuid": "11111111-1111-4111-8111-111111111111"},
                    "CSV": {"uuid": "22222222-2222-4222-8222-222222222222"}}
        for name in self.NAMES:
            with self.subTest(name=name):
                roots = self.roots(name)
                loaded = prepare.tomllib.loads(prepare.environment_project(projects, roots, "Project.toml").decode())
                self.assertEqual(loaded["sources"]["AspectWeaver"]["path"], roots["AspectWeaver"].as_posix())
                self.assertEqual(loaded["sources"]["CSV"]["path"], "/tmp/plain")
                self.assertEqual(loaded["deps"]["CSV"], projects["CSV"]["uuid"])

    def test_unreadable_result_is_an_error_naming_file_and_path(self):
        projects = {"AspectWeaver": {"uuid": "11111111-1111-4111-8111-111111111111"}}
        with mock.patch.object(prepare, "toml_string", side_effect=lambda v: '"%s"' % v):
            with self.assertRaises(RuntimeError) as caught:
                prepare.environment_project(projects, {"AspectWeaver": PurePosixPath('/tmp/a"b')}, "dest/Project.toml")
        self.assertIn("dest/Project.toml", str(caught.exception))
        self.assertIn('/tmp/a"b', str(caught.exception))


class PrepareValidationTests(unittest.TestCase):
    """prepare() refuses unexpected library versions and empty sources before it saves anything."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "root"
        self.out = Path(self.temp.name) / "output"
        self.out.mkdir()
        (self.root).mkdir()
        (self.root / "Project.toml").write_text('uuid = "root"\n', encoding="utf-8")
        for name, (folder, version) in prepare.LIBRARIES.items():
            self.write_library(name, version)

    def write_library(self, name, version, source=True):
        folder = prepare.LIBRARIES[name][0]
        library = self.root / ".sample" / folder
        (library / "src").mkdir(parents=True, exist_ok=True)
        (library / "Project.toml").write_text(f'uuid = "{name}"\nversion = "{version}"\n', encoding="utf-8")
        if source:
            (library / "src/input.jl").write_text("identity(1)\n", encoding="utf-8")

    def prepare(self):
        with mock.patch.object(prepare, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
            prepare.prepare(self.out, True)

    def test_other_library_version_is_rejected_before_saving(self):
        for name, (_, expected) in prepare.LIBRARIES.items():
            with self.subTest(library=name):
                self.write_library(name, "9.9.9")
                with self.assertRaises(RuntimeError) as caught:
                    self.prepare()
                self.assertIn(name, str(caught.exception))
                self.assertIn(expected, str(caught.exception))
                self.assertIn("9.9.9", str(caught.exception))
                self.assertEqual(list(self.out.iterdir()), [])
                self.write_library(name, expected)

    def test_missing_library_version_is_rejected(self):
        (self.root / ".sample/CSV.jl/Project.toml").write_text('uuid = "CSV"\n', encoding="utf-8")
        with self.assertRaisesRegex(RuntimeError, "CSV: expected library version 1.3.0, found None"):
            self.prepare()
        self.assertEqual(list(self.out.iterdir()), [])

    def test_library_without_sources_is_rejected_before_saving(self):
        (self.root / ".sample/Optim.jl/src/input.jl").unlink()
        with self.assertRaisesRegex(RuntimeError, "Optim: no .jl source files"):
            self.prepare()
        self.assertEqual(list(self.out.iterdir()), [])

    def test_fixed_versions_are_prepared(self):
        self.prepare()
        self.assertTrue((self.out / "inventory.json").is_file())
        self.assertEqual(len(json.loads((self.out / "inventory.json").read_text())["files"]), 3)


class RunnerFingerprintTests(unittest.TestCase):
    """The runner hashes inputs by repository-relative or output-relative key, wherever the output lives."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="root with space ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.restore_root()

    def restore_root(self):
        (self.root / "src/New.jl").unlink(missing_ok=True)
        (self.root / "benchmark").mkdir(exist_ok=True)
        for name in ("sample_performance.jl", "sample_environment.py", "run_sample_performance.py"):
            (self.root / "benchmark" / name).write_text(name, encoding="utf-8")
        (self.root / "Project.toml").write_text('name = "root"\n', encoding="utf-8")
        (self.root / "src").mkdir(exist_ok=True)
        (self.root / "src/AspectWeaver.jl").write_text("module AspectWeaver end\n", encoding="utf-8")
        for name in ("CSV.jl", "DataFrames.jl", "Optim.jl"):
            (self.root / ".sample" / name / "src").mkdir(parents=True, exist_ok=True)
            (self.root / ".sample" / name / "src/input.jl").write_text("identity(1)\n", encoding="utf-8")
        (self.root / "sample.jl").write_bytes(b"1 + 1\n")

    def make_output(self, directory):
        out = Path(directory)
        (out / "environment").mkdir(parents=True)
        digest = runner.hashlib.sha256(b"1 + 1\n").hexdigest()
        item = {"path": "sample.jl", "sha256": digest, "timing_selected": True}
        (out / "inventory.json").write_text(json.dumps({"files": [item]}), encoding="utf-8")
        (out / "environment/Project.toml").write_text("", encoding="utf-8")
        (out / "environment/Manifest.toml").write_text("", encoding="utf-8")
        (out / "supplemental-inventory.json").write_text(json.dumps({
            "chosen": [item], "primary_inventory_sha256": runner.sha256(out / "inventory.json")}), encoding="utf-8")
        (out / "supplemental.txt").write_text("sample.jl\n", encoding="utf-8")
        return out

    def run_stage(self, out, stage, on_launch=None, argument=None, attempt=1, output_change=None, status=0):
        launches = []

        def launch(*args, **kwargs):
            launches.append(args)
            outputs = write_runner_outputs(args[0])
            if output_change:
                output_change(outputs, len(launches))
            if on_launch:
                on_launch(len(launches))
            return mock.Mock(pid=42, wait=mock.Mock(return_value=status))

        with mock.patch.object(runner, "ROOT", self.root), \
                mock.patch.object(runner, "__file__", str(self.root / "benchmark/run_sample_performance.py")), \
                mock.patch.object(runner.subprocess, "Popen", side_effect=launch), \
                mock.patch.object(sys, "argv", ["runner", argument or str(out), "--stage", stage, "--attempt", str(attempt)]), \
                contextlib.redirect_stdout(io.StringIO()):
            try:
                runner.main()
                code = 0
            except SystemExit as exc:
                code = exc.code
        return code, len(launches)

    def test_output_inside_and_outside_checkout(self):
        for stage, expected in (("internal", 1), ("supplement", 3), ("measure", 3)):
            for inside in (True, False):
                with self.subTest(stage=stage, inside=inside), tempfile.TemporaryDirectory(
                        prefix="out with space ", dir=self.root if inside else None) as directory:
                    out = self.make_output(directory)
                    self.assertEqual(self.run_stage(out, stage), (0, expected))
                    final = json.loads((out / f"{stage}-fingerprint.json").read_text())
                    self.assertIn("output/inventory.json", final)
                    self.assertIn("src/AspectWeaver.jl", final)
                    self.assertEqual(final, json.loads((out / f"{stage}-attempt1-input.json").read_text()))

    def test_relative_output_path(self):
        with tempfile.TemporaryDirectory(prefix="out with space ") as directory:
            out = self.make_output(directory)
            previous = Path.cwd()
            os.chdir(out.parent)
            try:
                self.assertEqual(self.run_stage(out, "internal", argument=out.name), (0, 1))
            finally:
                os.chdir(previous)

    def test_changes_during_run_are_detected(self):
        def edit_source():
            (self.root / "src/AspectWeaver.jl").write_text("module Changed end\n", encoding="utf-8")

        def edit_project():
            (self.root / "Project.toml").write_text('name = "changed"\n', encoding="utf-8")

        def add_source():
            (self.root / "src/New.jl").write_text("x = 1\n", encoding="utf-8")

        def remove_source():
            (self.root / "src/AspectWeaver.jl").unlink()

        def edit_sample():
            (self.root / ".sample/CSV.jl/src/input.jl").write_text("identity(2)\n", encoding="utf-8")

        for change in (edit_source, edit_project, add_source, remove_source, edit_sample):
            with self.subTest(change=change.__name__), tempfile.TemporaryDirectory(dir=self.root) as directory:
                out = self.make_output(directory)
                code, launched = self.run_stage(out, "measure", lambda n: change() if n == 2 else None)
                self.assertIn("input drift", str(code))
                self.assertEqual(launched, 2)
                self.assertTrue((out / "measure-attempt1-drift.json").is_file())
                self.restore_root()

    def test_registered_source_change_keeps_drift_evidence(self):
        with tempfile.TemporaryDirectory(dir=self.root) as directory:
            out = self.make_output(directory)
            source = self.root / ".sample/CSV.jl/src/input.jl"
            item = {"path": ".sample/CSV.jl/src/input.jl", "timing_selected": False,
                    "sha256": runner.hashlib.sha256(source.read_bytes()).hexdigest()}
            inventory = json.loads((out / "inventory.json").read_text())
            inventory["files"].append(item)
            (out / "inventory.json").write_text(json.dumps(inventory), encoding="utf-8")
            code, launched = self.run_stage(
                out, "measure", lambda n: source.write_text("identity(2)" + chr(10), encoding="utf-8") if n == 2 else None)
            self.assertIn("input drift", str(code))
            self.assertEqual(launched, 2)
            self.assertTrue((out / "measure-attempt1-drift.json").is_file())
            self.assertTrue((out / "measure-fingerprint.json").is_file())
            self.restore_root()

    def test_transient_drift_cannot_succeed(self):
        real = runner.fingerprint
        for stage, expected_launches in (("measure", 1), ("census", 1), ("supplement", 1)):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory(dir=self.root) as directory:
                out = self.make_output(directory)
                calls = []

                def transient(path, name):
                    snapshot = real(path, name)
                    calls.append(1)
                    if len(calls) == 2:  # only the check after the first process sees a change
                        snapshot["src/AspectWeaver.jl"] = "transient"
                    return snapshot

                with mock.patch.object(runner, "fingerprint", side_effect=transient):
                    code, launched = self.run_stage(out, stage)
                self.assertIn("input drift", str(code))
                self.assertEqual(launched, expected_launches)
                report = json.loads((out / f"{stage}-attempt1-drift.json").read_text())
                self.assertEqual(report["intermediate"]["changed"], ["src/AspectWeaver.jl"])

    def test_transient_drift_keeps_failure_reason(self):
        real = runner.fingerprint
        with tempfile.TemporaryDirectory(dir=self.root) as directory:
            out = self.make_output(directory)
            calls = []

            def transient(path, name):
                snapshot = real(path, name)
                calls.append(1)
                if len(calls) == 2:
                    snapshot["src/AspectWeaver.jl"] = "transient"
                return snapshot

            def failing(*args, **kwargs):
                return mock.Mock(pid=42, wait=mock.Mock(return_value=3))

            with mock.patch.object(runner, "fingerprint", side_effect=transient), \
                    mock.patch.object(runner.subprocess, "Popen", side_effect=failing), \
                    mock.patch.object(runner, "ROOT", self.root), \
                    mock.patch.object(runner, "__file__", str(self.root / "benchmark/run_sample_performance.py")), \
                    mock.patch.object(sys, "argv", ["runner", str(out), "--stage", "measure"]), \
                    contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as caught:
                    runner.main()
            self.assertIn("input drift", str(caught.exception))
            self.assertIn("run-1", str(caught.exception))
            self.assertEqual(json.loads((out / "measure-attempt1-drift.json").read_text())["failed"], ["run-1"])

    def test_stable_inputs_run_every_process(self):
        for stage, expected in (("census", 3), ("measure", 3), ("supplement", 3)):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory(dir=self.root) as directory:
                self.assertEqual(self.run_stage(self.make_output(directory), stage), (0, expected))

    def test_supplement_binding_rejects_before_launch_or_retiring_outputs(self):
        for case in ("missing", "extra", "reorder", "normalized", "separator", "stale", "missing-digest"):
            with self.subTest(case=case), tempfile.TemporaryDirectory(dir=self.root) as directory:
                out = self.make_output(directory)
                manifest = out / "supplemental-inventory.json"
                supplement = json.loads(manifest.read_text())
                (self.root / "second.jl").write_bytes(b"2 + 2\n")
                supplement["chosen"].append({"path": "second.jl", "sha256": runner.sha256(self.root / "second.jl")})
                paths = [item["path"] for item in supplement["chosen"]]
                if case == "missing":
                    paths.pop()
                elif case == "extra":
                    paths.append("extra.jl")
                elif case == "reorder":
                    paths.reverse()
                elif case == "normalized":
                    paths[0] = "./sample.jl"
                elif case == "separator":
                    paths = ["\v".join(paths)]
                elif case == "stale":
                    with (out / "inventory.json").open("ab") as handle:
                        handle.write(b"\n")
                else:
                    del supplement["primary_inventory_sha256"]
                manifest.write_bytes(json.dumps(supplement).encode())
                (out / "supplemental.txt").write_bytes(("\n".join(paths) + "\n").encode())
                prior = out / "supplement-run-1.source.csv"
                prior.write_bytes(b"prior measurement\n")
                with mock.patch.object(runner.subprocess, "run") as version_run:
                    code, launches = self.run_stage(out, "supplement")
                self.assertNotEqual(code, 0)
                self.assertIn(str(manifest), str(code))
                self.assertIn("inventory.json" if case in ("stale", "missing-digest") else "supplemental.txt", str(code))
                self.assertEqual(launches, 0)
                version_run.assert_not_called()
                self.assertEqual(prior.read_bytes(), b"prior measurement\n")
                self.assertFalse(prior.with_name(prior.name + ".before-attempt1").exists())
                self.assertFalse((out / "supplement-attempt1-executions.json").exists())
                self.assertFalse((out / "supplement-fingerprint.json").exists())

    def test_supplement_binding_preserves_chosen_order_and_line_endings(self):
        for newline in (b"\n", b"\r\n", b"\r"):
            with self.subTest(newline=newline), tempfile.TemporaryDirectory(dir=self.root) as directory:
                out = self.make_output(directory)
                manifest = out / "supplemental-inventory.json"
                supplement = json.loads(manifest.read_text())
                (self.root / "aaa.jl").write_bytes(b"2 + 2\n")
                supplement["chosen"].append({"path": "aaa.jl", "sha256": runner.sha256(self.root / "aaa.jl")})
                manifest.write_bytes(json.dumps(supplement).encode())
                content = newline.join(item["path"].encode() for item in supplement["chosen"]) + newline
                (out / "supplemental.txt").write_bytes(content)
                self.assertEqual(self.run_stage(out, "supplement"), (0, 3))
                self.assertEqual((out / "supplemental.txt").read_bytes(), content)

    def test_rerun_sets_earlier_measurements_aside(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            names = [f"run-{n}.{kind}.csv" for n in (1, 2, 3) for kind in ("source", "runtime")]
            for name in names:
                (out / name).write_text("first\n", encoding="utf-8")
            self.assertEqual(self.run_stage(out, "measure", attempt=2), (0, 3))
            for name in names:
                self.assertTrue((out / name).is_file())
                self.assertEqual((out / f"{name}.before-attempt2").read_text(encoding="utf-8"), "first\n")
            (out / "run-1.source.csv").write_text("second\n", encoding="utf-8")
            code, launched = self.run_stage(out, "measure", attempt=2)
            self.assertIn("already set aside", str(code))
            self.assertEqual(launched, 0)
            self.assertEqual((out / "run-1.source.csv").read_text(encoding="utf-8"), "second\n")

    def test_output_files_are_checked_for_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            code, launched = self.run_stage(
                out, "supplement",
                lambda n: (out / "supplemental.txt").write_text("other.jl\n", encoding="utf-8") if n == 1 else None)
            self.assertIn("input drift", str(code))
            self.assertEqual(launched, 1)


    def test_csv_completion_matrix(self):
        for stage, output_index in (("census", 0), ("internal", 0), ("check", 0),
                                    ("measure", 0), ("measure", 1), ("supplement", 0)):
            for damage in ("missing", "empty", "header-only", "missing-column", "blank-row", "malformed"):
                if stage == "check" and damage in ("header-only", "blank-row"):
                    continue
                with self.subTest(stage=stage, output_index=output_index, damage=damage), tempfile.TemporaryDirectory() as directory:
                    out = self.make_output(directory)
                    damaged = []

                    def corrupt(outputs, launch):
                        path = outputs[output_index]
                        damaged.append(path)
                        if damage == "missing":
                            path.unlink()
                        elif damage == "empty":
                            path.write_bytes(b"")
                        elif damage == "header-only":
                            path.write_text(path.read_text().splitlines()[0] + "\n", encoding="utf-8")
                        elif damage == "missing-column":
                            with path.open(encoding="utf-8", newline="") as handle:
                                rows = list(csv.reader(handle))
                            with path.open("w", encoding="utf-8", newline="") as handle:
                                csv.writer(handle).writerows([row[1:] for row in rows])
                        elif damage == "blank-row":
                            header = path.read_text().splitlines()[0]
                            path.write_text(header + "\n" + "," * header.count(",") + "\n", encoding="utf-8")
                        else:
                            path.write_text('"unterminated', encoding="utf-8")

                    code, launches = self.run_stage(out, stage, output_change=corrupt)
                    self.assertEqual((code, launches), (1, 1))
                    records = json.loads((out / f"{stage}-attempt1-executions.json").read_text())
                    self.assertEqual(len(records), 1)
                    record = records[0]
                    self.assertEqual(record["status"], "OUTPUT_ERROR")
                    self.assertEqual(record["process_status"], 0)
                    error = record["output_errors"][0]
                    self.assertEqual(Path(error["file"]), damaged[0])
                    self.assertTrue(error["reason"])
                    if damage == "header-only":
                        self.assertIn("no stage-appropriate", error["reason"])
                    elif damage == "missing-column":
                        self.assertIn("missing required columns", error["reason"])
                    current = json.loads((out / "current-process.json").read_text())
                    self.assertTrue(current["completed"])
                    self.assertEqual(current["status"], "OUTPUT_ERROR")
                    self.assertTrue((out / f"{record['label']}.stdout.log").is_file())
                    self.assertTrue((out / f"{stage}-fingerprint.json").is_file())

    def test_measure_requires_both_csvs(self):
        for missing in ((0,), (1,), (0, 1)):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as directory:
                out = self.make_output(directory)
                def remove(outputs, launch):
                    for index in missing:
                        outputs[index].unlink()
                self.assertEqual(self.run_stage(out, "measure", output_change=remove), (1, 1))
                record = json.loads((out / "measure-attempt1-executions.json").read_text())[0]
                self.assertEqual(len(record["output_errors"]), len(missing))
                self.assertEqual({Path(e["file"]).name for e in record["output_errors"]},
                                 {"run-1." + ("source" if i == 0 else "runtime") + ".csv" for i in missing})

    def test_valid_csvs_and_fail_diagnostics_keep_job_counts(self):
        for stage, count in (("census", 3), ("internal", 1), ("check", 1), ("measure", 3), ("supplement", 3)):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as directory:
                self.assertEqual(self.run_stage(self.make_output(directory), stage), (0, count))
        for stage in ("census", "internal", "measure", "supplement"):
            with self.subTest(diagnostic_stage=stage), tempfile.TemporaryDirectory() as directory:
                out = self.make_output(directory)
                def fail_diagnostic(outputs, launch):
                    path = outputs[0]
                    with path.open(encoding="utf-8", newline="") as handle:
                        row = next(csv.DictReader(handle))
                    # Failed producer rows intentionally leave counts and result fields blank.
                    keep = {key: row[key] for key in ("path", "strict", "library", "matrix", "probe") if key in row}
                    row = {key: "" for key in row}
                    row.update(keep, status="FAIL", error="producer diagnostic")
                    if "trial" in row:
                        row.update(trial="0", iterations="0", seconds="0", bytes="0", allocations="0", gctime="0")
                    write_source_csv(path, [row])
                expected = 1 if stage == "internal" else 3
                self.assertEqual(self.run_stage(out, stage, output_change=fail_diagnostic), (0, expected))

    def test_later_output_failure_keeps_partial_outputs_and_retires_prior_attempt(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            for run in range(1, 4):
                for kind in ("source", "runtime"):
                    (out / f"run-{run}.{kind}.csv").write_bytes(b"earlier\n")
            def break_second(outputs, launch):
                if launch == 2:
                    outputs[1].unlink()
            self.assertEqual(self.run_stage(out, "measure", output_change=break_second, attempt=2), (1, 2))
            records = json.loads((out / "measure-attempt2-executions.json").read_text())
            self.assertEqual([r["status"] for r in records], [0, "OUTPUT_ERROR"])
            self.assertIn("run-2.runtime.csv", records[1]["output_errors"][0]["file"])
            self.assertEqual(records[1]["label"], "run-2-attempt2")
            for name in ("run-1.source.csv", "run-1.runtime.csv", "run-2.source.csv"):
                self.assertTrue((out / name).is_file())
            self.assertFalse((out / "run-3.source.csv").exists())
            self.assertEqual(len(list(out.glob("*.before-attempt2"))), 6)

    def test_nonzero_and_timeout_bypass_output_validation(self):
        for stage in ("check", "measure"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as directory:
                out = self.make_output(directory)
                self.assertEqual(self.run_stage(out, stage, status=7), (1, 1))
                record = json.loads((out / f"{stage}-attempt1-executions.json").read_text())[0]
                self.assertEqual(record["status"], 7)
                self.assertNotIn("output_errors", record)
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            child = mock.Mock(pid=42, poll=mock.Mock(return_value=None),
                              wait=mock.Mock(side_effect=[subprocess.TimeoutExpired("julia", 300), 0]))
            with mock.patch.object(runner, "ROOT", self.root), \
                    mock.patch.object(runner, "__file__", str(self.root / "benchmark/run_sample_performance.py")), \
                    mock.patch.object(runner.subprocess, "Popen", return_value=child), \
                    mock.patch.object(sys, "argv", ["runner", str(out), "--stage", "measure"]), \
                    contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit):
                runner.main()
            child.kill.assert_called_once()
            self.assertEqual(child.wait.call_count, 2)
            record = json.loads((out / "measure-attempt1-executions.json").read_text())[0]
            self.assertEqual(record["status"], "TIMEOUT")
            self.assertNotIn("output_errors", record)


    @contextlib.contextmanager
    def lifecycle_runner(self, out, stage, child, launch=None):
        with mock.patch.object(runner, "ROOT", self.root), \
                mock.patch.object(runner, "__file__", str(self.root / "benchmark/run_sample_performance.py")), \
                mock.patch.object(runner.subprocess, "Popen", side_effect=launch, return_value=child) as popen, \
                mock.patch.object(sys, "argv", ["runner", str(out), "--stage", stage]), \
                contextlib.redirect_stdout(io.StringIO()):
            yield popen

    def test_parent_exception_matrix_for_every_stage(self):
        for stage in ("census", "internal", "check", "measure", "supplement"):
            for kind in (KeyboardInterrupt, SystemExit, OSError, PermissionError):
                with self.subTest(stage=stage, exception=kind.__name__), tempfile.TemporaryDirectory() as directory:
                    out = self.make_output(directory)
                    original = kind("injected parent failure")
                    child = mock.Mock(pid=42, poll=mock.Mock(return_value=None),
                                      wait=mock.Mock(side_effect=[original, 0]))
                    real_write = runner.write_json
                    def write(path, value):
                        if kind is PermissionError and path.name == "current-process.json" and "status" not in value:
                            raise original
                        real_write(path, value)
                    if kind is PermissionError:
                        child.wait.side_effect = [0]
                    with self.lifecycle_runner(out, stage, child) as popen, \
                            mock.patch.object(runner, "write_json", side_effect=write), \
                            self.assertRaises(kind) as caught:
                        runner.main()
                    self.assertIs(caught.exception, original)
                    self.assertEqual(popen.call_count, 1)
                    child.kill.assert_called_once()
                    child.poll.assert_called_once()
                    self.assertEqual(child.wait.call_args, mock.call(timeout=10))
                    record = json.loads((out / f"{stage}-attempt1-executions.json").read_text())[0]
                    self.assertEqual(record["status"], "INTERRUPTED" if kind in (KeyboardInterrupt, SystemExit) else "ERROR")
                    self.assertEqual(record["pid"], 42)
                    self.assertGreaterEqual(record["elapsed_seconds"], 0)
                    self.assertTrue(record["completed"])
                    self.assertIn(kind.__name__, record["reason"])
                    self.assertTrue((out / f"{stage}-fingerprint.json").is_file())
                    self.assertTrue((out / record["label"]).with_suffix(".stdout.log").is_file())

    def test_exited_child_is_reaped_without_kill(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            child = mock.Mock(pid=42, poll=mock.Mock(return_value=0),
                              wait=mock.Mock(side_effect=[KeyboardInterrupt(), 0]))
            with self.lifecycle_runner(out, "measure", child), self.assertRaises(KeyboardInterrupt):
                runner.main()
            child.kill.assert_not_called()
            self.assertEqual(child.wait.call_args_list, [mock.call(timeout=300), mock.call(timeout=10)])

    def test_failure_diagnostic_writes_cannot_prevent_cleanup_or_replace_exception(self):
        for target in ("current-process.json", "measure-attempt1-executions.json", "measure-fingerprint.json"):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as directory:
                out = self.make_output(directory)
                original = KeyboardInterrupt("original interruption")
                child = mock.Mock(pid=42, poll=mock.Mock(return_value=None),
                                  wait=mock.Mock(side_effect=[original, 0]))
                real_write = runner.write_json
                def write(path, value):
                    if path.name == target and (path.name != "current-process.json" or "status" in value):
                        child.wait.assert_called_with(timeout=10)
                        raise OSError("diagnostic unavailable")
                    real_write(path, value)
                with self.lifecycle_runner(out, "measure", child) as popen, \
                        mock.patch.object(runner, "write_json", side_effect=write), \
                        self.assertRaises(KeyboardInterrupt) as caught:
                    runner.main()
                self.assertIs(caught.exception, original)
                child.kill.assert_called_once()
                self.assertEqual(popen.call_count, 1)
                self.assertIn("diagnostic unavailable", str(original.__notes__))
                available = "current-process.json" if target != "current-process.json" else "measure-attempt1-executions.json"
                value = json.loads((out / available).read_text())
                record = value[0] if isinstance(value, list) else value
                self.assertEqual(record["status"], "INTERRUPTED")

    def test_interruption_json_serialization_failure_preserves_cleanup(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            original = KeyboardInterrupt("original interruption")
            child = mock.Mock(pid=42, poll=mock.Mock(return_value=None),
                              wait=mock.Mock(side_effect=[original, 0]))
            real_dumps = json.dumps
            def dumps(value, *args, **kwargs):
                if (isinstance(value, dict) and value.get("status") == "INTERRUPTED"
                        or isinstance(value, list) and value and value[-1].get("status") == "INTERRUPTED"):
                    child.wait.assert_called_with(timeout=10)
                    raise TypeError("injected serialization failure")
                return real_dumps(value, *args, **kwargs)
            with self.lifecycle_runner(out, "measure", child) as popen, \
                    mock.patch.object(runner.json, "dumps", side_effect=dumps), \
                    self.assertRaises(KeyboardInterrupt) as caught:
                runner.main()
            self.assertIs(caught.exception, original)
            child.kill.assert_called_once()
            self.assertEqual(popen.call_count, 1)
            self.assertEqual(sum("serialization failure" in note for note in original.__notes__), 2)
            self.assertTrue((out / "measure-fingerprint.json").is_file())

    def test_cleanup_failures_are_explicit_and_preserve_original(self):
        for operation in ("poll", "kill", "wait"):
            with self.subTest(operation=operation), tempfile.TemporaryDirectory() as directory:
                out = self.make_output(directory)
                original = SystemExit("original exit")
                child = mock.Mock(pid=42, poll=mock.Mock(return_value=None),
                                  wait=mock.Mock(side_effect=[original, 0]))
                if operation == "wait":
                    child.wait.side_effect = [original, OSError("cleanup wait")]
                else:
                    getattr(child, operation).side_effect = OSError("cleanup " + operation)
                with self.lifecycle_runner(out, "measure", child), self.assertRaises(SystemExit) as caught:
                    runner.main()
                self.assertIs(caught.exception, original)
                record = json.loads((out / "current-process.json").read_text())
                self.assertFalse(record["completed"])
                self.assertIn("cleanup " + operation, record["cleanup_error"])
                self.assertEqual(record["status"], "INTERRUPTED")

    def test_post_wait_parent_failure_is_recorded(self):
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            original = OSError("output inspection failed")
            child = mock.Mock(pid=42, poll=mock.Mock(return_value=0), wait=mock.Mock(return_value=0))
            with self.lifecycle_runner(out, "measure", child), \
                    mock.patch.object(runner, "output_errors", side_effect=original), \
                    self.assertRaises(OSError) as caught:
                runner.main()
            self.assertIs(caught.exception, original)
            child.kill.assert_not_called()
            self.assertEqual(json.loads((out / "current-process.json").read_text())["status"], "ERROR")

    def test_real_disposable_child_is_killed_and_reaped_by_runner(self):
        real_popen = subprocess.Popen
        children = []
        original = KeyboardInterrupt("injected parent interruption")
        def launch(*args, **kwargs):
            child = real_popen([sys.executable, "-B", "-c",
                                "import os,time; print(os.getpid(), flush=True); time.sleep(30)"],
                               stdout=kwargs["stdout"], stderr=kwargs["stderr"])
            children.append(child)
            real_wait = child.wait
            first = True
            def wait(timeout=None):
                nonlocal first
                if first:
                    first = False
                    raise original
                result = real_wait(timeout=timeout)
                child.reaped_by_runner = True
                return result
            child.wait = wait
            return child
        with tempfile.TemporaryDirectory() as directory:
            out = self.make_output(directory)
            try:
                with self.lifecycle_runner(out, "measure", None, launch) as popen, \
                        self.assertRaises(KeyboardInterrupt) as caught:
                    runner.main()
                self.assertIs(caught.exception, original)
                self.assertEqual(popen.call_count, 1)
                child = children[0]
                self.assertIsNotNone(child.poll())
                self.assertTrue(child.reaped_by_runner)
                record = json.loads((out / "current-process.json").read_text())
                self.assertEqual(record["pid"], child.pid)
                self.assertEqual(record["status"], "INTERRUPTED")
                self.assertTrue(record["completed"])
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=10)


class ImprovementsHandshakeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="improve ")
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)
        self.children = []
        self.addCleanup(self.stop_children)

    def stop_children(self):
        for child in self.children:
            if child.poll() is None:
                child.kill()
            child.wait()

    def run_child(self, code, label="handshake-1", wait_timeout=None):
        real_popen = subprocess.Popen

        def launch(*args, **kwargs):
            child = real_popen(*args, **kwargs)
            self.children.append(child)
            if wait_timeout is not None:
                real_wait = child.wait
                child.wait = lambda timeout=None: real_wait(
                    timeout=min(timeout, wait_timeout) if timeout is not None else None)
            return child

        args = argparse.Namespace(label=label, julia=sys.executable, project=self.out, check_script=None, input=[])
        improvements.save(self.out / "fixed-input.json", {})
        command = [sys.executable, "-c", code, str(self.out / f"start-{label}")]
        with mock.patch.object(improvements, "inventory", return_value={}), \
                mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                mock.patch.object(improvements, "fingerprint", return_value={}), \
                mock.patch.object(improvements, "command", return_value=command), \
                mock.patch.object(improvements.subprocess, "Popen", side_effect=launch), \
                contextlib.redirect_stdout(io.StringIO()):
            try:
                improvements.run(args, self.out)
            except RuntimeError:
                pass
        record = json.loads((self.out / f"{label}.execution.json").read_text())
        if not improvements.run_succeeded(record):
            snapshots = {}
            for name in (f"{label}.stdout.log", f"{label}.stderr.log", f"{label}.execution.json",
                         f"start-{label}.ready", f"start-{label}.release"):
                path = self.out / name
                try:
                    with path.open("rb") as handle:
                        data = handle.read(8193)
                    snapshots[name] = {"bytes_hex": data[:8192].hex(), "truncated": len(data) > 8192}
                except FileNotFoundError:
                    snapshots[name] = None
            record["child_diagnostics"] = snapshots
        return record

    CHILD_PREAMBLE = (
        "import os, sys, time, pathlib\n"
        "prefix = sys.argv[1]\n"
        "ready, release = pathlib.Path(prefix + '.ready'), pathlib.Path(prefix + '.release')\n")

    def test_pid_written_after_file_creation_is_accepted(self):
        code = self.CHILD_PREAMBLE + (
            "with ready.open('wb') as f:\n"
            "    time.sleep(.4)\n"
            "    f.write(str(os.getpid()).encode())\n"
            "while not release.exists(): time.sleep(.01)\n")
        record = self.run_child(code)
        self.assertEqual(record["status"], 0, record)
        self.assertTrue(record["input_unchanged"])

    def release_child(self):
        return self.CHILD_PREAMBLE + (
            "ready.write_text(str(os.getpid()))\n"
            "while not release.exists(): time.sleep(.001)\n"
            "reported_denial = False\n"
            "while True:\n"
            "    try:\n"
            "        payload = release.read_text()\n"
            "        break\n"
            "    except PermissionError as exc:\n"
            "        if not reported_denial:\n"
            "            print('release read denied:', repr(exc), file=sys.stderr, flush=True)\n"
            "            reported_denial = True\n"
            "        time.sleep(.001)\n"
            "sys.exit(0 if payload == str(os.getpid()) else 3)\n")

    def inject_release_reads(self, code, sequence):
        injection = (
            "_real_read_text = pathlib.Path.read_text\n"
            f"_reads = iter({sequence!r})\n"
            "def _read_text(path, *args, **kwargs):\n"
            "    if path != release:\n"
            "        return _real_read_text(path, *args, **kwargs)\n"
            "    value = next(_reads)\n"
            "    print('injected read:', value, file=sys.stderr, flush=True)\n"
            "    if value == 'denied': raise PermissionError('injected denied read')\n"
            "    if value == 'value-error': raise ValueError('injected read error')\n"
            "    if value == 'missing': raise FileNotFoundError('injected missing read')\n"
            "    if value == 'exact': return _real_read_text(path, *args, **kwargs)\n"
            "    if value == 'partial': return str(os.getpid())[:-1]\n"
            "    if value == 'whitespace': return ' ' + str(os.getpid()) + '\\n'\n"
            "    return value\n"
            "pathlib.Path.read_text = _read_text\n")
        self.assertTrue(code.startswith(self.CHILD_PREAMBLE))
        return self.CHILD_PREAMBLE + injection + code[len(self.CHILD_PREAMBLE):]

    def test_release_is_seen_complete_by_child(self):
        record = self.run_child(self.release_child(), "handshake-2")
        self.assertEqual(record["status"], 0, record)

    def test_denied_release_reads_retry_before_exact_payload(self):
        for count in (1, 3):
            with self.subTest(denials=count):
                label = f"denied-{count}"
                code = self.inject_release_reads(self.release_child(), ["denied"] * count + ["exact"])
                record = self.run_child(code, label)
                self.assertEqual(record["status"], 0, record)
                stderr = (self.out / f"{label}.stderr.log").read_text()
                self.assertEqual(stderr.count("release read denied:"), 1)
                self.assertEqual(stderr.count("injected read:"), count + 1)

    def test_first_readable_release_payload_must_match_without_retry(self):
        for index, payload in enumerate(("wrong", "partial", "", "whitespace")):
            with self.subTest(payload=payload):
                label = f"payload-{index}"
                code = self.inject_release_reads(self.release_child(), ["denied", payload, "exact"])
                record = self.run_child(code, label)
                self.assertEqual(record["status"], 3, record)
                stderr = (self.out / f"{label}.stderr.log").read_text()
                self.assertEqual(stderr.count("injected read:"), 2)
                self.assertNotIn("injected read: exact", stderr)

    def test_other_release_read_errors_remain_failures(self):
        for value, exception in (("value-error", "ValueError"), ("missing", "FileNotFoundError")):
            with self.subTest(exception=exception):
                code = self.inject_release_reads(self.release_child(), [value, "exact"])
                record = self.run_child(code, value)
                self.assertNotEqual(record["status"], 0, record)
                stderr = (self.out / f"{value}.stderr.log").read_text()
                self.assertIn(exception, stderr)
                self.assertNotIn("injected read: exact", stderr)

    def test_persistent_release_denial_times_out_and_is_reaped(self):
        code = self.inject_release_reads(self.release_child(), [])
        # Repeat the denial without per-read output to retain a bounded diagnostic.
        code = code.replace("_reads = iter([])", "_reads = __import__('itertools').repeat('denied')")
        code = code.replace("    print('injected read:', value, file=sys.stderr, flush=True)\n", "")
        record = self.run_child(code, "persistent-denial", wait_timeout=.2)
        self.assertEqual(record["status"], "TIMEOUT", record)
        self.assertEqual(record["limit_seconds"], 300)
        self.assertTrue(all(child.poll() is not None for child in self.children))
        stderr = (self.out / "persistent-denial.stderr.log").read_text()
        self.assertEqual(stderr.count("release read denied:"), 1)
        self.assertIn("PermissionError", stderr)
        self.assertIn("child_diagnostics", record)

    def test_publish_exposes_only_complete_file(self):
        target = self.out / "published"
        seen = []
        real_replace = os.replace

        def replace(source, destination):
            seen.append((Path(destination).exists(), Path(source).read_text()))
            real_replace(source, destination)

        with mock.patch.object(improvements.os, "replace", side_effect=replace):
            improvements.publish(target, "12345")
        self.assertEqual(seen, [(False, "12345")])
        self.assertEqual(target.read_text(), "12345")

    def test_failing_child_after_handshake_is_recorded_as_failure(self):
        code = self.CHILD_PREAMBLE + (
            "ready.write_text(str(os.getpid()))\n"
            "while not release.exists(): time.sleep(.01)\n"
            "sys.exit(7)\n")
        record = self.run_child(code, "handshake-5")
        self.assertEqual(record["status"], 7)
        self.assertFalse(improvements.run_succeeded(record))

    def test_real_mismatch_early_exit_and_timeout_are_still_detected(self):
        mismatch = self.CHILD_PREAMBLE + "ready.write_text(str(os.getpid() + 1))\ntime.sleep(5)\n"
        record = self.run_child(mismatch, "handshake-3")
        self.assertEqual(record["status"], "FAIL")
        self.assertIn("PID mismatch", record["launcher_error"])
        record = self.run_child("pass", "handshake-4")
        self.assertEqual(record["status"], "FAIL")
        self.assertIn("exited before PID handshake", record["launcher_error"])
        self.assertTrue(all(child.poll() is not None for child in self.children))



class SourceDiagnosticBoundaryTests(unittest.TestCase):
    def setUp(self):
        self.main = MainSummaryTests()
        self.main.setUp()
        self.addCleanup(self.main.doCleanups)
        self.out = self.main.out
        self.main.populate()
        (self.out / "supplemental-inventory.json").write_text(json.dumps({
            "chosen": [{"path": p} for p in self.main.PATHS[:6]]}), encoding="utf-8")
        for run in range(1, 4):
            source = self.out / f"run-{run}.source.csv"
            (self.out / f"supplement-run-{run}.source.csv").write_bytes(source.read_bytes())
        self.original = {p.name: p.read_bytes() for p in self.out.glob("*.source.csv")}

    def restore(self):
        for name, data in self.original.items():
            (self.out / name).write_bytes(data)
        for name in ("summary.json", "supplement-summary.json", "supplemental.txt"):
            (self.out / name).unlink(missing_ok=True)
        # Preparation writes this output, while the supplement summarizer reads it.
        (self.out / "supplemental-inventory.json").write_text(json.dumps({
            "chosen": [{"path": p} for p in self.main.PATHS[:6]]}), encoding="utf-8")

    def aggregate(self, route):
        with contextlib.redirect_stdout(io.StringIO()):
            if route == "preparation":
                # A fresh destination manifest permits success or exposes any premature write.
                (self.out / "supplemental-inventory.json").unlink(missing_ok=True)
                prepare.supplement(self.out)
            else:
                argv = ["summary", str(self.out)] + (["--supplement"] if route == "supplement" else [])
                with mock.patch.object(sys, "argv", argv):
                    summary.main()

    def change(self, route, cell, edit):
        prefix = "supplement-run" if route == "supplement" else "run"
        for run in range(1, 4):
            path = self.out / f"{prefix}-{run}.source.csv"
            with path.open(encoding="utf-8", newline="") as handle:
                rows = list(csv.DictReader(handle))
            first_line = next(line for line, row in enumerate(rows, 2)
                              if (row["matrix"], row["probe"]) == cell)
            for row in rows:
                if (row["matrix"], row["probe"]) == cell:
                    row.update(edit)
            write_source_csv(path, rows)
        return first_line

    def test_invalid_diagnostic_counts_at_every_consumer(self):
        required = [(cell, column) for cell in SOURCE_CELLS for column in ("selected", "applied", "issues")
                    if cell[0] != "independent" or (cell[1] == "select_inclusive" and column != "applied")]
        for route in ("main", "supplement", "preparation"):
            for cell, column in required:
                for value in ("", "-1", "1.5", "NOT_AN_INTEGER"):
                    with self.subTest(route=route, cell=cell, column=column, value=value):
                        self.restore()
                        line = self.change(route, cell, {column: value})
                        filename = "supplement-run-1.source.csv" if route == "supplement" else "run-1.source.csv"
                        with self.assertRaisesRegex(RunSummaryError,
                                rf"{re.escape(filename)}: line {line}: .*column '{column}'"):
                            self.aggregate(route)
                        output = {"main": "summary.json", "supplement": "supplement-summary.json",
                                  "preparation": "supplemental-inventory.json"}[route]
                        self.assertFalse((self.out / output).exists())

    def test_unavailable_counts_require_blanks(self):
        cells = [("independent", probe) for probe in summary.INDEPENDENT_PROBES]
        for route in ("main", "supplement", "preparation"):
            for cell in cells:
                columns = ("applied",) if cell[1] == "select_inclusive" else ("selected", "applied", "issues")
                for column in columns:
                    for value in ("0", "-1", "1.5", "text"):
                        with self.subTest(route=route, cell=cell, column=column, value=value):
                            self.restore()
                            self.change(route, cell, {column: value})
                            with self.assertRaisesRegex(RunSummaryError, rf"column '{column}' must be blank"):
                                self.aggregate(route)

    def test_producer_blank_and_independent_numeric_counts_succeed(self):
        for route in ("main", "supplement", "preparation"):
            with self.subTest(route=route):
                self.restore()
                for cell in SOURCE_CELLS:
                    if cell[0] != "independent":
                        # Counts need not equal each other; zero and large counts are legitimate.
                        self.change(route, cell, dict(selected="1234567890", applied="0", issues="2"))
                    elif cell[1] == "select_inclusive":
                        self.change(route, cell, dict(selected="0", applied="", issues="1234567890"))
                self.aggregate(route)

    def test_producer_failure_rows_are_saved(self):
        cases = [("independent", p) for p in summary.INDEPENDENT_PROBES]
        cases += [(m, p) for m in summary.MATRIX_LABELS for p in (*summary.MATRIX_PROBES, "diagnostics")]
        for route in ("main", "supplement"):
            for cell in cases:
                with self.subTest(route=route, cell=cell):
                    self.restore()
                    prefix = "supplement-run" if route == "supplement" else "run"
                    for run in range(1, 4):
                        path = self.out / f"{prefix}-{run}.source.csv"
                        with path.open(encoding="utf-8", newline="") as handle:
                            rows = list(csv.DictReader(handle))
                        matrix, probe = cell
                        path_value = self.main.PATHS[0]
                        rows = [r for r in rows if not (r["path"] == path_value and r["matrix"] == matrix
                                and (probe == "diagnostics" or r["probe"] == probe))]
                        rows.append(failure_row(path_value, matrix, probe))
                        write_source_csv(path, rows)
                    self.aggregate(route)
                    output = "supplement-summary.json" if route == "supplement" else "summary.json"
                    saved = json.loads((self.out / output).read_text())
                    self.assertEqual(len(saved["failures"]), 3)
                    for row in saved["failures"]:
                        self.assertEqual(row["status"], "FAIL")
                        self.assertEqual(row["error"], "boom")
                        expected = {"selected": "1", "applied": "1", "issues": "0"} if (
                            matrix != "independent" and probe != "diagnostics") else dict(selected="", applied="", issues="")
                        self.assertEqual({k: row[k] for k in expected}, expected)

    def test_invalid_failure_diagnostics_are_rejected(self):
        for cell in (("independent", "select_inclusive"), ("match", "diagnostics"),
                     ("match", "weave_inclusive"), ("match", "preview_inclusive")):
            for column in ("selected", "applied", "issues"):
                numeric = cell[0] != "independent" and cell[1] != "diagnostics"
                for value in (("", "-1", "1.5", "text") if numeric else ("0", "-1", "1.5", "text")):
                    with self.subTest(cell=cell, column=column, value=value):
                        row = failure_row("sample.jl", *cell)
                        row[column] = value
                        with self.assertRaisesRegex(RunSummaryError, rf"source.csv: line 2: .*column '{column}'"):
                            summary.validate_source_diagnostics([row], "source.csv")


class CensusPartitionBoundaryTests(unittest.TestCase):
    def test_both_callers_preserve_inventory_order_and_reject_invalid_partitions(self):
        for route in ("main", "preparation"):
            for state in ("contiguous", "192-0-0", "rotated"):
                with self.subTest(route=route, state=state):
                    fixture = MainSummaryTests()
                    fixture.setUp()
                    try:
                        fixture.populate()
                        # Reverse the inventory to prove the callers pass its order, rather than sorting it.
                        inventory = json.loads((fixture.out / "inventory.json").read_text())
                        inventory["files"].reverse()
                        (fixture.out / "inventory.json").write_text(json.dumps(inventory), encoding="utf-8")
                        rows = census_rows([r["path"] for r in inventory["files"]])
                        parts = [rows[i * 64:(i + 1) * 64] for i in range(3)]
                        if state == "192-0-0":
                            parts = [rows, [], []]
                        elif state == "rotated":
                            parts = parts[1:] + parts[:1]
                        for n, part in enumerate(parts, 1):
                            with (fixture.out / f"census-{n}.csv").open("w", encoding="utf-8", newline="") as handle:
                                writer = csv.DictWriter(handle, fieldnames=CENSUS_COLUMNS)
                                writer.writeheader()
                                writer.writerows(part)
                        if route == "main":
                            result = fixture.summarize()
                            if state == "contiguous":
                                self.assertEqual(result.returncode, 0, result.stderr)
                                self.assertIn("runtime_groups= 32", result.stdout)
                            else:
                                self.assertNotEqual(result.returncode, 0)
                                self.assertRegex(result.stderr, r"census-1.csv: paths differ.*missing .*extra ")
                                self.assertFalse((fixture.out / "summary.json").exists())
                        else:
                            with contextlib.redirect_stdout(io.StringIO()):
                                if state == "contiguous":
                                    prepare.supplement(fixture.out)
                                    report = json.loads((fixture.out / "supplemental-inventory.json").read_text())
                                    self.assertEqual(report["chosen"], [])
                                else:
                                    with self.assertRaisesRegex(RunSummaryError,
                                            r"census-1.csv: paths differ.*missing .*extra "):
                                        prepare.supplement(fixture.out)
                                    self.assertFalse((fixture.out / "supplemental-inventory.json").exists())
                                    self.assertFalse((fixture.out / "supplemental.txt").exists())
                    finally:
                        fixture.doCleanups()


class ImprovementsEnvironmentTests(unittest.TestCase):
    def test_historical_depot_leads_on_every_platform(self):
        for sep, home, old in (
            (":", PurePosixPath("/home/test"), PurePosixPath("/tmp/historical")),
            (";", PureWindowsPath("C:/Users/test"), PureWindowsPath("D:/historical")),
        ):
            with self.subTest(separator=sep), mock.patch.object(environment.os, "pathsep", sep), \
                    mock.patch.object(environment.Path, "home", return_value=home), \
                    mock.patch.object(improvements, "OLD", old):
                launched = []
                args = argparse.Namespace(label="timing-1", julia=sys.executable, project=improvements.OLD / "environment",
                                          check_script=None, input=[])
                with tempfile.TemporaryDirectory() as directory, \
                        mock.patch.object(improvements, "inventory", return_value={}), \
                        mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                        mock.patch.object(improvements, "fingerprint", return_value={}), \
                        mock.patch.object(improvements.subprocess, "Popen",
                                          side_effect=lambda *a, **k: launched.append(k["env"]) or mock.Mock(
                                              pid=1, poll=mock.Mock(return_value=1))), \
                        contextlib.redirect_stdout(io.StringIO()):
                    improvements.save(Path(directory) / "fixed-input.json", {})
                    try:
                        improvements.run(args, Path(directory))
                    except RuntimeError:
                        pass
                env = launched[0]
                self.assertEqual(env["JULIA_DEPOT_PATH"], sep.join((str(improvements.OLD / "depot"), str(home / ".julia"))))
                self.assertEqual(env["JULIA_PKG_OFFLINE"], "true")
                self.assertEqual(env["JULIA_PKG_PRECOMPILE_AUTO"], "0")
                self.assertEqual(env["JULIA_NUM_THREADS"], "1")

    def test_environment_helper_is_fingerprinted(self):
        with mock.patch.object(improvements, "source_hashes", return_value={}), \
                mock.patch.object(improvements, "sha", return_value="x"):
            self.assertIn("benchmark/sample_environment.py", improvements.fingerprint())


class ImprovementsSummaryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = Path(self.temp.name)
        paths = [f".sample/{lib}/src/{i:02}.jl" for lib in ("CSV.jl", "DataFrames.jl", "Optim.jl") for i in range(32)]
        improvements.save(self.out / "fixed-input.json",
                          {"files": [{"path": p} for p in paths], "representatives": paths[:6]})
        for n in range(3):
            write_source_csv(self.out / f"census-{n + 1}.csv", [
                {"path": p, "strict": strict, "api": api, "stage": stage, "status": "success",
                 "selected": "1" if stage == "selection" else "", "diagnostics": "0", "exception_type": "", "message": ""}
                for p in paths[32 * n:32 * (n + 1)] for strict in ("true", "false")
                for api, stage in (("ordinary", "selection"), ("support", "preparation"),
                                   ("support", "indexing"), ("support", "selection"))])
        write_source_csv(self.out / "representatives.csv", [
            {"path": p, "matrix": m, "status": "success", "selected": "1", "applied": "1", "issues": "0"}
            for p in paths[:6] for m in ("empty", "no_match", "match", "match4")])
        jobs = [("creation", "0", "context"), ("first_use", "1", "context"),
                ("warm_operation", "1", "ordinary"), ("warm_operation", "1", "context"),
                *(("lifecycle", str(r), v) for r in (1, 5, 20) for v in ("ordinary", "context"))]
        groups = [[0], [1], [2, 3], [4, 5], [6, 7], [8, 9]]
        self.labels = [f"timing-{n}-x" for n in range(1, 4)]
        for n, label in enumerate(self.labels, 1):
            rows = []
            for path in improvements.COHORT:
                for api in ("select", "preview"):
                    for trial in range(1, 8):
                        rotation = (trial + n - 2) % len(groups)
                        rotated = groups[-rotation:] + groups[:-rotation] if rotation else groups
                        for i in [i for g in rotated for i in (list(reversed(g)) if (trial + n) % 2 else g)]:
                            scope, repeats, variant = jobs[i]
                            rows.append(dict(path=path, api=api, scope=scope, repeats=repeats, variant=variant,
                                             trial=str(trial), status="success", iterations="1", seconds="0.1",
                                             bytes="64", allocations="1", gctime="0", under_target="false",
                                             at_cap="false"))
            write_source_csv(self.out / f"{label}.csv", rows)
            self.record(label)
            improvements.save(self.out / f"{label}.input.json", {
                "hashes": {"src/AspectWeaver.jl": "source", "environment/Manifest.toml": "manifest"},
                "environment": {"JULIA_NUM_THREADS": "1", "JULIA_PKG_OFFLINE": "true"},
                "command": improvements.read_json(self.out / f"{label}.execution.json")["command"]})

    def record(self, name, **change):
        label = name
        improvements.save(self.out / f"{label}.execution.json", {
            "label": label, "command": ["julia", "x.jl", str(self.out / f"start-{label}"), "timing",
                                        str(self.out / "cohort.txt"), str(self.out / f"{label}.csv"), "1"],
            "status": 0, "input_unchanged": True, **change})

    def summarize(self):
        with contextlib.redirect_stdout(io.StringIO()) as captured:
            improvements.summarize(self.out, self.labels)
        return captured.getvalue()

    def test_successful_executions_are_summarized(self):
        self.assertIn("SUMMARY_PASS 60 groups", self.summarize())
        summary = improvements.read_json(self.out / "summary.json")
        self.assertEqual(summary["census"], {s: {"success": 96, "total": 96} for s in ("true", "false")})
        self.assertEqual(sum(g["rows"] for g in summary["support_stage_groups"]), 576)
        self.assertTrue(all(g["median_seconds"] == 0.1 and g["range_seconds"] == [0.1, 0.1]
                            for g in summary["timing"]))

    def test_failed_or_inconsistent_execution_records_are_rejected(self):
        label = self.labels[0]
        for change in ({"status": 9}, {"status": "TIMEOUT"}, {"status": "FAIL"}, {"status": "waiting_for_handshake"},
                       {"status": False}, {"input_unchanged": False}, {"input_unchanged": 1},
                       {"label": "timing-9-x"}, {"command": ["julia", "timing-2-x.csv"]}):
            with self.subTest(change=change):
                (self.out / "summary.json").unlink(missing_ok=True)
                self.record(label, **change)
                with self.assertRaises(RuntimeError):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())

    def test_missing_execution_record_is_rejected(self):
        (self.out / f"{self.labels[2]}.execution.json").unlink()
        with self.assertRaisesRegex(RuntimeError, "missing"):
            self.summarize()
        self.assertFalse((self.out / "summary.json").exists())

    def test_invalid_measurements_are_rejected(self):
        label = self.labels[0]
        path = self.out / f"{label}.csv"
        original = path.read_text(encoding="utf-8")
        cases = [("seconds", "nan"), ("seconds", "-0.1"), ("seconds", "inf"), ("seconds", "0"),
                 ("gctime", "-1"), ("gctime", "nan"), ("gctime", "0.2"), ("bytes", "-1"),
                 ("allocations", "-5"), ("iterations", "0"), ("iterations", "65"), ("iterations", "x")]
        for column, value in cases:
            with self.subTest(column=column, value=value):
                with path.open(encoding="utf-8", newline="") as f:
                    rows = list(csv.DictReader(f))
                rows[3][column] = value
                write_source_csv(path, rows)
                (self.out / "summary.json").unlink(missing_ok=True)
                with self.assertRaises(ValueError):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())
        path.write_text(original, encoding="utf-8", newline="")
        self.assertIn("SUMMARY_PASS 60 groups", self.summarize())

    def test_timing_flags_require_literal_lowercase_booleans(self):
        label = self.labels[0]
        path = self.out / f"{label}.csv"
        original = path.read_bytes()
        cases = [("under_target", value, "seconds")
                 for value in ("", "GARBAGE", "FALSE", "TRUE", "0", "1")] + [
                 ("at_cap", value, "iterations")
                 for value in ("", "GARBAGE", "FALSE", "TRUE", "0", "1")]
        for column, value, numeric in cases:
            with self.subTest(column=column, value=value):
                path.write_bytes(original)
                with path.open(encoding="utf-8", newline="") as f:
                    rows = list(csv.DictReader(f))
                rows[3][column] = value
                # The chosen value would satisfy the former truthiness comparison.
                rows[3][numeric] = "0.1" if column == "under_target" else "1"
                write_source_csv(path, rows)
                (self.out / "summary.json").unlink(missing_ok=True)
                with self.assertRaisesRegex(
                        RuntimeError,
                        rf"{re.escape(label)}\.csv: line 5 .*column {column} .*{re.escape(value)!r}"):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())
        path.write_bytes(original)
        self.assertIn("SUMMARY_PASS 60 groups", self.summarize())

    def test_timing_flags_accept_matching_numeric_boundaries(self):
        label = self.labels[0]
        path = self.out / f"{label}.csv"
        original = path.read_bytes()
        for seconds, iterations, under_target, at_cap in (
                ("0.1", "1", "false", "false"),
                ("0.049", "64", "true", "true"),
                ("0.049", "1", "true", "false")):
            with self.subTest(under_target=under_target, at_cap=at_cap):
                path.write_bytes(original)
                with path.open(encoding="utf-8", newline="") as f:
                    rows = list(csv.DictReader(f))
                for row in rows:
                    row.update(seconds=seconds, iterations=iterations,
                               under_target=under_target, at_cap=at_cap)
                write_source_csv(path, rows)
                self.assertIn("SUMMARY_PASS 60 groups", self.summarize())
        path.write_bytes(original)

    def corrupt(self, name, index, **change):
        path = self.out / name
        with path.open(encoding="utf-8", newline="") as f:
            rows = list(csv.DictReader(f))
        rows[index].update(change)
        write_source_csv(path, rows)

    def test_invalid_census_and_representative_values_are_rejected(self):
        support = dict(api="support", stage="selection", status="not_run", selected="", diagnostics="2",
                       exception_type="", message="")
        cases = [("census-1.csv", dict(status="CORRUPTED"), "status"),
                 ("census-1.csv", dict(status="not_run"), "status"),
                 ("census-1.csv", dict(selected="not-an-integer"), "selected"),
                 ("census-1.csv", dict(selected="-1"), "selected"),
                 ("census-1.csv", dict(selected=""), "selected"),
                 ("census-1.csv", dict(diagnostics="x"), "diagnostics"),
                 ("census-1.csv", dict(status="error", selected="1"), "selected"),
                 ("census-1.csv", dict(api="other"), "api"),
                 ("census-1.csv", {**support, "status": "bogus"}, "status"),
                 ("census-1.csv", {**support, "selected": "-3"}, "selected"),
                 ("census-1.csv", {**support, "diagnostics": ""}, "diagnostics"),
                 ("representatives.csv", dict(status="CORRUPTED"), "status"),
                 ("representatives.csv", dict(selected="x"), "selected"),
                 ("representatives.csv", dict(applied="-1"), "applied"),
                 ("representatives.csv", dict(issues="1.5"), "issues"),
                 ("representatives.csv", dict(status="error", selected="1", applied="", issues="0"), "selected"),
                 ("representatives.csv", dict(status="error", selected="", applied="", issues=""), "issues")]
        for name, change, column in cases:
            with self.subTest(name=name, change=change):
                path = self.out / name
                original = path.read_bytes()
                index = 8 if name.startswith("census") else 2
                self.corrupt(name, index, **change)
                (self.out / "summary.json").unlink(missing_ok=True)
                with self.assertRaisesRegex(RuntimeError, rf"{re.escape(name)}: line {index + 2} .*column {column}"):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())
                path.write_bytes(original)

    def test_values_written_by_julia_are_accepted(self):
        path = self.out / "census-1.csv"
        with path.open(encoding="utf-8", newline="") as f:
            rows = list(csv.DictReader(f))
        rows[0].update(stage="public_call", status="error", selected="", diagnostics="", exception_type="E", message="m")
        rows[2].update(status="error", exception_type="E", message="m")
        rows[3].update(status="not_run", selected="")
        # parsed() failure emits one both/parse row and skips both API calls.
        rows[4].update(api="both", stage="parse", status="error", selected="", diagnostics="",
                       exception_type="ErrorException", message="parse failure")
        del rows[5:8]
        write_source_csv(path, rows)
        self.corrupt("representatives.csv", 0, status="error", selected="", applied="", issues="3")
        self.assertIn("SUMMARY_PASS 60 groups", self.summarize())

    def test_timing_inputs_must_match_before_pooling(self):
        label = self.labels[1]
        path = self.out / f"{label}.input.json"
        original = path.read_bytes()
        changes = (
            (lambda r: r["hashes"].update({"src/AspectWeaver.jl": "other"}), "src/AspectWeaver.jl"),
            (lambda r: r["hashes"].pop("environment/Manifest.toml"), "environment/Manifest.toml"),
            (lambda r: r["environment"].update(JULIA_NUM_THREADS="2"), "JULIA_NUM_THREADS"),
            (lambda r: r["environment"].pop("JULIA_PKG_OFFLINE"), "JULIA_PKG_OFFLINE"),
            (lambda r: r["command"].__setitem__(0, "other-julia"), "resolved Julia"))
        for change, message in changes:
            with self.subTest(message=message):
                path.write_bytes(original)
                inputs = improvements.read_json(path)
                change(inputs)
                improvements.save(path, inputs)
                with self.assertRaisesRegex(RuntimeError, rf"{label}.*{re.escape(message)}"):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())
        path.write_bytes(original)
        path.unlink()
        with self.assertRaisesRegex(RuntimeError, rf"{label}.*input.json.*missing"):
            self.summarize()

    def test_resolved_julia_must_match_across_runs(self):
        label = self.labels[1]
        for suffix in ("input", "execution"):
            path = self.out / f"{label}.{suffix}.json"
            record = improvements.read_json(path)
            record["command"][0] = "other-julia"
            improvements.save(path, record)
        with self.assertRaisesRegex(RuntimeError, rf"{label}.*resolved Julia differs from {self.labels[0]}"):
            self.summarize()
        self.assertFalse((self.out / "summary.json").exists())

    def test_support_census_requires_exact_stage_multiset(self):
        path = self.out / "census-1.csv"
        original = path.read_bytes()
        for stage in ("preparation", "indexing", "selection"):
            for duplicate in (False, True):
                with self.subTest(stage=stage, duplicate=duplicate):
                    path.write_bytes(original)
                    with path.open(encoding="utf-8", newline="") as stream:
                        rows = list(csv.DictReader(stream))
                    index = next(i for i, r in enumerate(rows) if r["api"] == "support" and r["stage"] == stage)
                    row = rows[index]
                    rows.append(row) if duplicate else rows.pop(index)
                    write_source_csv(path, rows)
                    with self.assertRaisesRegex(RuntimeError, rf"census support .*strict=true stage={stage}: expected 1 rows"):
                        self.summarize()
                    self.assertFalse((self.out / "summary.json").exists())
        path.write_bytes(original)
        self.corrupt("census-1.csv", 1, stage="unknown")
        with self.assertRaisesRegex(RuntimeError, "census-1.csv: line 3 .*column stage"):
            self.summarize()

    def test_producer_support_failure_branches_are_accepted(self):
        path = self.out / "census-1.csv"
        original = path.read_bytes()
        for statuses in (("error", "not_run", "not_run"),
                         ("success", "error", "not_run"),
                         ("success", "success", "error")):
            with self.subTest(statuses=statuses):
                path.write_bytes(original)
                with path.open(encoding="utf-8", newline="") as stream:
                    rows = list(csv.DictReader(stream))
                for row, status in zip(rows[1:4], statuses):
                    row.update(status=status, selected="", diagnostics="2",
                               exception_type="E" if status == "error" else "",
                               message="failure" if status == "error" else "")
                write_source_csv(path, rows)
                self.assertIn("SUMMARY_PASS 60 groups", self.summarize())
        path.write_bytes(original)

    def test_support_for_unknown_path_or_parse_failure_is_rejected(self):
        for parse_failure in (False, True):
            with self.subTest(parse_failure=parse_failure):
                path = self.out / "census-1.csv"
                original = path.read_bytes()
                with path.open(encoding="utf-8", newline="") as stream:
                    rows = list(csv.DictReader(stream))
                if parse_failure:
                    rows[0].update(api="both", stage="parse", status="error", selected="", diagnostics="")
                else:
                    rows[1]["path"] = "unknown.jl"
                write_source_csv(path, rows)
                with self.assertRaisesRegex(RuntimeError, "census support .*stage="):
                    self.summarize()
                self.assertFalse((self.out / "summary.json").exists())
                path.write_bytes(original)

    def test_contract_failures_raise_instead_of_asserting(self):
        label = self.labels[0]
        path = self.out / f"{label}.csv"
        with path.open(encoding="utf-8", newline="") as f:
            rows = list(csv.DictReader(f))
        write_source_csv(path, rows[:-1])
        with self.assertRaisesRegex(RuntimeError, "420 timing rows"):
            self.summarize()
        rows[0]["status"] = "error"
        write_source_csv(path, rows)
        with self.assertRaisesRegex(RuntimeError, "status success"):
            self.summarize()
        with self.assertRaisesRegex(RuntimeError, "timing labels"):
            improvements.summarize(self.out, self.labels[:2])
        with self.assertRaisesRegex(RuntimeError, "--label is required"), \
                mock.patch.object(improvements, "inventory", return_value={}):
            improvements.run(argparse.Namespace(label="", julia=sys.executable, project=self.out,
                                                check_script=None, input=[]), self.out)
        with self.assertRaisesRegex(RuntimeError, "exact check script"):
            improvements.command(self.out, "checks-1", "julia", self.out, None)


class ImprovementsExistingOutputTests(unittest.TestCase):
    def test_existing_label_outputs_are_left_untouched(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            improvements.save(out / "fixed-input.json", {})
            args = argparse.Namespace(label="timing-1", julia=sys.executable, project=out, check_script=None, input=[])
            for kept in ("stdout.log", "stderr.log", "execution.json"):
                files = {name: out / f"timing-1.{name}" for name in ("stdout.log", "stderr.log", "execution.json")}
                for name, file in files.items():
                    file.write_bytes(f"keep {name}\n".encode())
                files[kept].write_bytes(b"keep this\n")
                with self.subTest(kept=kept):
                    for name in files:
                        if name != kept:
                            files[name].unlink()
                    with mock.patch.object(improvements, "inventory", return_value={}), \
                            mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                            mock.patch.object(improvements, "fingerprint", return_value={}), \
                            mock.patch.object(improvements.subprocess, "Popen") as popen:
                        with self.assertRaisesRegex(RuntimeError, "already exists"):
                            improvements.run(args, out)
                    popen.assert_not_called()
                    self.assertEqual(files[kept].read_bytes(), b"keep this\n")
                    for name in files:
                        if name != kept:
                            self.assertFalse(files[name].exists())
                    self.assertFalse((out / "timing-1.input.json").exists())
                    files[kept].unlink()

    def test_existing_handshake_files_are_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            improvements.save(out / "fixed-input.json", {})
            (out / "start-timing-1.ready").write_text("1", encoding="utf-8")
            args = argparse.Namespace(label="timing-1", julia=sys.executable, project=out, check_script=None, input=[])
            with mock.patch.object(improvements, "inventory", return_value={}), \
                    mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                    mock.patch.object(improvements, "fingerprint", return_value={}):
                with self.assertRaisesRegex(RuntimeError, "handshake files"):
                    improvements.run(args, out)
            self.assertFalse((out / "timing-1.stdout.log").exists())


class FallbackDepotTests(unittest.TestCase):
    def setUp(self):
        fixture = PrepareValidationTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        self.root, self.out = fixture.root, fixture.out
        self.cache = self.root / "cache 日本語 space"
        self.cache.mkdir()
        (self.root / "benchmark").mkdir()
        for name in ("sample_performance.jl", "sample_environment.py", "run_sample_performance.py"):
            (self.root / "benchmark" / name).write_text(name, encoding="utf-8")
        self.envs = []

    def prepare(self, fallback=None, inventory_only=True):
        def launch(*a, **k):
            self.envs.append(k["env"])
            return subprocess.CompletedProcess(a, 0, b"", b"")
        with mock.patch.object(prepare, "ROOT", self.root), \
                mock.patch.object(prepare.subprocess, "run", side_effect=launch), \
                contextlib.redirect_stdout(io.StringIO()):
            prepare.prepare(self.out, inventory_only, fallback)
        (self.out / "environment/Manifest.toml").write_bytes(b"")

    def runner(self, fallback=None):
        argv = ["runner", str(self.out), "--stage", "check"]
        if fallback is not None:
            argv += ["--fallback-depot", str(fallback)]
        def launch(command, **kwargs):
            self.envs.append(kwargs["env"])
            write_runner_outputs(command)
            return mock.Mock(pid=42, wait=mock.Mock(return_value=0))
        with mock.patch.object(runner, "ROOT", self.root), \
                mock.patch.object(runner, "__file__", str(self.root / "benchmark/run_sample_performance.py")), \
                mock.patch.object(runner.subprocess, "Popen", side_effect=launch) as child, \
                mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(io.StringIO()):
            runner.main()
        return child.call_count

    def improvement(self, fallback=None, config=None):
        packet = {} if config is None else {"sample_environment": config}
        improvements.save(self.out / "fixed-input.json", packet)
        args = argparse.Namespace(label="timing-custom", julia=sys.executable, project=self.out,
                                  check_script=None, input=[], fallback_depot=fallback)
        def launch(*a, **k):
            self.envs.append(k["env"])
            return mock.Mock(pid=123, wait=mock.Mock(return_value=0))
        with mock.patch.object(improvements, "OLD", self.out), \
                mock.patch.object(improvements, "inventory", return_value={}), \
                mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                mock.patch.object(improvements, "fingerprint", return_value={}), \
                mock.patch.object(improvements, "await_pid"), \
                mock.patch.object(improvements.subprocess, "Popen", side_effect=launch), \
                contextlib.redirect_stdout(io.StringIO()):
            improvements.run(args, self.out)

    def tree(self):
        return {p.relative_to(self.out).as_posix(): p.read_bytes() for p in self.out.rglob("*") if p.is_file()}

    def test_effective_component_matrix_native_and_posix_simulation(self):
        for sep, out, home in (
            (";", PureWindowsPath("D:/perf"), PureWindowsPath("C:/Users/test")),
            (":", PurePosixPath("/tmp/perf"), PurePosixPath("/home/test")),
        ):
            for component in ("output", "home"):
                for explicit in (False, True):
                    bad_out = out / ("bad" + sep + "extra") if component == "output" else out
                    bad_home = home / ("bad" + sep + "extra") if component == "home" else home
                    fallback = home / "cache space 日本語"
                    with self.subTest(separator=sep, component=component, explicit=explicit), \
                            mock.patch.object(environment.os, "pathsep", sep), \
                            mock.patch.object(environment, "Path") as paths:
                        paths.home.return_value = bad_home
                        resolved = paths.return_value.resolve.return_value
                        resolved.__str__.return_value = str(fallback)
                        resolved.is_dir.return_value = True
                        if component == "home" and explicit:
                            env = environment.sample_environment(bad_out, "cache")
                            self.assertEqual(env["JULIA_DEPOT_PATH"],
                                             sep.join((str(out / "depot"), str(fallback))))
                            paths.home.assert_not_called()
                        else:
                            with self.assertRaisesRegex(RuntimeError, "separator"):
                                environment.sample_environment(bad_out, "cache" if explicit else None)

    def test_resolved_fallback_component_matrix(self):
        for sep, out, resolved in (
            (";", PureWindowsPath("D:/perf"), PureWindowsPath("C:/bad;parent/cache")),
            (":", PurePosixPath("/tmp/perf"), PurePosixPath("/bad:parent/cache")),
        ):
            with self.subTest(separator=sep), mock.patch.object(environment.os, "pathsep", sep), \
                    mock.patch.object(environment, "Path") as paths:
                paths.return_value.resolve.return_value = resolved
                with self.assertRaisesRegex(RuntimeError, "resolve.*separator"):
                    environment.sample_environment(out, "cache")

    def test_default_missing_home_allowed_and_explicit_ignores_invalid_home(self):
        home = self.root / "missing home"
        with mock.patch.object(environment.Path, "home", return_value=home):
            env = environment.sample_environment(self.out)
        self.assertEqual(env["JULIA_DEPOT_PATH"],
                         os.pathsep.join((str(self.out / "depot"), str(home / ".julia"))))
        self.assertFalse(home.exists())
        with mock.patch.object(environment.Path, "home", return_value=self.root / ("bad" + os.pathsep)):
            explicit = environment.sample_environment(self.out, self.cache)
        self.assertEqual(explicit["JULIA_DEPOT_PATH"],
                         os.pathsep.join((str(self.out / "depot"), str(self.cache))))

    def test_all_five_callers_reject_effective_components_before_effects(self):
        bad_parent = self.root / ("bad" + os.pathsep + "parent")
        (bad_parent / "cache").mkdir(parents=True)
        for component, explicit in (("output", False), ("output", True),
                                    ("home", False), ("resolved", True)):
            for caller in ("prepare", "runner", "supplement", "improvements_prepare", "improvements_run"):
                out = bad_parent / "output" if component == "output" else self.out
                out.mkdir(exist_ok=True)
                (out / "sentinel.bin").write_bytes(b"existing output\x00")
                result = self.root / "improvement results"
                result.mkdir(exist_ok=True)
                (result / "sentinel.bin").write_bytes(b"keep results")
                before = {p.relative_to(self.root).as_posix(): p.read_bytes()
                          for p in self.root.rglob("*") if p.is_file()}
                fallback = "cache" if component == "resolved" else self.cache if explicit else None
                home = bad_parent if component == "home" else self.root / "home"
                args = argparse.Namespace(label="timing-x", fallback_depot=fallback)
                argv = ["runner", str(out), "--stage", "check"]
                if fallback is not None:
                    argv += ["--fallback-depot", str(fallback)]
                with self.subTest(component=component, explicit=explicit, caller=caller), \
                        mock.patch.object(environment.Path, "home", return_value=home), \
                        contextlib.chdir(bad_parent), \
                        mock.patch.object(prepare, "ROOT", self.root), \
                        mock.patch.object(improvements, "OLD", out), \
                        mock.patch.object(improvements, "inventory", return_value={}), \
                        mock.patch.object(sys, "argv", argv), \
                        mock.patch.object(subprocess, "Popen") as child, \
                        mock.patch.object(subprocess, "run") as launch, \
                        self.assertRaisesRegex(RuntimeError, "separator"):
                    if caller == "prepare":
                        prepare.prepare(out, False, fallback)
                    elif caller == "runner":
                        runner.main()
                    elif caller == "supplement":
                        prepare.supplement(out, fallback)
                    elif caller == "improvements_prepare":
                        improvements.prepare(result, fallback)
                    else:
                        improvements.run(args, result)
                child.assert_not_called()
                launch.assert_not_called()
                after = {p.relative_to(self.root).as_posix(): p.read_bytes()
                         for p in self.root.rglob("*") if p.is_file()}
                self.assertEqual(after, before)

    def test_default_bytes_and_ambient_depot_ignored(self):
        with mock.patch.dict(os.environ, {"JULIA_DEPOT_PATH": "ambient secret"}):
            env = environment.sample_environment(self.out)
            expected = dict(os.environ, JULIA_DEPOT_PATH=os.pathsep.join((str(self.out / "depot"), str(Path.home() / ".julia"))),
                            JULIA_PKG_OFFLINE="true", JULIA_PKG_PRECOMPILE_AUTO="0", JULIA_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1")
            self.assertEqual(env, expected)

    def test_custom_three_callers_and_effective_execution_metadata(self):
        self.prepare(self.cache, False)
        self.assertEqual(self.runner(self.cache), 1)
        config = json.loads((self.out / "inventory.json").read_text())["sample_environment"]
        self.improvement(self.cache, config)
        self.assertEqual(len(self.envs), 4)
        for env in self.envs:
            self.assertEqual(env["JULIA_DEPOT_PATH"], os.pathsep.join((str(self.out / "depot"), str(self.cache))))
            self.assertEqual(environment.environment_configuration(env), config)
        for name in ("check-attempt1-executions.json", "preparation-executions.json"):
            records = json.loads((self.out / name).read_text())
            self.assertTrue(all(r["sample_environment"] == config for r in records))
        self.assertEqual(json.loads((self.out / "timing-custom.execution.json").read_text(encoding="utf-8"))["sample_environment"], config)

    def test_default_three_callers_new_packets(self):
        self.prepare(None, False)
        self.runner()
        config = json.loads((self.out / "inventory.json").read_text())["sample_environment"]
        self.improvement(None, config)
        self.assertEqual(len(self.envs), 4)
        self.assertTrue(all(environment.environment_configuration(e) == config for e in self.envs))

    def test_relative_unicode_space_path_compares_by_resolved_values(self):
        relative = os.path.relpath(self.cache)
        self.prepare(relative)
        self.runner(self.cache / ".." / self.cache.name)
        self.assertEqual(len(self.envs), 1)
        self.assertEqual(self.envs[0]["JULIA_DEPOT_PATH"].split(os.pathsep)[1], str(self.cache))

    def test_child_empty_home_with_explicit_cache(self):
        home = self.root / "empty home"
        home.mkdir()
        code = ("import json,pathlib; from benchmark.sample_environment import sample_environment; "
                "print(json.dumps([str(pathlib.Path.home()),sample_environment(pathlib.Path('output')," + repr(str(self.cache)) + ")[\"JULIA_DEPOT_PATH\"]]))")
        env = dict(os.environ, HOME=str(home), USERPROFILE=str(home))
        result = subprocess.run([sys.executable, "-B", "-c", code], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        actual_home, depots = json.loads(result.stdout)
        self.assertEqual(actual_home, str(home))
        self.assertEqual(depots.split(os.pathsep)[1], str(self.cache))
        self.assertEqual(list(home.iterdir()), [])

    def test_separator_injection_rejected_native_and_simulations(self):
        for sep in set((os.pathsep, ":", ";")):
            with self.subTest(separator=sep), mock.patch.object(environment.os, "pathsep", sep):
                with self.assertRaisesRegex(RuntimeError, "separator"):
                    environment.sample_environment(self.out, str(self.cache) + sep + "other")

    def test_invalid_explicit_paths_reject_all_callers_without_writes(self):
        file = self.root / "file"
        file.write_bytes(b"x")
        for bad in (self.root / "missing", file, str(self.cache) + os.pathsep + "other"):
            for caller in ("prepare", "runner", "improvements"):
                with self.subTest(path=str(bad), caller=caller):
                    sentinel = self.out / "selected.txt"
                    sentinel.write_bytes(b"keep")
                    before = self.tree()
                    with mock.patch.object(subprocess, "Popen") as child, self.assertRaises(RuntimeError):
                        if caller == "prepare":
                            self.prepare(bad)
                        elif caller == "runner":
                            self.runner(bad)
                        else:
                            args = argparse.Namespace(label="timing-x", julia=sys.executable, project=self.out, check_script=None, input=[], fallback_depot=bad)
                            with mock.patch.object(improvements, "inventory", return_value={}), \
                                    mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                                    mock.patch.object(improvements, "fingerprint", return_value={}):
                                improvements.run(args, self.out)
                    child.assert_not_called()
                    self.assertEqual(self.tree(), before)

    def test_prepare_cli_invalid_path_keeps_output_absent(self):
        out = self.root / "absent-output"
        with mock.patch.object(sys, "argv", ["prepare", str(out), "--inventory-only", "--fallback-depot", str(self.root / "missing")]), \
                self.assertRaises(RuntimeError):
            prepare.main()
        self.assertFalse(out.exists())

    def test_new_default_and_explicit_inventory_frozen(self):
        self.prepare(self.cache)
        before = self.tree()
        with self.assertRaisesRegex(RuntimeError, "differs"):
            self.prepare()
        self.assertEqual(self.tree(), before)
        self.prepare(self.cache)
        self.assertEqual(self.tree(), before)

    def test_legacy_default_runs_explicit_requires_fresh_preparation(self):
        self.prepare()
        packet = json.loads((self.out / "inventory.json").read_text())
        del packet["sample_environment"]
        (self.out / "inventory.json").write_text(json.dumps(packet), encoding="utf-8")
        self.runner()
        before = self.tree()
        with self.assertRaisesRegex(RuntimeError, "legacy.*fresh preparation"):
            self.runner(self.cache)
        self.assertEqual(self.tree(), before)

    def test_new_mismatch_and_malformed_reject_before_runner_side_effects(self):
        self.prepare(self.cache)
        packet = json.loads((self.out / "inventory.json").read_text())
        valid = packet["sample_environment"]
        bad_configs = [None, [], {}, dict(valid, schema_version=2), dict(valid, schema_version=True),
                       dict(valid, unknown="x"), dict(valid, depot_paths="x"), dict(valid, depot_paths=["x"]),
                       dict(valid, depot_paths=["x", None]), dict(valid, JULIA_NUM_THREADS=1),
                       dict(valid, JULIA_NUM_THREADS="2"), dict(valid, depot_paths=["different", str(self.cache)])]
        (self.out / "selected.txt").write_bytes(b"keep selected")
        (self.out / "check.csv").write_bytes(b"keep output")
        for config in bad_configs:
            with self.subTest(config=config):
                packet["sample_environment"] = config
                (self.out / "inventory.json").write_text(json.dumps(packet), encoding="utf-8")
                before = self.tree()
                with self.assertRaisesRegex(RuntimeError, "sample_environment"):
                    self.runner(self.cache)
                self.assertEqual(self.tree(), before)
        packet["sample_environment"] = valid
        (self.out / "inventory.json").write_text(json.dumps(packet), encoding="utf-8")
        before = self.tree()
        with self.assertRaisesRegex(RuntimeError, "differs"):
            self.runner()
        self.assertEqual(self.tree(), before)

    def test_improvements_legacy_default_and_explicit_refusal(self):
        self.improvement()
        before = self.tree()
        with self.assertRaisesRegex(RuntimeError, "legacy.*fresh preparation"):
            self.improvement(self.cache)
        self.assertEqual(self.tree(), before)

    def test_improvements_malformed_and_mismatch_no_outputs_or_launch(self):
        valid = environment.environment_configuration(environment.sample_environment(self.out, self.cache))
        for config in (None, {}, dict(valid, schema_version=9), dict(valid, unknown=1), dict(valid, OPENBLAS_NUM_THREADS="3")):
            with self.subTest(config=config):
                improvements.save(self.out / "fixed-input.json", {"sample_environment": config})
                before = self.tree()
                args = argparse.Namespace(label="x", julia=sys.executable, project=self.out, check_script=None, input=[], fallback_depot=self.cache)
                with mock.patch.object(improvements, "OLD", self.out), \
                        mock.patch.object(improvements, "inventory", return_value={}), \
                        mock.patch.object(improvements, "bound_inputs", return_value=[]), \
                        mock.patch.object(improvements, "fingerprint", return_value={}), \
                        mock.patch.object(improvements.subprocess, "Popen") as child, \
                        self.assertRaisesRegex(RuntimeError, "sample_environment"):
                    improvements.run(args, self.out)
                child.assert_not_called()
                self.assertEqual(self.tree(), before)

    def test_supplement_rejects_config_before_choices(self):
        self.prepare(self.cache)
        before = self.tree()
        for fallback in (None, self.root / "missing"):
            with self.subTest(fallback=fallback), self.assertRaises(RuntimeError):
                prepare.supplement(self.out, fallback)
            self.assertEqual(self.tree(), before)
        with mock.patch.object(prepare, "load_census", side_effect=RuntimeError("reached census")), \
                mock.patch.object(prepare, "validate_source_diagnostics"), \
                mock.patch.object(prepare.csv, "DictReader", return_value=[]):
            for n in (1, 2, 3):
                (self.out / f"run-{n}.source.csv").write_bytes(b"")
            with self.assertRaisesRegex(RuntimeError, "reached census"):
                prepare.supplement(self.out, self.cache)
        self.assertFalse((self.out / "supplemental.txt").exists())

    def test_summarize_option_refused_before_reading_or_writing(self):
        with mock.patch.object(sys, "argv", ["improvements", "summarize", "--output", str(self.out), "--fallback-depot", str(self.cache)]), \
                mock.patch.object(improvements, "summarize") as summarize, \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as err:
            improvements.main()
        self.assertEqual(err.exception.code, 2)
        summarize.assert_not_called()
        self.assertEqual(list(self.out.iterdir()), [])

    def test_preparation_supplement_cli_passes_resolved_effective_option(self):
        for mode in ("prepare", "supplement"):
            argv = ["prepare", str(self.out), "--fallback-depot", str(self.cache), "--inventory-only"]
            if mode == "supplement": argv.append("--supplement")
            with self.subTest(mode=mode), mock.patch.object(sys, "argv", argv), \
                    mock.patch.object(prepare, "prepare") as primary, mock.patch.object(prepare, "supplement") as supplement:
                prepare.main()
                if mode == "supplement": supplement.assert_called_once_with(self.out.resolve(), self.cache)
                else: primary.assert_called_once_with(self.out.resolve(), True, self.cache)

    def test_improvements_prepare_and_run_cli_pass_option(self):
        for mode in ("prepare", "run"):
            with self.subTest(mode=mode), mock.patch.object(sys, "argv", ["improvements", mode, "--output", str(self.out), "--fallback-depot", str(self.cache)]), \
                    mock.patch.object(improvements, "prepare") as prep, mock.patch.object(improvements, "run") as run:
                improvements.main()
                if mode == "prepare": prep.assert_called_once_with(self.out.resolve(), self.cache)
                else: self.assertEqual(run.call_args.args[0].fallback_depot, self.cache)


    def test_improvements_prepare_freezes_config_and_rejects_reuse(self):
        expected_source = "12b5b49a25fc9e19f0af01588d4ec7780d8e2aeab54a75893459f002158509f6"
        digests = {"census-1.csv": "613555258541460e50cce2b76aa2b26a715814c3a705b1f8a735ea58ee578b01",
                   "census-2.csv": "e0a5abb9428658953a7e471ab521b1a08549033e9bc9cb1d9528bc40b9d93f51",
                   "census-3.csv": "e66b6a0585a644adbb0a0c530e99fa62c3b767a06daaa9009a36131e7ab8c3d9"}
        real_read = improvements.read_json
        def read(path):
            return {} if path.name == "census-fingerprint.json" else real_read(path)
        with mock.patch.object(improvements, "OLD", self.out), \
                mock.patch.object(improvements, "inventory", return_value={"files": []}), \
                mock.patch.object(improvements, "read_json", side_effect=read), \
                mock.patch.object(improvements, "sha", side_effect=lambda p: digests.get(p.name, "fixed")), \
                mock.patch.object(improvements.hashlib, "sha256", return_value=mock.Mock(hexdigest=lambda: expected_source)), \
                mock.patch.object(improvements, "fingerprint", return_value={}), \
                contextlib.redirect_stdout(io.StringIO()):
            improvements.prepare(self.out, self.cache)
            packet = real_read(self.out / "fixed-input.json")
            config = environment.environment_configuration(environment.sample_environment(self.out, self.cache))
            self.assertEqual(packet["sample_environment"], config)
            before = self.tree()
            improvements.prepare(self.out, self.cache)
            self.assertEqual(self.tree(), before)
            with self.assertRaisesRegex(RuntimeError, "differs"):
                improvements.prepare(self.out)
            self.assertEqual(self.tree(), before)
            packet["sample_environment"]["unknown"] = "refuse"
            improvements.save(self.out / "fixed-input.json", packet)
            before = self.tree()
            with self.assertRaisesRegex(RuntimeError, "malformed"):
                improvements.prepare(self.out, self.cache)
            self.assertEqual(self.tree(), before)
            del packet["sample_environment"]
            improvements.save(self.out / "fixed-input.json", packet)
            before = self.tree()
            with self.assertRaisesRegex(RuntimeError, "legacy.*fresh preparation"):
                improvements.prepare(self.out, self.cache)
            self.assertEqual(self.tree(), before)

    def test_new_inventory_malformed_reprepare_and_legacy_do_not_rewrite(self):
        self.prepare()
        packet = json.loads((self.out / "inventory.json").read_text())
        for config in (None, {}, {"schema_version": 2}):
            with self.subTest(config=config):
                packet["sample_environment"] = config
                (self.out / "inventory.json").write_text(json.dumps(packet), encoding="utf-8")
                before = self.tree()
                with self.assertRaisesRegex(RuntimeError, "malformed"):
                    self.prepare()
                self.assertEqual(self.tree(), before)
        del packet["sample_environment"]
        (self.out / "inventory.json").write_text(json.dumps(packet), encoding="utf-8")
        before = self.tree()
        with self.assertRaisesRegex(RuntimeError, "Refusing to replace"):
            self.prepare()
        self.assertEqual(self.tree(), before)


if __name__ == "__main__":
    unittest.main()
