"""Regression checks for run_performance_probes.py.

Platform layouts are simulated in temporary directories and child processes
are replaced by fakes, so the checks run on any OS and never start Julia.
"""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import contextlib
import hashlib
import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = spec_from_file_location("run_performance_probes", HERE / "run_performance_probes.py")
runner = module_from_spec(spec)
spec.loader.exec_module(runner)


def write(path, text="x\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


class DigestTests(unittest.TestCase):
    def test_matches_bulk_digest_around_chunk_boundaries(self):
        chunk = 1 << 20
        with tempfile.TemporaryDirectory() as tmp:
            for size in (0, 1, chunk - 1, chunk, chunk + 1, 2 * chunk + 5):
                path = Path(tmp) / f"f{size}"
                path.write_bytes(bytes(range(256)) * (size // 256 + 1))
                path.write_bytes(path.read_bytes()[:size])
                self.assertEqual(runner.digest(path), hashlib.sha256(path.read_bytes()).hexdigest(), size)

    def test_reads_in_bounded_chunks(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "big"
            path.write_bytes(b"\0" * (3 << 20))
            sizes = []
            real_open = Path.open

            def spy(self, *args, **kwargs):
                stream = real_open(self, *args, **kwargs)
                real_read = stream.read
                stream.read = lambda n=-1: (sizes.append(n), real_read(n))[1]
                return stream

            with mock.patch.object(Path, "open", spy):
                runner.digest(path)
            self.assertTrue(sizes and all(0 < n <= 1 << 20 for n in sizes), sizes)


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="probes-")).resolve()
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.project = self.tmp / "project"
        write(self.project / "src/AspectWeaver.jl", "module AspectWeaver end\n")
        write(self.project / "Project.toml")
        write(self.project / "Manifest.toml")
        self.root = self.tmp / "julia"
        self.julia = write(self.root / "bin/julia", "launcher\n")
        write(self.root / "share/julia/base/timing.jl")
        self.output = self.tmp / "out"

    def main(self, *extra, fake, background=None, powershell=None):
        argv = ["run_performance_probes.py", "--julia", str(self.julia), "--project", str(self.project),
                "--output", str(self.output), *extra]
        real_run = subprocess.run

        def dispatch(command, **kwargs):
            if command[0] == str(self.julia):
                return fake(command, **kwargs)
            if background is not None:
                return background(command, **kwargs)
            return real_run([sys.executable, "-c", "pass"], **kwargs)

        with mock.patch.object(sys, "argv", argv), mock.patch.object(runner.shutil, "which", return_value=powershell), \
                mock.patch.object(runner.subprocess, "run", side_effect=dispatch):
            runner.main()

    def background(self, status):
        def observe(command, **kwargs):
            self.assertEqual(command, ['fixture-powershell', '-NoProfile', '-Command',
                'Get-Process | Sort-Object CPU -Descending | Select-Object -First 12 Id,ProcessName,CPU,WorkingSet64 | ConvertTo-Json'])
            self.assertEqual(kwargs, dict(capture_output=True, text=True, encoding='utf-8',
                                         errors='replace', timeout=30.0))
            if status == 'timeout':
                raise subprocess.TimeoutExpired(command, kwargs['timeout'], output=b'partial\xff', stderr='err')
            if status == 'launch_error':
                raise OSError('fixture launch failure')
            return subprocess.CompletedProcess(command, 4 if status == 'nonzero_exit' else 0, 'out', 'err')
        return observe

    def test_background_statuses_continue_every_mode_and_scope(self):
        counts = {('smoke', 'startup'): 1, ('smoke', 'all'): 1,
                  ('measure', 'startup'): 9, ('measure', 'all'): 15}
        for status in ('available', 'unavailable', 'timeout', 'launch_error', 'nonzero_exit'):
            for (mode, scope), count in counts.items():
                with self.subTest(status=status, mode=mode, scope=scope):
                    self.output = self.tmp / f'background-{status}-{mode}-{scope}'
                    background = mock.Mock(side_effect=self.background(status))
                    deadlines = []

                    def child(command, **kwargs):
                        deadlines.append(kwargs['timeout'])
                        return self.ok(command, **kwargs)

                    self.main('--mode', mode, '--scope', scope, '--timeout-seconds', '7',
                              fake=child, background=background,
                              powershell=None if status == 'unavailable' else 'fixture-powershell')
                    self.assertEqual(deadlines, [7.0] * count)
                    self.assertTrue(all(r['status'] == 'PASS' for r in self.read('processes.json')))
                    environment = self.read('environment.json')
                    self.assertEqual(environment['background_status'], status)
                    self.assertEqual(environment['background_exit'], 0 if status == 'available' else
                                     4 if status == 'nonzero_exit' else None)
                    self.assertIn('does not prove absence', environment['background_scope'])
                    log = (self.output / 'background.log').read_text(encoding='utf-8')
                    expected = {'available': 'outerr',
                        'unavailable': 'PowerShell not found; background snapshot unavailable\n',
                        'timeout': 'partial\ufffderr\nPowerShell background snapshot timed out after 30 seconds\n',
                        'launch_error': 'PowerShell background snapshot launch failed: fixture launch failure\n',
                        'nonzero_exit': 'outerr\nPowerShell background snapshot exited with code 4\n'}
                    self.assertEqual(log, expected[status])
                    self.assertEqual(background.call_count, 0 if status == 'unavailable' else 1)

    def test_timeout_partial_output_bytes_strings_and_none(self):
        for value, expected in ((b'partial\xff', 'partial\ufffd'), ('partial', 'partial'), (None, '')):
            with self.subTest(value=value):
                self.output = self.tmp / ('partial-' + type(value).__name__)

                def background(command, **kwargs):
                    raise subprocess.TimeoutExpired(command, kwargs['timeout'], output=value, stderr=value)

                self.main('--mode', 'smoke', fake=self.ok, background=background, powershell='powershell')
                self.assertEqual((self.output / 'background.log').read_text(encoding='utf-8'),
                    expected * 2 + '\nPowerShell background snapshot timed out after 30 seconds\n')

    def test_background_cancellation_propagates_before_julia(self):
        for cancellation in (KeyboardInterrupt, SystemExit):
            with self.subTest(cancellation=cancellation):
                self.output = self.tmp / cancellation.__name__
                child = mock.Mock()
                with self.assertRaises(cancellation):
                    self.main(fake=child, background=mock.Mock(side_effect=cancellation), powershell='powershell')
                child.assert_not_called()
                self.assertFalse((self.output / 'processes.json').exists())

    def test_background_artifact_write_failure_propagates(self):
        real_write = Path.write_text
        for name in ('background.log', 'environment.json'):
            with self.subTest(name=name):
                self.output = self.tmp / ('write-' + name)
                child = mock.Mock()

                def fail_write(path, *args, **kwargs):
                    if path.name == name:
                        raise OSError('fixture artifact failure')
                    return real_write(path, *args, **kwargs)

                with mock.patch.object(Path, 'write_text', fail_write), self.assertRaisesRegex(OSError, 'artifact failure'):
                    self.main(fake=child, background=mock.Mock(side_effect=OSError('launch')), powershell='powershell')
                child.assert_not_called()

    def test_background_failures_preserve_strict_julia_outcomes_and_drift(self):
        for status in ('unavailable', 'timeout', 'launch_error', 'nonzero_exit'):
            for mode in ('smoke', 'measure'):
                for scope in ('startup', 'all'):
                    for outcome in ('PASS', 'FAIL', 'TIMEOUT', 'FAIL_OUTPUT', 'drift'):
                        with self.subTest(background=status, mode=mode, scope=scope, outcome=outcome):
                            self.output = self.tmp / f'cross-{status}-{mode}-{scope}-{outcome}'
                            calls = []

                            def child(command, **kwargs):
                                calls.append(kwargs['timeout'])
                                if outcome == 'TIMEOUT':
                                    raise subprocess.TimeoutExpired(command, kwargs['timeout'])
                                if outcome == 'FAIL':
                                    return subprocess.CompletedProcess(command, 3)
                                if outcome == 'FAIL_OUTPUT':
                                    return self.silent(command, **kwargs)
                                if outcome == 'drift':
                                    write(self.project / 'Project.toml', 'changed\n')
                                return self.ok(command, **kwargs)

                            write(self.project / 'Project.toml', 'original\n')
                            with contextlib.ExitStack() as stack:
                                if outcome != 'PASS':
                                    stack.enter_context(self.assertRaisesRegex(RuntimeError, {
                                        'FAIL': 'failed', 'TIMEOUT': 'timed out',
                                        'FAIL_OUTPUT': 'outputs are unusable', 'drift': 'inputs changed'}[outcome]))
                                self.main('--mode', mode, '--scope', scope, '--timeout-seconds', '7', fake=child,
                                          background=self.background(status),
                                          powershell=None if status == 'unavailable' else 'fixture-powershell')
                            self.assertTrue(calls)
                            self.assertEqual(calls, [7.0] * len(calls))
                            self.assertEqual(self.read('processes.json')[-1]['status'],
                                             'PASS' if outcome == 'drift' else outcome)
                            self.assertEqual(self.read('environment.json')['background_status'], status)
                            self.assertEqual(self.read('input-stability.json')['hashes_unchanged'], outcome != 'drift')
                            if outcome == 'drift':
                                self.assertIsNotNone(self.read('input-stability.json')['first_drift'])
                            if outcome != 'PASS':
                                self.assertEqual(len(calls), 2 if outcome == 'FAIL_OUTPUT' and mode == 'measure' and scope == 'all' else 1)

    def read(self, name):
        return json.loads((self.output / name).read_text(encoding="utf-8"))

    def targets(self, command):
        """CSV files a real child would write; the smoke script receives the workload prefix instead."""
        for argument in command:
            if argument.endswith(".csv"):
                yield Path(argument)
            elif argument.endswith("workload-smoke-"):
                for variant in ("plain", "mutable", "typed"):
                    yield Path(argument + variant + ".csv")

    def ok(self, command, **kwargs):
        """Child that exits 0 and writes valid CSVs (none for empty-* probes)."""
        for path in self.targets(command):
            write(path, "case,seconds\nc,0.1\n")
        return subprocess.CompletedProcess(command, 0)

    def silent(self, command, **kwargs):
        """Child that exits 0 but writes no CSV."""
        return subprocess.CompletedProcess(command, 0)

    def reject_timeout(self, token, mode="smoke", scope="startup"):
        argv = ["run_performance_probes.py", "--julia", str(self.julia),
                "--project", str(self.project), "--output", str(self.output),
                "--mode", mode, "--scope", scope, "--timeout-seconds=" + token]
        error = io.StringIO()
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stderr(error), \
                mock.patch.object(Path, "mkdir") as mkdir, \
                mock.patch.object(runner, "digest") as digest, \
                mock.patch.object(runner.shutil, "which") as which, \
                mock.patch.object(runner.subprocess, "run") as child:
            with self.assertRaises(SystemExit) as stopped:
                runner.main()
        self.assertEqual(stopped.exception.code, 2)
        self.assertIn("--timeout-seconds must be positive finite seconds", error.getvalue())
        self.assertNotIn("TIMEOUT", error.getvalue().splitlines()[-1])
        for operation in (mkdir, digest, which, child):
            operation.assert_not_called()

    def test_invalid_timeouts_reject_before_any_output_or_process_work(self):
        for mode in ("smoke", "measure"):
            for scope in ("startup", "all"):
                for token in ("nan", "inf", "-inf", "1e309", "0", "-1"):
                    with self.subTest(mode=mode, scope=scope, token=token):
                        self.output = self.tmp / f"invalid-{mode}-{scope}-{token}"
                        self.reject_timeout(token, mode, scope)
                        self.assertFalse(self.output.exists())

    def test_invalid_timeout_preserves_existing_output_bytes(self):
        write(self.output / "processes.json", '[{"status":"PASS"}]\n')
        write(self.output / "nested/sentinel", "existing output\n")
        before = {p.relative_to(self.output): p.read_bytes()
                  for p in self.output.rglob("*") if p.is_file()}
        self.reject_timeout("nan")
        after = {p.relative_to(self.output): p.read_bytes()
                 for p in self.output.rglob("*") if p.is_file()}
        self.assertEqual(after, before)

    def test_valid_timeouts_reach_every_process_in_every_mode_and_scope(self):
        counts = {("smoke", "startup"): 1, ("smoke", "all"): 1,
                  ("measure", "startup"): 9, ("measure", "all"): 15}
        for (mode, scope), count in counts.items():
            for token, expected in ((None, 1800.0), ("7", 7.0)):
                with self.subTest(mode=mode, scope=scope, timeout=token):
                    self.output = self.tmp / f"valid-{mode}-{scope}-{token}"
                    seen = []

                    def child(command, **kwargs):
                        seen.append(kwargs["timeout"])
                        return self.ok(command, **kwargs)

                    option = [] if token is None else ["--timeout-seconds", token]
                    self.main("--mode", mode, "--scope", scope, *option, fake=child)
                    self.assertEqual(seen, [expected] * count)
                    records = self.read("processes.json")
                    self.assertEqual(len(records), count)
                    for record in records:
                        self.assertEqual(record["status"], "PASS")
                        self.assertEqual(record["exit_code"], 0)
                        self.assertEqual(record["output_problems"], {})
                        self.assertTrue((self.output / record["log"]).is_file())
                        for name in record["expected_outputs"]:
                            self.assertIsNone(runner.output_problem(self.output / name))
                    self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])

    def test_child_boundaries_keep_first_drift_and_failure_evidence(self):
        for change in ("stable", "content", "delete", "restore", "timeout", "fail", "start"):
            with self.subTest(change=change):
                self.output = self.tmp / ("boundary-" + change)
                target = write(self.root / "lib/julia/sys.so", "image\n")
                original = target.read_bytes()
                calls = []
                real_digest, real_write = runner.digest, Path.write_text

                def fingerprint(path):
                    value = real_digest(path)
                    if change == "restore" and path == target and path.read_bytes() != original:
                        target.write_bytes(original)
                    return value

                def save(path, text, *args, **kwargs):
                    result = real_write(path, text, *args, **kwargs)
                    if (change == "start" and path.name == "input-stability.json"
                            and len(calls) == 1 and json.loads(text)["first_drift"] is None):
                        target.write_bytes(b"changed between children\n")
                    return result

                def child(command, **kwargs):
                    calls.append(command)
                    if change == "delete":
                        target.unlink()
                    elif change not in ("stable", "start"):
                        target.write_bytes(b"changed\n")
                    if change == "timeout":
                        raise subprocess.TimeoutExpired(command, kwargs["timeout"])
                    self.ok(command, **kwargs)
                    return subprocess.CompletedProcess(command, 3 if change == "fail" else 0)

                with mock.patch.object(runner, "digest", side_effect=fingerprint), \
                        mock.patch.object(Path, "write_text", save):
                    if change == "stable":
                        self.main(fake=child)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "inputs changed"):
                            self.main(fake=child)
                stability = self.read("input-stability.json")
                self.assertEqual(len(calls), 15 if change == "stable" else 1)
                self.assertEqual(stability["hashes_unchanged"], change == "stable")
                if change != "stable":
                    drift = stability["first_drift"]
                    self.assertEqual(drift["boundary"], "start" if change == "start" else "end")
                    self.assertEqual(drift["child"], "stages-1" if change == "start" else "empty-1")
                    self.assertIn(str(target), drift["paths"])
                    if change == "restore":
                        self.assertEqual(self.read("inputs-after.json")[str(target)], real_digest(target))
                records = self.read("processes.json")
                self.assertEqual(records[0]["status"], "TIMEOUT" if change == "timeout"
                                 else "FAIL" if change == "fail" else "PASS")
                self.assertTrue((self.output / records[0]["log"]).exists())
                self.assertFalse((self.output / "summary.json").exists())

    def test_every_standard_sysimage_is_tracked_and_detected(self):
        for name in runner.SYSIMAGES:
            with self.subTest(name=name):
                image = write(self.root / name, "old\n")
                self.output = self.tmp / ("out-" + Path(name).name)

                def change(command, **kwargs):
                    image.write_text("new\n", encoding="utf-8", newline="\n")
                    return subprocess.CompletedProcess(command, 0)

                with self.assertRaises(RuntimeError):
                    self.main("--mode", "smoke", "--scope", "startup", fake=change)
                self.assertIn(str(image), self.read("inputs-before.json"))
                self.assertFalse(self.read("input-stability.json")["hashes_unchanged"])
                image.unlink()

    def test_stable_inputs_are_reported_unchanged(self):
        write(self.root / "lib/julia/sys.so")
        self.main("--mode", "smoke", "--scope", "startup", fake=self.ok)
        self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])
        before = self.read("inputs-before.json")
        for path in (self.julia, self.root / "share/julia/base/timing.jl",
                     self.project / "Project.toml", self.project / "src/AspectWeaver.jl"):
            self.assertIn(str(path), before)

    def test_absent_manifest_is_null_and_stable_for_smoke_and_measure(self):
        manifest = self.project / "Manifest.toml"
        manifest.unlink()
        for mode, scope in (("smoke", "startup"), ("smoke", "all"),
                            ("measure", "startup"), ("measure", "all")):
            with self.subTest(mode=mode, scope=scope):
                self.output = self.tmp / f"out-absent-{mode}-{scope}"
                self.main("--mode", mode, "--scope", scope, fake=self.ok)
                before = self.read("inputs-before.json")
                after = self.read("inputs-after.json")
                self.assertIsNone(before[str(manifest)])
                self.assertIsNone(after[str(manifest)])
                self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])

    def test_present_manifest_digest_is_preserved(self):
        manifest = self.project / "Manifest.toml"
        expected = hashlib.sha256(manifest.read_bytes()).hexdigest()
        self.main("--mode", "smoke", "--scope", "startup", fake=self.ok)
        self.assertEqual(self.read("inputs-before.json")[str(manifest)], expected)

    def test_manifest_add_delete_and_content_changes_are_drift(self):
        for change in ("add", "delete", "content"):
            with self.subTest(change=change):
                self.output = self.tmp / f"out-drift-{change}"
                manifest = self.project / "Manifest.toml"
                if change == "add":
                    manifest.unlink(missing_ok=True)
                    expected_before = None
                else:
                    write(manifest, "original\n")
                    expected_before = hashlib.sha256(b"original\n").hexdigest()
                expected_after = (None if change == "delete" else
                                  hashlib.sha256(b"added\n" if change == "add" else b"edited\n").hexdigest())

                def mutate(command, **kwargs):
                    if change == "add":
                        write(manifest, "added\n")
                    elif change == "delete":
                        manifest.unlink()
                    else:
                        write(manifest, "edited\n")
                    return self.ok(command, **kwargs)
                with self.assertRaisesRegex(RuntimeError, "inputs changed during run"):
                    self.main("--mode", "smoke", "--scope", "startup", fake=mutate)
                self.assertEqual(self.read("inputs-before.json")[str(manifest)], expected_before)
                self.assertEqual(self.read("inputs-after.json")[str(manifest)], expected_after)
                self.assertFalse(self.read("input-stability.json")["hashes_unchanged"])

    def test_missing_required_project_is_rejected(self):
        (self.project / "Project.toml").unlink()
        with self.assertRaises(FileNotFoundError):
            self.main("--mode", "smoke", "--scope", "startup", fake=self.ok)

    def test_timeout_is_recorded_and_inputs_still_checked(self):
        seen = []

        def hang(command, **kwargs):
            seen.append(kwargs.get("timeout"))
            raise subprocess.TimeoutExpired(command, kwargs["timeout"])

        for mode, scope in (("smoke", "startup"), ("smoke", "all"), ("measure", "all")):
            with self.subTest(mode=mode, scope=scope):
                self.output = self.tmp / f"out-{mode}-{scope}"
                with self.assertRaisesRegex(RuntimeError, "timed out"):
                    self.main("--mode", mode, "--scope", scope, "--timeout-seconds", "7", fake=hang)
                records = self.read("processes.json")
                self.assertEqual(len(records), 1)
                self.assertEqual(records[0]["status"], "TIMEOUT")
                self.assertIsNone(records[0]["exit_code"])
                self.assertTrue((self.output / (records[0]["log"])).exists())
                self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])
        self.assertEqual(seen, [7.0, 7.0, 7.0])

    def test_nonzero_exit_is_recorded_as_fail_and_default_timeout_is_finite(self):
        seen = []

        def fail(command, **kwargs):
            seen.append(kwargs.get("timeout"))
            return subprocess.CompletedProcess(command, 3)

        with self.assertRaisesRegex(RuntimeError, "failed"):
            self.main("--mode", "smoke", "--scope", "startup", fake=fail)
        self.assertEqual(self.read("processes.json")[0]["status"], "FAIL")
        self.assertEqual(seen, [runner.DEFAULT_TIMEOUT_SECONDS])

    def test_success_is_recorded_as_pass(self):
        self.main("--mode", "smoke", "--scope", "startup", fake=self.ok)
        self.assertEqual(self.read("processes.json")[0]["status"], "PASS")

    def test_exit_zero_without_outputs_is_rejected_in_every_scope(self):
        expected = {("smoke", "startup"): ["startup-smoke.csv"],
                    ("smoke", "all"): ["stages-smoke.csv", "workload-smoke-plain.csv",
                                       "workload-smoke-mutable.csv", "workload-smoke-typed.csv"],
                    ("measure", "all"): ["stages-1.csv"],
                    ("measure", "startup"): ["workload-plain-1.csv"]}
        for (mode, scope), names in expected.items():
            with self.subTest(mode=mode, scope=scope):
                self.output = self.tmp / f"out-{mode}-{scope}"
                with self.assertRaisesRegex(RuntimeError, "outputs are unusable"):
                    self.main("--mode", mode, "--scope", scope, fake=self.silent)
                record = self.read("processes.json")[-1]
                self.assertEqual(record["status"], "FAIL_OUTPUT")
                self.assertEqual(record["exit_code"], 0)
                self.assertEqual(record["output_problems"], {name: "missing" for name in names})
                self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])

    def test_each_missing_smoke_output_is_rejected(self):
        for name in ("stages-smoke.csv", "workload-smoke-plain.csv", "workload-smoke-typed.csv"):
            with self.subTest(name=name):
                self.output = self.tmp / f"out-{name}"

                def partial(command, **kwargs):
                    self.ok(command, **kwargs)
                    (self.output / name).unlink()
                    return subprocess.CompletedProcess(command, 0)

                with self.assertRaisesRegex(RuntimeError, "outputs are unusable"):
                    self.main("--mode", "smoke", "--scope", "all", fake=partial)
                self.assertEqual(self.read("processes.json")[0]["output_problems"], {name: "missing"})

    def test_empty_and_header_only_outputs_are_rejected(self):
        for text, reason in (("", "empty"), ("\n \n", "empty"), ("case,seconds\n", "header only"),
                             ("case,seconds", "header only")):
            with self.subTest(text=text):
                self.output = self.tmp / f"out-{reason}-{len(text)}"

                def hollow(command, **kwargs):
                    for path in self.targets(command):
                        write(path, text)
                    return subprocess.CompletedProcess(command, 0)

                with self.assertRaises(RuntimeError):
                    self.main("--mode", "smoke", "--scope", "startup", fake=hollow)
                record = self.read("processes.json")[0]
                self.assertEqual(record["status"], "FAIL_OUTPUT")
                self.assertEqual(record["output_problems"], {"startup-smoke.csv": reason})

    def test_measure_passes_with_outputs_and_empty_probes_need_none(self):
        self.main("--mode", "measure", "--scope", "all", fake=self.ok)
        records = self.read("processes.json")
        self.assertEqual(len(records), 15)
        self.assertTrue(all(record["status"] == "PASS" for record in records))
        for record in records:
            if record["label"].startswith("empty-"):
                self.assertEqual(record["expected_outputs"], [])
            else:
                self.assertEqual(len(record["expected_outputs"]), 1)
                self.assertTrue((self.output / record["expected_outputs"][0]).stat().st_size > 0)
        self.assertTrue(self.read("input-stability.json")["hashes_unchanged"])

    def test_failed_output_check_still_stops_the_run(self):
        calls = []

        def once(command, **kwargs):
            calls.append(command)
            return self.silent(command, **kwargs)

        with self.assertRaises(RuntimeError):
            self.main("--mode", "measure", "--scope", "all", fake=once)
        self.assertEqual(len(calls), 2)

    def test_validation_survives_optimized_python(self):
        result = subprocess.run([sys.executable, "-O", "-c", (
            "import sys; sys.path.insert(0, %r); import run_performance_probes as r, pathlib, tempfile\n"
            "d = pathlib.Path(tempfile.mkdtemp()); print(r.output_problem(d / 'x.csv'))") % str(HERE)],
            capture_output=True, text=True, check=False)
        self.assertEqual(result.stdout.strip(), "missing", result.stderr)


if __name__ == "__main__":
    unittest.main()
