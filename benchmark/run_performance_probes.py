"""Serial fresh-process probes. Run nothing else on the machine meanwhile.

Example: python benchmark/run_performance_probes.py --julia <exe>
  --project <frozen-or-candidate-root> --output <directory> [--mode smoke]
No installation, dependency resolution, configuration, or source instrumentation.
"""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shutil
import subprocess
import time


# Standard sysimage names of every platform; only the files that exist are tracked.
SYSIMAGES = ('lib/julia/sys.dll', 'lib/julia/sys.so', 'lib/julia/sys.dylib')
DEFAULT_TIMEOUT_SECONDS = 1800.0
BACKGROUND_TIMEOUT_SECONDS = 30.0


def digest(path):
    hasher = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(1 << 20):
            hasher.update(chunk)
    return hasher.hexdigest()


def output_problem(path):
    """Why a measurement CSV cannot count as produced, or None. A header-only file holds no
    measurement, so it is rejected like a missing or empty one."""
    if not path.is_file():
        return 'missing'
    with path.open(encoding='utf-8', errors='replace') as stream:
        lines = [line for line in stream if line.strip()]
    if not lines:
        return 'empty'
    return None if len(lines) > 1 else 'header only'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--julia', type=Path, required=True)
    parser.add_argument('--project', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--mode', choices=('smoke', 'measure'), default='measure')
    parser.add_argument('--scope', choices=('all', 'startup'), default='all')
    parser.add_argument('--timeout-seconds', type=float, default=DEFAULT_TIMEOUT_SECONDS,
                        help='positive finite seconds per process (default: 1800); an expired process is killed and recorded as TIMEOUT')
    args = parser.parse_args()
    if not math.isfinite(args.timeout_seconds) or args.timeout_seconds <= 0:
        parser.error('--timeout-seconds must be positive finite seconds')
    project, output, julia = args.project.resolve(), args.output.resolve(), args.julia.resolve(strict=True)
    fixtures = Path(__file__).resolve().parent
    if output.exists() and any(output.iterdir()):
        parser.error(f'output directory is populated; keep prior outputs and choose a new path: {output}')
    output.mkdir(parents=True, exist_ok=True)
    paths = [project/'Project.toml', julia,
             fixtures/'weave_stages.jl', fixtures/'startup_workload.jl', Path(__file__).resolve()]
    manifest = project/'Manifest.toml'
    paths += sorted((project/'src').rglob('*.jl'))
    runtime_root = julia.parent.parent
    for relative in (*SYSIMAGES, 'share/julia/base/timing.jl'):
        path = runtime_root/relative
        if path.exists():
            paths.append(path)

    def inputs():
        result = {str(p): digest(p) for p in paths}
        result[str(manifest)] = digest(manifest) if manifest.is_file() else None
        return result

    def save(name, data):
        (output/name).write_text(json.dumps(data, ensure_ascii=False, indent=2)+'\n', encoding='utf-8', newline='\n')

    before = inputs()
    save('inputs-before.json', before)
    # Read-only observation, never terminate processes or interpret cumulative
    # CPU as instantaneous load. Keep unavailable fields explicit.
    powershell = shutil.which('powershell') or shutil.which('pwsh')
    if powershell:
        try:
            observed = subprocess.run([powershell, '-NoProfile', '-Command',
                'Get-Process | Sort-Object CPU -Descending | Select-Object -First 12 Id,ProcessName,CPU,WorkingSet64 | ConvertTo-Json'],
                capture_output=True, text=True, encoding='utf-8', errors='replace',
                timeout=BACKGROUND_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired as error:
            def partial(value):
                return value.decode('utf-8', errors='replace') if isinstance(value, bytes) else value or ''
            background_log = (partial(error.stdout) + partial(error.stderr)
                              + '\nPowerShell background snapshot timed out after 30 seconds\n')
            background_exit, background_status = None, 'timeout'
        except OSError as error:
            background_log = f'PowerShell background snapshot launch failed: {error}\n'
            background_exit, background_status = None, 'launch_error'
        else:
            background_log, background_exit = observed.stdout+observed.stderr, observed.returncode
            background_status = 'available' if background_exit == 0 else 'nonzero_exit'
            if background_exit != 0:
                background_log += f'\nPowerShell background snapshot exited with code {background_exit}\n'
    else:
        background_log, background_exit = 'PowerShell not found; background snapshot unavailable\n', None
        background_status = 'unavailable'
    (output/'background.log').write_text(background_log, encoding='utf-8', newline='\n')
    save('environment.json', dict(utc=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        project=str(project), fixtures=str(fixtures), julia=str(julia), mode=args.mode, scope=args.scope,
        platform=platform.platform(), processor=platform.processor(), cpu_count=os.cpu_count(),
        julia_threads=os.environ.get('JULIA_NUM_THREADS'), background_exit=background_exit,
        background_status=background_status,
        background_scope='Contextual cumulative CPU/memory snapshot only; does not prove absence of competing load',
        smoke_scope='One already-loaded-package semantic process; smoke timings are not cold-start measurements',
        external_wall_definition='Julia process + script/output; empty process contextual only, never subtracted',
        applicability='Local integer telemetry/capture fixture only; OS cache and package caches are not cleared'))
    common = ['--startup-file=no', '--project='+str(project)]
    records = []
    first_drift = None

    def observe(child, boundary):
        nonlocal first_drift
        observed = {}
        for name in before:
            path = Path(name)
            try:
                observed[name] = digest(path)
            except FileNotFoundError:
                observed[name] = None
            except OSError as exc:
                observed[name] = dict(error=type(exc).__name__, message=str(exc))
        changed = {name: dict(expected=before[name], observed=observed[name])
                   for name in before if before[name] != observed[name]}
        if changed and first_drift is None:
            first_drift = dict(child=child, boundary=boundary, paths=changed)
        save('inputs-after.json', observed)
        save('input-stability.json', dict(hashes_unchanged=first_drift is None, first_drift=first_drift))
        return observed

    def run(label, arguments, outputs=()):
        observe(label, 'start')
        if first_drift:
            raise RuntimeError('measurement inputs changed during run')
        command = [str(julia), *common, *map(str, arguments)]
        started = time.perf_counter()
        timed_out = False
        try:
            with (output/(label+'.log')).open('w', encoding='utf-8', newline='\n') as log:
                try:
                    exit_code = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT,
                                               timeout=args.timeout_seconds).returncode
                except subprocess.TimeoutExpired:
                    timed_out, exit_code = True, None
        finally:
            elapsed = time.perf_counter()-started
            observe(label, 'end')
        problems = {}
        if exit_code == 0:
            problems = {path.name: reason for path in outputs if (reason := output_problem(path))}
        status = 'TIMEOUT' if timed_out else 'FAIL_OUTPUT' if problems else 'PASS' if exit_code == 0 else 'FAIL'
        records.append(dict(label=label, command=command, external_wall_seconds=elapsed,
                            exit_code=exit_code, status=status, log=label+'.log',
                            expected_outputs=[path.name for path in outputs], output_problems=problems))
        save('processes.json', records)
        if first_drift:
            raise RuntimeError('measurement inputs changed during run')
        if timed_out:
            raise RuntimeError(f'{label} timed out after {args.timeout_seconds} seconds; see {output/(label+".log")}')
        if exit_code:
            raise RuntimeError(f'{label} failed ({exit_code}); see {output/(label+".log")}')
        if problems:
            raise RuntimeError(f'{label} exited 0 but its outputs are unusable {problems}; see {output/(label+".log")}')

    try:
        if args.mode == 'smoke':
            if args.scope == 'startup':
                run('startup-smoke', [fixtures/'startup_workload.jl', output/'startup-smoke.csv', 'mutable', '--smoke'],
                    [output/'startup-smoke.csv'])
                return
            smoke = output/'smoke.jl'
            smoke.write_text('include(ARGS[1]); run_stages(ARGS[2];samples=1,warmup=1,smoke=true); '
                'include(ARGS[3]); for v in ("plain","mutable","typed"); '
                'run_workload(ARGS[4]*v*".csv",v;smoke=true); end\n', encoding='utf-8', newline='\n')
            run('smoke', [smoke, fixtures/'weave_stages.jl', output/'stages-smoke.csv',
                          fixtures/'startup_workload.jl', str(output/'workload-smoke-')],
                [output/'stages-smoke.csv', *(output/f'workload-smoke-{v}.csv' for v in ('plain', 'mutable', 'typed'))])
        else:
            orders = [('plain','mutable','typed'), ('mutable','typed','plain'), ('typed','plain','mutable')]
            for process, variants in enumerate(orders, 1):
                if args.scope == 'all':
                    run(f'empty-{process}', ['-e', 'nothing'])
                    run(f'stages-{process}', [fixtures/'weave_stages.jl', output/f'stages-{process}.csv'],
                        [output/f'stages-{process}.csv'])
                for variant in variants:
                    run(f'workload-{variant}-{process}', [fixtures/'startup_workload.jl', output/f'workload-{variant}-{process}.csv', variant],
                        [output/f'workload-{variant}-{process}.csv'])
    finally:
        observe(records[-1]['label'] if records else None, 'final')
        if first_drift:
            raise RuntimeError('measurement inputs changed during run')


if __name__ == '__main__':
    main()
