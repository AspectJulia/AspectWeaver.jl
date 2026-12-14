"""Regression checks for sysimage resolution in run_startup_weave.py.

Windows, Linux and macOS layouts are simulated in temporary directories, so
the checks run on any OS and never start Julia.
"""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = spec_from_file_location("run_startup_weave", HERE / "run_startup_weave.py")
runner = module_from_spec(spec)
spec.loader.exec_module(runner)

LAYOUTS = {"Windows": ("julia.exe", "sys.dll"), "Linux": ("julia", "sys.so"),
           "Darwin": ("julia", "sys.dylib")}


def write(path, text="x\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


HEADER = "mode,phase,sample,seconds,bytes,allocations,gctime,compile_seconds,recompile_seconds,count,checksum,pid"


def row(seconds):
    return "plain,run,1,%s,NA,NA,NA,NA,NA,0,na,1" % seconds


GOOD = HEADER + "\n" + row("0.5") + "\n"


def write_measurement(command, seconds="0.5"):
    return write(Path(command[5]), HEADER + "\n" +
                 row(seconds).replace("plain,", command[6] + ",", 1) + "\n")


class SysimageTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="g114-")).resolve()
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.project = self.tmp / "project"
        write(self.project / "src/AspectWeaver.jl", "module AspectWeaver end\n")
        write(self.project / "Project.toml")
        write(self.project / "Manifest.toml")
        self.launches = []
        for name in ("run", "Popen", "call", "check_call", "check_output"):
            patcher = mock.patch.object(subprocess, name, side_effect=self.launch)
            patcher.start()
            self.addCleanup(patcher.stop)

    def launch(self, *args, **kwargs):
        self.launches.append(args)
        raise AssertionError("Julia must not be started")

    def install(self, system, sysimage=True):
        exe, image = LAYOUTS[system]
        root = self.tmp / ("julia-" + system)
        julia = write(root / "bin" / exe, "launcher\n")
        write(root / "share/julia/base/timing.jl")
        if sysimage:
            write(root / "lib/julia" / image, "image-" + system + "\n")
        return julia, root / "lib/julia" / image

    def run_main(self, system, *argv, stderr=None):
        stdout, stderr = io.StringIO(), stderr or io.StringIO()
        with mock.patch.object(sys, "argv", ["run_startup_weave.py", *argv]), \
                mock.patch.object(runner.platform, "system", return_value=system), \
                mock.patch.object(runner.platform, "platform", return_value=system), \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            runner.main()
        return stdout.getvalue(), stderr.getvalue()

    def prepare(self, system, julia, output, *extra, stderr=None):
        return self.run_main(system, "--julia", str(julia), "--project", str(self.project),
                             "--output", str(output), "--prepare-only", *extra, stderr=stderr)

    def assert_frozen_with(self, output, sysimage):
        packet = json.loads((output / "freeze.json").read_text(encoding="utf-8"))
        sysimage = str(sysimage.resolve())
        self.assertEqual(packet["sysimage"], sysimage)
        self.assertIn(sysimage, packet["frozen_hashes"])
        self.assertEqual(packet["frozen_hashes"][sysimage], runner.sha(Path(sysimage)))
        self.assertEqual(len(packet["commands"]), 15)
        for record in packet["commands"]:
            flags = [arg for arg in record["command"] if arg.startswith(("-J", "--sysimage"))]
            self.assertEqual(flags, ["--sysimage=" + sysimage], record["label"])
        return packet

    def test_prepared_deadlines_reach_every_subprocess(self):
        for option, expected in ((None, 180), ("240", 240), ("2700", 2700), ("0.125", 0.125)):
            with self.subTest(option=option):
                julia, _ = self.install("Linux")
                output = self.tmp / ("deadline-" + str(option))
                extra = () if option is None else ("--process-timeout-seconds", option)
                self.prepare("Linux", julia, output, *extra)
                packet = json.loads((output / "freeze.json").read_text(encoding="utf-8"))
                self.assertEqual(packet["process_timeout_seconds"], expected)
                self.assertEqual(len(packet["commands"]), 15)
                self.assertEqual([r["timeout_seconds"] for r in packet["commands"]], [expected] * 15)

                def fake(command, **kwargs):
                    self.assertEqual(kwargs["timeout"], expected)
                    write_measurement(command)
                    return subprocess.CompletedProcess(command, 0)

                with mock.patch.object(runner.subprocess, "run", side_effect=fake) as child:
                    self.run_main(*self.execute_args(julia, output))
                self.assertEqual(child.call_count, 15)
                self.assertTrue(json.loads((output / "execution.json").read_text())["all_processes_passed"])

    def test_invalid_cli_deadlines_fail_before_output(self):
        julia, _ = self.install("Linux")
        for index, value in enumerate(("0", "-1", "nan", "inf", "-inf", "2700.1", "1e309",
                                       "true", "null", "abc", "")):
            with self.subTest(value=value):
                output = self.tmp / ("invalid-" + str(index))
                with self.assertRaises(SystemExit):
                    self.prepare("Linux", julia, output, "--process-timeout-seconds=" + value)
                self.assertFalse(output.exists())
        self.assertEqual(self.launches, [])

    def test_malformed_frozen_deadlines_reject_without_mutation(self):
        julia, _ = self.install("Linux")
        values = (None, True, False, "180", "abc", [], {}, 0, -1, 2701,
                  float("nan"), float("inf"), float("-inf"), 10 ** 400)
        for index, value in enumerate(values):
            with self.subTest(value=value):
                output = self.tmp / ("malformed-" + str(index))
                self.prepare("Linux", julia, output)
                path = output / "freeze.json"
                packet = json.loads(path.read_text(encoding="utf-8"))
                packet["process_timeout_seconds"] = value
                runner.save(path, packet)
                before = runner.hashes(sorted(p for p in output.rglob("*") if p.is_file()))
                with self.assertRaisesRegex(RuntimeError, "invalid frozen process_timeout_seconds"):
                    self.run_main(*self.execute_args(julia, output))
                self.assertEqual(before, runner.hashes(sorted(p for p in output.rglob("*") if p.is_file())))
        self.assertEqual(self.launches, [])

    def test_execute_rejects_explicit_deadline_even_when_matching(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        before = runner.hashes(sorted(p for p in output.rglob("*") if p.is_file()))
        for value in ("180", "240", "0.5"):
            with self.subTest(value=value):
                with self.assertRaises(SystemExit):
                    self.run_main(*self.execute_args(julia, output), "--process-timeout-seconds", value)
                self.assertEqual(before, runner.hashes(sorted(p for p in output.rglob("*") if p.is_file())))
        self.assertEqual(self.launches, [])

    def test_canonical_and_command_deadlines_must_match(self):
        julia, _ = self.install("Linux")
        for edit in ("canonical", "command", "boolean-command"):
            with self.subTest(edit=edit):
                output = self.tmp / edit
                self.prepare("Linux", julia, output)
                path = output / "freeze.json"
                packet = json.loads(path.read_text(encoding="utf-8"))
                if edit == "canonical":
                    packet["process_timeout_seconds"] = 240
                elif edit == "command":
                    packet["commands"][7]["timeout_seconds"] = 240
                else:
                    packet["process_timeout_seconds"] = 1
                    for record in packet["commands"]:
                        record["timeout_seconds"] = True
                runner.save(path, packet)
                with self.assertRaisesRegex(RuntimeError, "command plan"):
                    self.run_main(*self.execute_args(julia, output))
                self.assertFalse((output / "processes.json").exists())
        self.assertEqual(self.launches, [])

    def test_missing_setting_defaults_only_for_matching_180_commands(self):
        julia, _ = self.install("Linux")
        for seconds in (180, 240):
            with self.subTest(seconds=seconds):
                output = self.tmp / str(seconds)
                self.prepare("Linux", julia, output, "--process-timeout-seconds", str(seconds))
                path = output / "freeze.json"
                packet = json.loads(path.read_text(encoding="utf-8"))
                del packet["process_timeout_seconds"]
                runner.save(path, packet)

                def fake(command, **kwargs):
                    self.assertEqual(kwargs["timeout"], 180)
                    write_measurement(command)
                    return subprocess.CompletedProcess(command, 0)

                with mock.patch.object(runner.subprocess, "run", side_effect=fake) as child:
                    if seconds == 180:
                        self.run_main(*self.execute_args(julia, output))
                        self.assertEqual(child.call_count, 15)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "command plan"):
                            self.run_main(*self.execute_args(julia, output))
                        child.assert_not_called()
                        self.assertFalse((output / "processes.json").exists())

    def test_missing_setting_still_rejects_different_historical_runner(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        path = output / "freeze.json"
        packet = json.loads(path.read_text(encoding="utf-8"))
        del packet["process_timeout_seconds"]
        frozen = output / "inputs/benchmark/run_startup_weave.py"
        write(frozen, "# historical runner fixture\n")
        packet["frozen_hashes"][str(frozen)] = runner.sha(frozen)
        runner.save(path, packet)
        with self.assertRaisesRegex(RuntimeError, "running runner differs"):
            self.run_main(*self.execute_args(julia, output))
        self.assertEqual(self.launches, [])
        self.assertFalse((output / "processes.json").exists())

    def test_frozen_source_hash_mismatch_rejects_before_launch(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        write(output / "inputs/src/AspectWeaver.jl", "# changed source\n")
        with self.assertRaisesRegex(RuntimeError, "frozen packet drifted"):
            self.run_main(*self.execute_args(julia, output))
        self.assertEqual(self.launches, [])
        self.assertFalse((output / "processes.json").exists())

    def test_timeout_keeps_failure_evidence_without_input_drift(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output, "--process-timeout-seconds", "0.125")

        def timeout(command, **kwargs):
            self.assertEqual(kwargs["timeout"], 0.125)
            raise subprocess.TimeoutExpired(command, kwargs["timeout"])

        with mock.patch.object(runner.subprocess, "run", side_effect=timeout) as child:
            with self.assertRaises(subprocess.TimeoutExpired):
                self.run_main(*self.execute_args(julia, output))
        self.assertEqual(child.call_count, 1)
        records = json.loads((output / "processes.json").read_text())
        self.assertEqual(records[0]["outcome"], "TIMEOUT")
        self.assertIsNone(records[0]["exit_code"])
        self.assertTrue(Path(records[0]["log"]).is_file())
        self.assertFalse(json.loads((output / "execution.json").read_text())["all_processes_passed"])
        self.assertTrue(json.loads((output / "input-stability.json").read_text())["hashes_unchanged"])
        self.assertFalse((output / "summary.json").exists())

    def test_total_time_is_checked_after_first_job(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output, "--process-timeout-seconds", "2700")
        clock = [0.0]

        def fake(command, **kwargs):
            self.assertEqual(kwargs["timeout"], 2700)
            write_measurement(command)
            clock[0] = 2701.0
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.object(runner.subprocess, "run", side_effect=fake) as child, \
                mock.patch.object(runner.time, "perf_counter", side_effect=lambda: clock[0]):
            with self.assertRaisesRegex(RuntimeError, "bounded total elapsed time exceeded"):
                self.run_main(*self.execute_args(julia, output))
        self.assertEqual(child.call_count, 1)
        self.assertFalse(json.loads((output / "execution.json").read_text())["all_processes_passed"])
        self.assertFalse((output / "summary.json").exists())

    def test_standard_layout_per_os(self):
        for system in LAYOUTS:
            with self.subTest(system=system):
                julia, image = self.install(system)
                output = self.tmp / ("out-" + system)
                self.prepare(system, julia, output)
                self.assert_frozen_with(output, image)
        self.assertEqual(self.launches, [])

    def test_other_os_image_is_not_used(self):
        julia, _ = self.install("Linux", sysimage=False)
        write(julia.parent.parent / "lib/julia/sys.dll")
        output = self.tmp / "out"
        with self.assertRaises(SystemExit):
            self.prepare("Linux", julia, output)
        self.assertFalse(output.exists())

    def test_explicit_sysimage_is_hashed_and_used(self):
        julia, _ = self.install("Linux", sysimage=False)
        custom = write(self.tmp / "images/custom.so", "custom\n")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output, "--sysimage", str(custom))
        self.assert_frozen_with(output, custom)
        self.assertEqual(self.launches, [])

    def test_explicit_sysimage_overrides_standard(self):
        julia, standard = self.install("Windows")
        custom = write(self.tmp / "images/custom.dll", "custom\n")
        output = self.tmp / "out"
        self.prepare("Windows", julia, output, "--sysimage", str(custom))
        packet = self.assert_frozen_with(output, custom)
        self.assertNotIn(str(standard.resolve()), packet["frozen_hashes"])

    def test_missing_sysimage_fails_before_output_and_rerun_succeeds(self):
        for system in LAYOUTS:
            with self.subTest(system=system):
                julia, image = self.install(system, sysimage=False)
                output = self.tmp / ("out-" + system)
                with self.assertRaises(SystemExit):
                    self.prepare(system, julia, output)
                self.assertFalse(output.exists())
                write(image)
                self.prepare(system, julia, output)
                self.assert_frozen_with(output, image)
        self.assertEqual(self.launches, [])

    def test_missing_sysimage_error_names_candidates_and_option(self):
        julia, image = self.install("Darwin", sysimage=False)
        output = self.tmp / "out"
        stderr = io.StringIO()
        with self.assertRaises(SystemExit):
            self.prepare("Darwin", julia, output, stderr=stderr)
        self.assertIn(str(image), stderr.getvalue())
        self.assertIn("--sysimage", stderr.getvalue())

    def test_missing_explicit_sysimage_fails_before_output(self):
        julia, _ = self.install("Windows")
        output = self.tmp / "out"
        with self.assertRaises(SystemExit):
            self.prepare("Windows", julia, output, "--sysimage", str(self.tmp / "absent.dll"))
        self.assertFalse(output.exists())

    def test_unknown_os_requires_explicit_sysimage(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        with self.assertRaises(SystemExit):
            self.prepare("FreeBSD", julia, output)
        self.assertFalse(output.exists())
        custom = write(self.tmp / "images/custom.so")
        self.prepare("FreeBSD", julia, output, "--sysimage", str(custom))
        self.assert_frozen_with(output, custom)

    def test_missing_timing_fails_before_output(self):
        julia, _ = self.install("Linux")
        (julia.parent.parent / "share/julia/base/timing.jl").unlink()
        output = self.tmp / "out"
        with self.assertRaises(SystemExit):
            self.prepare("Linux", julia, output)
        self.assertFalse(output.exists())

    def test_execute_rejects_command_without_recorded_sysimage(self):
        julia, image = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        path = output / "freeze.json"
        packet = json.loads(path.read_text(encoding="utf-8"))
        packet["commands"][3]["command"] = [arg for arg in packet["commands"][3]["command"]
                                            if not arg.startswith("--sysimage")]
        runner.save(path, packet)
        with self.assertRaises(RuntimeError):
            self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                          "--output", str(output), "--execute-frozen")
        self.assertEqual(self.launches, [])
        self.assertFalse((output / "processes.json").exists())

    def test_execute_rejects_incomplete_or_altered_plan_before_any_launch(self):
        def empty(commands):
            commands.clear()

        def drop_one(commands):
            commands.pop()

        def duplicate_label(commands):
            commands[1]["label"] = commands[0]["label"]

        def redirect_output(commands):
            commands[0]["command"][5] = str(self.tmp / "elsewhere.csv")

        for edit in (empty, drop_one, duplicate_label, redirect_output):
            with self.subTest(edit=edit.__name__):
                julia, _ = self.install("Linux")
                output = self.tmp / ("out-" + edit.__name__)
                self.prepare("Linux", julia, output)
                path = output / "freeze.json"
                packet = json.loads(path.read_text(encoding="utf-8"))
                edit(packet["commands"])
                runner.save(path, packet)
                with self.assertRaisesRegex(RuntimeError, "command plan"):
                    self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                                  "--output", str(output), "--execute-frozen")
                self.assertEqual(self.launches, [])
                self.assertFalse((output / "processes.json").exists())

    def test_failed_process_ends_with_error_and_keeps_evidence(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        results = iter([0, 0, 1])

        def fake(command, **kwargs):
            write_measurement(command)
            return subprocess.CompletedProcess(command, next(results))

        with mock.patch.object(runner.subprocess, "run", side_effect=fake):
            with self.assertRaises(RuntimeError):
                self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                              "--output", str(output), "--execute-frozen")
        record = json.loads((output / "execution.json").read_text(encoding="utf-8"))
        self.assertFalse(record["all_processes_passed"])

    def execute_args(self, julia, output):
        return ("Linux", "--julia", str(julia), "--project", str(self.project),
                "--output", str(output), "--execute-frozen")

    def test_child_boundaries_keep_first_drift_and_failure_evidence(self):
        for change in ("stable", "content", "delete", "restore", "timeout", "fail", "start"):
            with self.subTest(change=change):
                julia, target = self.install("Linux")
                output = self.tmp / ("boundary-" + change)
                self.prepare("Linux", julia, output)
                original = target.read_bytes()
                calls = []
                real_sha, real_save = runner.sha, runner.save

                def fingerprint(path):
                    value = real_sha(path)
                    if change == "restore" and path == target and path.read_bytes() != original:
                        target.write_bytes(original)
                    return value

                def save(path, value):
                    real_save(path, value)
                    if (change == "start" and path.name == "input-stability.json"
                            and len(calls) == 1 and value["first_drift"] is None):
                        target.write_bytes(b"changed between children\n")

                def child(command, **kwargs):
                    calls.append(command)
                    write_measurement(command)
                    if change == "delete":
                        target.unlink()
                    elif change not in ("stable", "start"):
                        target.write_bytes(b"changed\n")
                    if change == "timeout":
                        raise subprocess.TimeoutExpired(command, kwargs["timeout"])
                    return subprocess.CompletedProcess(command, 3 if change == "fail" else 0)

                with mock.patch.object(runner.subprocess, "run", side_effect=child), \
                        mock.patch.object(runner, "sha", side_effect=fingerprint), \
                        mock.patch.object(runner, "save", side_effect=save):
                    if change == "stable":
                        self.run_main(*self.execute_args(julia, output))
                    else:
                        with self.assertRaisesRegex(RuntimeError, "input drifted"):
                            self.run_main(*self.execute_args(julia, output))
                stability = json.loads((output / "input-stability.json").read_text())
                self.assertEqual(len(calls), 15 if change == "stable" else 1)
                self.assertEqual(stability["hashes_unchanged"], change == "stable")
                self.assertEqual((output / "summary.json").exists(), change == "stable")
                execution = json.loads((output / "execution.json").read_text())
                self.assertEqual(execution["all_processes_passed"], change == "stable")
                if change != "stable":
                    drift = stability["first_drift"]
                    self.assertEqual(drift["boundary"], "start" if change == "start" else "end")
                    self.assertEqual(drift["child"], "mutable-1" if change == "start" else "plain-1")
                    self.assertIn(str(target), drift["paths"])
                    if change == "restore":
                        self.assertEqual(stability["after"][str(target)], real_sha(target))
                records = json.loads((output / "processes.json").read_text())
                self.assertEqual(records[0]["outcome"], "TIMEOUT" if change == "timeout"
                                 else "FAIL" if change == "fail" else "PASS")
                self.assertTrue(Path(records[0]["log"]).exists())

    def test_execute_rejects_running_runner_that_differs_from_frozen_copy(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        other = write(self.tmp / "other_runner.py", "# changed runner\n")
        with mock.patch.object(runner, "running_runner", return_value=other), \
                mock.patch.object(runner.subprocess, "run", side_effect=self.launch):
            with self.assertRaisesRegex(RuntimeError, "running runner differs from the frozen runner") as ctx:
                self.run_main(*self.execute_args(julia, output))
        self.assertIn(str(other), str(ctx.exception))
        self.assertIn(str(output / "inputs" / "benchmark" / "run_startup_weave.py"), str(ctx.exception))
        self.assertEqual(self.launches, [])
        self.assertFalse((output / "processes.json").exists())

    def test_execute_accepts_identical_running_runner(self):
        started = self.execute_after_prepare({}, {})
        self.assertEqual(len(started), 15)

    def test_tampered_frozen_runner_keeps_frozen_packet_diagnostic(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        with (output / "inputs/benchmark/run_startup_weave.py").open("a", encoding="utf-8", newline="\n") as f:
            f.write("# tampered\n")
        with self.assertRaisesRegex(RuntimeError, "frozen packet drifted"):
            self.run_main(*self.execute_args(julia, output))
        self.assertEqual(self.launches, [])
        self.assertFalse((output / "processes.json").exists())

    def execute_after_prepare(self, prepared, current):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        keys = runner.ENVIRONMENT_KEYS
        with mock.patch.dict(os.environ):
            for key in keys:
                os.environ.pop(key, None)
            os.environ.update(prepared)
            self.prepare("Linux", julia, output)
        started = []

        def fake(command, **kwargs):
            started.append(command)
            write_measurement(command)
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.dict(os.environ), mock.patch.object(runner.subprocess, "run", side_effect=fake):
            for key in keys:
                os.environ.pop(key, None)
            os.environ.update(current)
            try:
                self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                              "--output", str(output), "--execute-frozen")
            finally:
                self.execution = output
        return started

    def test_execute_rejects_changed_environment_before_any_launch(self):
        cases = [({"JULIA_NUM_THREADS": "1"}, {"JULIA_NUM_THREADS": "8"}),
                 ({"JULIA_CPU_TARGET": "native"}, {"JULIA_CPU_TARGET": "generic"}),
                 ({}, {"JULIA_DEPOT_PATH": "/other"}),
                 ({"JULIA_DEPOT_PATH": "/depot"}, {}),
                 ({}, {"JULIA_NUM_THREADS": ""})]
        for prepared, current in cases:
            with self.subTest(prepared=prepared, current=current):
                with self.assertRaises(RuntimeError):
                    self.execute_after_prepare(prepared, current)
                self.assertFalse((self.execution / "processes.json").exists())
                shutil.rmtree(self.execution)

    def test_execute_runs_all_processes_in_the_prepared_environment(self):
        for env in ({}, {"JULIA_NUM_THREADS": "2", "JULIA_CPU_TARGET": "native"}):
            with self.subTest(env=env):
                started = self.execute_after_prepare(env, env)
                self.assertEqual(len(started), 15)
                record = json.loads((self.execution / "execution.json").read_text(encoding="utf-8"))
                self.assertTrue(record["all_processes_passed"])
                self.assertEqual(record["environment"], {k: env.get(k) for k in runner.ENVIRONMENT_KEYS})
                shutil.rmtree(self.execution)

    def test_total_time_limit_after_last_process_is_not_a_pass(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        clock = [0.0]
        count = [0]

        def fake(command, **kwargs):
            write_measurement(command)
            count[0] += 1
            clock[0] += 2701 if count[0] == 15 else 1
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.object(runner.subprocess, "run", side_effect=fake),                 mock.patch.object(runner.time, "perf_counter", side_effect=lambda: clock[0]):
            with self.assertRaisesRegex(RuntimeError, "bounded total elapsed time exceeded"):
                self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                              "--output", str(output), "--execute-frozen")
        self.assertEqual(count[0], 15)
        self.assertFalse((output / "summary.json").exists())
        record = json.loads((output / "execution.json").read_text(encoding="utf-8"))
        self.assertFalse(record["all_processes_passed"])

    def test_zero_exit_without_valid_csv_is_not_a_pass(self):
        head = HEADER + "\n"
        for body in (None, "", head, head + row("nan") + "\n", head + row("-1") + "\n",
                     head + row("inf") + "\n", head + row("abc") + "\n",
                     head + "plain,package_load,1,0.5\n", "mode,phase\nplain,x\n", "foo\nbar\n",
                     head + row("0.5") + ",extra\n"):
            with self.subTest(body=body):
                path = self.tmp / "m.csv"
                path.unlink(missing_ok=True)
                if body is not None:
                    write(path, body)
                self.assertIsNotNone(runner.output_problem(path))
        write(self.tmp / "ok.csv", HEADER + "\n" + row("0") + "\n")
        self.assertIsNone(runner.output_problem(self.tmp / "ok.csv"))

    def test_execute_fails_when_a_process_writes_no_csv(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)
        fake = lambda command, **kw: subprocess.CompletedProcess(command, 0)
        with mock.patch.object(runner.subprocess, "run", side_effect=fake):
            with self.assertRaises(RuntimeError):
                self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                              "--output", str(output), "--execute-frozen")
        first = json.loads((output / "processes.json").read_text(encoding="utf-8"))[0]
        self.assertEqual(first["outcome"], "FAIL_OUTPUT")
        record = json.loads((output / "execution.json").read_text(encoding="utf-8"))
        self.assertFalse(record["all_processes_passed"])

    def test_failed_runs_leave_no_summary(self):
        def run(fake):
            julia, _ = self.install("Linux")
            output = self.tmp / "out"
            self.prepare("Linux", julia, output)
            with mock.patch.object(runner.subprocess, "run", side_effect=fake):
                with self.assertRaises(RuntimeError) as caught:
                    self.run_main("Linux", "--julia", str(julia), "--project", str(self.project),
                                  "--output", str(output), "--execute-frozen")
            self.assertFalse((output / "summary.json").exists())
            return output, str(caught.exception)

        results = iter([0, 0, 1])

        def later_failure(command, **kwargs):
            write_measurement(command)
            return subprocess.CompletedProcess(command, next(results))

        run(later_failure)
        shutil.rmtree(self.tmp / "out")
        run(lambda command, **kw: subprocess.CompletedProcess(command, 0))
        shutil.rmtree(self.tmp / "out")

        def nan_csv(command, **kwargs):
            write(Path(command[5]), HEADER + "\n" + row("nan") + "\n")
            return subprocess.CompletedProcess(command, 0)

        output, message = run(nan_csv)
        self.assertIn("process failed", message)
        first = json.loads((output / "processes.json").read_text(encoding="utf-8"))[0]
        self.assertEqual(first["outcome"], "FAIL_OUTPUT")

    def test_summarize_rejects_invalid_metrics(self):
        plan = [{"command": [None] * 5 + [str(self.tmp / "a.csv"), "plain"]}]
        for value in ("nan", "inf", "-1", "abc"):
            with self.subTest(value=value):
                write(self.tmp / "a.csv", HEADER + "\n" + row(value) + "\n")
                with self.assertRaises(ValueError):
                    runner.summarize(self.tmp, plan)
        write(self.tmp / "a.csv", HEADER + "\n" + row("NA") + "\n")
        runner.summarize(self.tmp, plan)

    def summary_fixture(self, name="summary", stages=True):
        output = self.tmp / name
        output.mkdir()
        plan = runner.planned_commands(Path("julia"), "image", output / "inputs", output, 5, 2, 3)
        runner.save(output / "freeze.json", {"commands": plan})
        for record in plan:
            self.write_summary_measurement(record["command"], stages)
        return output

    def write_summary_measurement(self, command, stages=True):
        repetition = int(Path(command[5]).stem.rsplit("-", 1)[1])
        write_measurement(command, str((1, 3, 5)[repetition - 1]))
        if stages and command[6] == "whole":
            write(Path(command[5] + ".stages.csv"),
                  "case,probe,sample,seconds,bytes,allocations,gctime,input_nodes,result_count,pid\n"
                  f"large,prepare_ast,1,{repetition},0,0,0,1000,1,1\n"
                  f"large,prepare_ast,2,{repetition + 2},0,0,0,1000,1,1\n")

    def assert_summary_groups(self, output, stages=True):
        report = json.loads((output / "summary.json").read_text(encoding="utf-8"))
        self.assertEqual(len(report), 6 if stages else 5)
        for mode in runner.MODES:
            group = next(r for r in report if (r["mode"], r["phase"]) == (mode, "run"))
            self.assertEqual(group["process_files"], [f"{mode}-{i}.csv" for i in (1, 2, 3)])
            self.assertEqual(group["metrics"]["seconds"]["process_count"], 3)
            self.assertEqual(group["metrics"]["seconds"]["median_of_process_medians"], 3)
        if stages:
            group = next(r for r in report if r["mode"] == "large")
            self.assertEqual(group["phase"], "prepare_ast")
            self.assertEqual(group["process_files"], [f"whole-{i}.csv.stages.csv" for i in (1, 2, 3)])
            self.assertEqual(group["metrics"]["seconds"]["process_medians"], [2, 3, 4])
            self.assertEqual(group["metrics"]["seconds"]["process_count"], 3)
            self.assertEqual(group["metrics"]["seconds"]["sample_count"], 6)
            self.assertEqual(group["metrics"]["seconds"]["median_of_process_medians"], 3)
            self.assertIsNone(group["metrics"]["compile_seconds"])

    def test_summarize_preserves_planned_main_and_optional_whole_stages(self):
        for stages in (True, False):
            with self.subTest(stages=stages):
                output = self.summary_fixture(str(stages), stages)
                runner.summarize(output)
                self.assert_summary_groups(output, stages)

    def test_summarize_rejects_stray_even_with_identical_values(self):
        for value in ("100", "1"):
            with self.subTest(value=value):
                output = self.summary_fixture(value)
                write(output / "stray.csv", HEADER + "\n" + row(value) + "\n")
                with self.assertRaisesRegex(ValueError, "unexpected measurement CSV: stray.csv"):
                    runner.summarize(output)
                self.assertFalse((output / "summary.json").exists())

    def test_summarize_rejects_stage_companion_for_non_whole(self):
        output = self.summary_fixture()
        write(output / "plain-1.csv.stages.csv", GOOD)
        with self.assertRaisesRegex(ValueError, "unexpected measurement CSV: plain-1.csv.stages.csv"):
            runner.summarize(output)
        self.assertFalse((output / "summary.json").exists())

    def test_summarize_rejects_missing_main_and_wrong_mode(self):
        for problem in ("missing", "wrong-mode"):
            with self.subTest(problem=problem):
                output = self.summary_fixture(problem)
                path = output / "typed-2.csv"
                if problem == "missing":
                    path.unlink()
                else:
                    write(path, GOOD)
                with self.assertRaisesRegex(ValueError, "invalid planned measurement CSV typed-2.csv"):
                    runner.summarize(output)
                self.assertFalse((output / "summary.json").exists())

    def test_execute_preserves_planned_main_and_whole_stages(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)

        def fake(command, **kwargs):
            self.write_summary_measurement(command)
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.object(runner.subprocess, "run", side_effect=fake) as child:
            self.run_main(*self.execute_args(julia, output))
        self.assertEqual(child.call_count, 15)
        self.assert_summary_groups(output)

    def test_execute_rejects_stray_even_with_identical_values(self):
        for value in ("100", "1"):
            with self.subTest(value=value):
                julia, _ = self.install("Linux")
                output = self.tmp / ("out-" + value)
                self.prepare("Linux", julia, output)

                def fake(command, **kwargs):
                    self.write_summary_measurement(command)
                    write(output / "stray.csv", HEADER + "\n" + row(value) + "\n")
                    return subprocess.CompletedProcess(command, 0)

                with mock.patch.object(runner.subprocess, "run", side_effect=fake) as child:
                    with self.assertRaisesRegex(ValueError, "unexpected measurement CSV: stray.csv"):
                        self.run_main(*self.execute_args(julia, output))
                self.assertEqual(child.call_count, 15)
                self.assertFalse((output / "summary.json").exists())
                records = json.loads((output / "processes.json").read_text(encoding="utf-8"))
                self.assertEqual(len(records), 15)
                self.assertTrue(all(r["outcome"] == "PASS" for r in records))
                self.assertTrue((output / "input-stability.json").exists())

    def test_execute_rejects_wrong_planned_mode(self):
        julia, _ = self.install("Linux")
        output = self.tmp / "out"
        self.prepare("Linux", julia, output)

        def fake(command, **kwargs):
            write(Path(command[5]), GOOD.replace("plain,", "typed,", 1))
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.object(runner.subprocess, "run", side_effect=fake):
            with self.assertRaisesRegex(RuntimeError, "process failed"):
                self.run_main(*self.execute_args(julia, output))
        records = json.loads((output / "processes.json").read_text(encoding="utf-8"))
        self.assertEqual(records[0]["outcome"], "FAIL_OUTPUT")
        self.assertIn("differs from planned mode", records[0]["output_problem"])
        self.assertFalse((output / "summary.json").exists())


if __name__ == "__main__":
    unittest.main()
