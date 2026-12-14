"""Build the English or Japanese PDF from the public Documenter navigation (no installs)."""
from __future__ import annotations

import argparse
from bisect import bisect_right
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time
import unicodedata
import uuid
from urllib.parse import quote, unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
PFPDF_VERSION = '0.7.0'
PFPDF = f'@pfnet-research/pfpdf@{PFPDF_VERSION}'
PFPDF_TEMPLATE = Path('docs/pdf/carmine-technical')
MERMAID_SHA256 = '18327bef70d96fb505fe7287d9f6a7362ebf07ff6576ddfaffb1a06f3e1a2954'
APPENDICES = ('development',)
# Each language has a directory under docs/src with the same page names. The Japanese
# pages (`ja/`) are the canonical source; the other languages are translations.
LANGUAGES = {'en': {'label': 'English', 'title': 'AspectWeaver.jl documentation', 'lang': 'en',
                    'readme': 'docs/README.md', 'output': 'AspectWeaver-documentation.pdf'},
             'ja': {'label': '日本語', 'title': 'AspectWeaver.jl ドキュメント', 'lang': 'ja',
                    'readme': 'docs/README.jp.md', 'output': 'AspectWeaver-documentation.jp.pdf'}}
DOCS = ROOT / 'docs/src'


class CommandFailure(RuntimeError):
    def __init__(self, kind, command, evidence, cause=None):
        super().__init__(f'{kind}: {command}: {cause or ""}')
        self.kind, self.command, self.evidence = kind, command, evidence


class WindowsAPI:
    def __init__(self):
        import ctypes as c
        from ctypes import wintypes as w
        self.c, self.w = c, w
        class IO(c.Structure):
            _fields_ = [(n, c.c_ulonglong) for n in ('read_ops', 'write_ops', 'other_ops', 'read_bytes', 'write_bytes', 'other_bytes')]
        class Basic(c.Structure):
            _fields_ = [('process_time', c.c_longlong), ('job_time', c.c_longlong), ('flags', w.DWORD), ('min', c.c_size_t), ('max', c.c_size_t), ('active', w.DWORD), ('affinity', c.c_size_t), ('priority', w.DWORD), ('scheduling', w.DWORD)]
        class Limits(c.Structure):
            _fields_ = [('basic', Basic), ('io', IO), ('process_memory', c.c_size_t), ('job_memory', c.c_size_t), ('peak_process', c.c_size_t), ('peak_job', c.c_size_t)]
        class Accounting(c.Structure):
            _fields_ = [('user', c.c_longlong), ('kernel', c.c_longlong), ('period_user', c.c_longlong), ('period_kernel', c.c_longlong), ('faults', w.DWORD), ('total', w.DWORD), ('active', w.DWORD), ('terminated', w.DWORD)]
        class Startup(c.Structure):
            _fields_ = [('cb', w.DWORD), ('reserved', w.LPWSTR), ('desktop', w.LPWSTR), ('title', w.LPWSTR), ('x', w.DWORD), ('y', w.DWORD), ('xs', w.DWORD), ('ys', w.DWORD), ('xc', w.DWORD), ('yc', w.DWORD), ('fill', w.DWORD), ('flags', w.DWORD), ('show', w.WORD), ('reserved2size', w.WORD), ('reserved2', c.POINTER(c.c_byte)), ('stdin', w.HANDLE), ('stdout', w.HANDLE), ('stderr', w.HANDLE)]
        class StartupEx(c.Structure):
            _fields_ = [('startup', Startup), ('attributes', c.c_void_p)]
        class Process(c.Structure):
            _fields_ = [('process', w.HANDLE), ('thread', w.HANDLE), ('pid', w.DWORD), ('tid', w.DWORD)]
        self.Limits, self.Accounting, self.StartupEx, self.Process = Limits, Accounting, StartupEx, Process
        k = c.WinDLL('kernel32', use_last_error=True)
        signatures = {
            'CreateJobObjectW': ([c.c_void_p, w.LPCWSTR], w.HANDLE),
            'SetInformationJobObject': ([w.HANDLE, c.c_int, c.c_void_p, w.DWORD], w.BOOL),
            'QueryInformationJobObject': ([w.HANDLE, c.c_int, c.c_void_p, w.DWORD, c.c_void_p], w.BOOL),
            'AssignProcessToJobObject': ([w.HANDLE, w.HANDLE], w.BOOL),
            'TerminateJobObject': ([w.HANDLE, w.UINT], w.BOOL),
            'TerminateProcess': ([w.HANDLE, w.UINT], w.BOOL),
            'ResumeThread': ([w.HANDLE], w.DWORD),
            'WaitForSingleObject': ([w.HANDLE, w.DWORD], w.DWORD),
            'GetExitCodeProcess': ([w.HANDLE, c.POINTER(w.DWORD)], w.BOOL),
            'CloseHandle': ([w.HANDLE], w.BOOL),
            'OpenProcess': ([w.DWORD, w.BOOL, w.DWORD], w.HANDLE),
            'InitializeProcThreadAttributeList': ([c.c_void_p, w.DWORD, w.DWORD, c.POINTER(c.c_size_t)], w.BOOL),
            'UpdateProcThreadAttribute': ([c.c_void_p, w.DWORD, c.c_size_t, c.c_void_p, c.c_size_t, c.c_void_p, c.c_void_p], w.BOOL),
            'DeleteProcThreadAttributeList': ([c.c_void_p], None),
            'CreateProcessW': ([w.LPCWSTR, w.LPWSTR, c.c_void_p, c.c_void_p, w.BOOL, w.DWORD, c.c_void_p, w.LPCWSTR, c.c_void_p, c.POINTER(Process)], w.BOOL),
        }
        for name, (args, result) in signatures.items():
            f = getattr(k, name)
            f.argtypes, f.restype = args, result
        self.k = k

    def checked(self, name, *args):
        result = getattr(self.k, name)(*args)
        if not result:
            raise self.c.WinError(self.c.get_last_error())
        return result

    def close(self, handle):
        self.checked('CloseHandle', handle)

    def active(self, job):
        info = self.Accounting()
        self.checked('QueryInformationJobObject', job, 1, self.c.byref(info), self.c.sizeof(info), None)
        return info.active


def windows_command(command):
    executable = shutil.which(command[0]) or command[0]
    if Path(executable).suffix.lower() in ('.cmd', '.bat'):
        # cmd reparses its payload; quoting every argument preserves metacharacters.
        if any('"' in str(a) or '\r' in str(a) or '\n' in str(a) or '%' in str(a) for a in command):
            raise ValueError('Batch arguments cannot contain quotes, percent or newlines')
        payload = ' '.join('"' + str(a) + '"' for a in [executable, *command[1:]])
        executable = os.environ.get('COMSPEC', str(Path(os.environ['SystemRoot']) / 'System32/cmd.exe'))
        return executable, f'"{executable}" /d /s /v:off /c "{payload}"'
    return executable, subprocess.list2cmdline([executable, *map(str, command[1:])])


def windows_run(command, log, deadline, *, cwd=None, env=None, evidence=None, api=None, cleanup_seconds=5):
    import msvcrt
    api = api or WindowsAPI()
    c, w = api.c, api.w
    record = evidence if evidence is not None else {}
    record.update(command=list(map(str, command)), containment='windows-job', resume_count=0, cleanup_errors=[])
    job = process = thread = None
    failure = None
    code = None
    started = time.monotonic()
    try:
        if started >= deadline:
            raise TimeoutError('deadline exhausted before launch')
        job = api.checked('CreateJobObjectW', None, None)
        record['job_handle'] = int(job)
        limits = api.Limits()
        limits.basic.flags = 0x2000
        api.checked('SetInformationJobObject', job, 9, c.byref(limits), c.sizeof(limits))
        with open(os.devnull, 'rb') as null:
            handles = [msvcrt.get_osfhandle(null.fileno()), msvcrt.get_osfhandle(log.fileno())]
            for h in handles:
                os.set_handle_inheritable(h, True)
            size = c.c_size_t()
            api.k.InitializeProcThreadAttributeList(None, 1, 0, c.byref(size))
            attributes = c.create_string_buffer(size.value)
            initialized = False
            try:
                api.checked('InitializeProcThreadAttributeList', attributes, 1, 0, c.byref(size))
                initialized = True
                allowed = (w.HANDLE * len(handles))(*handles)
                api.checked('UpdateProcThreadAttribute', attributes, 0, 0x20002, allowed, c.sizeof(allowed), None, None)
                startup = api.StartupEx()
                startup.startup.cb = c.sizeof(startup)
                startup.startup.flags = 0x101
                startup.startup.show = 0
                startup.startup.stdin, startup.startup.stdout, startup.startup.stderr = handles[0], handles[1], handles[1]
                startup.attributes = c.cast(attributes, c.c_void_p)
                pi = api.Process()
                executable, line = windows_command(command)
                environment = None
                if env is not None:
                    environment = c.create_unicode_buffer('\0'.join(f'{k}={v}' for k, v in sorted(env.items(), key=lambda x:x[0].upper())) + '\0\0')
                api.checked('CreateProcessW', executable, c.create_unicode_buffer(line), None, None, True,
                            0x4 | 0x8000000 | 0x400 | 0x80000, environment, str(cwd) if cwd else None, c.byref(startup), c.byref(pi))
                process, thread = pi.process, pi.thread
                record.update(pid=pi.pid, process_handle=int(process), thread_handle=int(thread))
            finally:
                if initialized:
                    api.k.DeleteProcThreadAttributeList(attributes)
                for h in handles:
                    os.set_handle_inheritable(h, False)
        api.checked('AssignProcessToJobObject', job, process)
        record['assigned'] = True
        resumed = api.k.ResumeThread(thread)
        if resumed == 0xffffffff:
            raise c.WinError(c.get_last_error())
        record['resume_count'] += 1
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError('command deadline exceeded')
            result = api.k.WaitForSingleObject(process, min(50, max(1, int(remaining * 1000))))
            if result == 0:
                exit_code = w.DWORD()
                api.checked('GetExitCodeProcess', process, c.byref(exit_code))
                code = exit_code.value
                if time.monotonic() >= deadline:
                    raise TimeoutError('command exited after deadline')
                break
            if result != 258:
                raise c.WinError(c.get_last_error())
    except BaseException as error:
        failure = error
    finally:
        cleanup_started = time.monotonic()
        cleanup_deadline = cleanup_started + cleanup_seconds
        record.update(cleanup_deadline=cleanup_deadline, cleanup_allowance_seconds=cleanup_seconds, residual_handles=[])
        def cleanup(action):
            try:
                action()
            except BaseException as error:
                record['cleanup_errors'].append(str(error))
        if job:
            cleanup(lambda: api.checked('TerminateJobObject', job, 1))
        if process and not record.get('assigned'):
            cleanup(lambda: api.checked('TerminateProcess', process, 1))
        if process:
            # Only the remaining allowance is waited; an exhausted budget polls once.
            cleanup(lambda: api.k.WaitForSingleObject(process, max(0, int((cleanup_deadline-time.monotonic())*1000))) == 0 or (_ for _ in ()).throw(RuntimeError('root wait failed')))
        if job:
            try:
                active = api.active(job)
                while active and time.monotonic() < cleanup_deadline:
                    time.sleep(min(.01, max(0, cleanup_deadline-time.monotonic())))
                    active = api.active(job)
                record['active_processes'] = active
                if active:
                    raise RuntimeError('Job still has active processes')
            except BaseException as error:
                record['cleanup_errors'].append(str(error))
        # Owned handles are always released, even after the budget is exhausted.
        for handle in (thread, process, job):
            if handle:
                try:
                    api.close(handle)
                except BaseException as error:
                    record['cleanup_errors'].append(str(error))
                    record['residual_handles'].append(int(handle))
        record.update(returncode=code, elapsed_seconds=time.monotonic()-started,
                      cleanup_seconds=time.monotonic()-cleanup_started)
        cleanup_overrun(record, cleanup_seconds)
    return command_result(command, record, failure, code)


def cleanup_overrun(record, allowance):
    """Synchronous OS calls are not preempted; an overrun is detected when they return."""
    if record['cleanup_seconds'] >= allowance:
        record['cleanup_budget_exhausted'] = True
        record['cleanup_errors'].append(f'cleanup budget exhausted: {record["cleanup_seconds"]:.6f}s used of {max(0, allowance):.6f}s remaining')


def command_result(command, record, failure, code):
    """The launch or timeout failure stays primary; cleanup diagnostics are appended."""
    if isinstance(failure, KeyboardInterrupt):
        raise failure
    errors = record['cleanup_errors']
    if failure:
        kind = 'TIMEOUT' if isinstance(failure, (TimeoutError, subprocess.TimeoutExpired)) else 'START_ERROR'
        raise CommandFailure(kind, command, record, f'{failure}; cleanup failed: {errors}' if errors else failure) from failure
    if errors:
        raise CommandFailure('CLEANUP_FAILED', command, record, f'exit code {code}; {errors}')
    return subprocess.CompletedProcess(command, code)


def posix_run(command, log, deadline, *, cwd=None, env=None, evidence=None, cleanup_seconds=5):
    record = evidence if evidence is not None else {}
    record.update(command=list(map(str, command)), containment='posix-session-group', cleanup_errors=[])
    process = None
    failure = None
    code = None
    try:
        if time.monotonic() >= deadline:
            raise TimeoutError('deadline exhausted before launch')
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=log, stderr=log, start_new_session=True)
        record['pid'] = process.pid
        code = process.wait(timeout=max(0, deadline-time.monotonic()))
        if time.monotonic() >= deadline:
            raise TimeoutError('late command exit')
    except BaseException as error:
        failure = error
    finally:
        start = time.monotonic()
        end = start+cleanup_seconds
        record['cleanup_allowance_seconds'] = cleanup_seconds
        if process:
            def alive():
                try:
                    os.killpg(process.pid, 0)
                    return True
                except ProcessLookupError:
                    return False
            try:
                if alive():
                    os.killpg(process.pid, signal.SIGTERM)
                grace = min(end, time.monotonic()+1)
                while alive() and time.monotonic()<grace:
                    process.poll()
                    time.sleep(min(.01,max(0,grace-time.monotonic())))
                if alive():
                    os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=max(0,end-time.monotonic()))
                while alive() and time.monotonic()<end:
                    time.sleep(min(.01,max(0,end-time.monotonic())))
                record['group_empty'] = not alive()
                if not record['group_empty']:
                    raise RuntimeError('owned process group still exists')
            except BaseException as error:
                record['cleanup_errors'].append(str(error))
        record.update(returncode=code,cleanup_seconds=time.monotonic()-start)
        cleanup_overrun(record,cleanup_seconds)
    return command_result(command,record,failure,code)


def run_command(command, *, log, deadline, cwd=None, env=None, text=False, evidence=None, cleanup_seconds=5):
    offset = log.tell()
    result = (windows_run if os.name=='nt' else posix_run)(command,log,deadline,cwd=cwd,env=env,evidence=evidence,cleanup_seconds=cleanup_seconds)
    log.flush()
    log.seek(offset)
    data = log.read()
    log.seek(0,2)
    return subprocess.CompletedProcess(command,result.returncode,stdout=data.decode('utf-8',errors='replace') if text else data,stderr='' if text else b'')


CLEANUP_BUDGET_SECONDS = 5.0


class Stage:
    def __init__(self, name, limit, work, log_name):
        self.name, self.limit, self.work = name, limit, work
        self.log_path = work/log_name
        self.record = dict(status='NOT_RUN',limit_seconds=limit,commands=[],cleanup_errors=[],log=str(self.log_path),
                           cleanup_budget_seconds=CLEANUP_BUDGET_SECONDS)
        # One monotonic cleanup budget per stage; command boundaries never renew it.
        self.cleanup_remaining = CLEANUP_BUDGET_SECONDS
        self.deadline = None

    def __enter__(self):
        self.started = time.monotonic()
        self.deadline = self.started+self.limit
        self.record['status'] = 'FAIL'
        self.log_path.touch()
        return self

    def check(self):
        if time.monotonic() >= self.deadline:
            raise CommandFailure('TIMEOUT',[],{},'stage deadline exhausted')

    def run(self, command, *, text=False, allowed_nonzero=False, cwd=None, env=None):
        self.check()
        entry = dict(command=list(map(str,command)),work_deadline=self.deadline,stage_cleanup_allowance_seconds=self.cleanup_remaining)
        self.record['commands'].append(entry)
        probe = self.work/f'{self.name}-command-{len(self.record["commands"])}.log'
        entry['log'] = str(probe)
        result = failure = None
        try:
            if self.cleanup_remaining > 0:
                with probe.open('w+b') as log:
                    result = run_command(command,log=log,deadline=self.deadline,cwd=cwd,env=env,text=text,evidence=entry,cleanup_seconds=self.cleanup_remaining)
                entry['returncode'] = result.returncode
            else:
                entry['launch_skipped'] = 'stage cleanup budget exhausted'
        except CommandFailure as error:
            failure = error
        finally:
            self.account(entry,probe)
        # Precedence: launch/timeout, then an unexpected nonzero exit, then cleanup.
        code = entry.get('returncode')
        entry['expected_nonzero'] = bool(code and allowed_nonzero)
        errors = entry.get('cleanup_errors') or []
        if failure is not None and failure.kind != 'CLEANUP_FAILED':
            raise failure
        if code and not allowed_nonzero:
            raise CommandFailure('EXIT_NONZERO',command,entry,f'exit code {code}'+(f'; cleanup failed: {errors}' if errors else '')) from failure
        if failure is not None or errors:
            raise CommandFailure('CLEANUP_FAILED',command,entry,f'exit code {code}; {errors}') from failure
        self.check()
        return result

    def account(self, entry, probe):
        """Charge the true cleanup time; never clamp or renew the stage budget."""
        self.cleanup_remaining -= entry.get('cleanup_seconds',0)
        entry['stage_cleanup_remaining_seconds'] = self.cleanup_remaining
        if self.cleanup_remaining <= 0 and not entry.get('cleanup_budget_exhausted'):
            entry['cleanup_budget_exhausted'] = True
            entry.setdefault('cleanup_errors',[]).append(
                f'stage cleanup budget exhausted: {CLEANUP_BUDGET_SECONDS-self.cleanup_remaining:.6f}s used of {CLEANUP_BUDGET_SECONDS}s')
        self.record['cleanup_errors'].extend(entry.get('cleanup_errors',[]))
        self.record['cleanup_remaining_seconds'] = self.cleanup_remaining
        with self.log_path.open('ab') as combined:
            combined.write(('\nCOMMAND '+json.dumps(entry,ensure_ascii=True)+'\n').encode())
            if probe.exists():
                combined.write(probe.read_bytes())

    def __exit__(self, kind, error, traceback):
        self.record['elapsed_seconds'] = time.monotonic()-self.started
        self.record['cleanup_seconds'] = CLEANUP_BUDGET_SECONDS-self.cleanup_remaining
        self.record['cleanup_remaining_seconds'] = self.cleanup_remaining
        if error is None:
            try:
                self.check()
                if self.cleanup_remaining <= 0:
                    raise CommandFailure('CLEANUP_FAILED',[],{},'stage cleanup budget exhausted')
            except CommandFailure as late:
                self.fail(late)
                raise
            self.record['status'] = 'PASS'
        else:
            self.fail(error)
        return False

    def fail(self, error):
        self.record['status'] = 'FAIL'
        self.record['failure'] = dict(kind=getattr(error,'kind','INPUT_CHANGED'),message=str(error),stage=self.name,
                                      command=getattr(error,'command',[]),elapsed_seconds=self.record['elapsed_seconds'],limit_seconds=self.limit,
                                      exit_code=(getattr(error,'evidence',None) or {}).get('returncode'),
                                      cleanup_errors=list(self.record['cleanup_errors']))


def positive_seconds(value):
    number = float(value)
    if not math.isfinite(number) or number <= 0:
        raise argparse.ArgumentTypeError('timeout must be positive and finite')
    return number


def digest(path: Path) -> str:
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def julia_string_literal(value: str) -> str:
    return json.dumps(value, ensure_ascii=False).replace('$', r'\$')


def documenter_source(nav: Path, sources: Path, build: Path) -> str:
    """Use the selected PDF inputs without relying on Julia whitespace style."""
    text = nav.read_text(encoding='utf-8')
    replacements = (
        (r'source\s*=\s*joinpath\(@__DIR__,\s*"src"\)',
         'source=' + julia_string_literal(sources.as_posix())),
        (r'build\s*=\s*joinpath\(@__DIR__,\s*"build"\)',
         'build=' + julia_string_literal(build.as_posix())),
        (r'makedocs\s*\(\s*;',
         'unique!(append!(guides, [' + ', '.join(map(julia_string_literal, APPENDICES)) + ']))\nmakedocs(;'),
    )
    for pattern, replacement in replacements:
        text, count = re.subn(pattern, lambda _: replacement, text)
        if count != 1:
            raise ValueError(f'Unsupported Documenter entry: {pattern}')
    # docs/make.jl switches to pretty URLs (api/index.html) when CI=true; the PDF
    # build reads flat pages such as api.html on every runner.
    return ('ENV["ASPECTWEAVER_DEPLOY"] = "false"\nENV["CI"] = "false"\n'
            + 'include_string(Main, ' + julia_string_literal(text)
            + ', ' + julia_string_literal(nav.as_posix()) + ')\n')


def first_heading(text: str) -> re.Match | None:
    """The first `# ` line outside a closed fenced code block."""
    lines = text.splitlines(keepends=True)
    offset, index = 0, 0
    while index < len(lines):
        line = lines[index]
        stripped = line.lstrip(' \t\r')
        if stripped.startswith(('```', '~~~')):
            char = stripped[0]
            trailing = stripped[3:].strip()
            flavor = trailing.lstrip(char)
            length = 3 + len(trailing) - len(flavor)
            # Julia reads a fence whose info string repeats the fence character as inline code.
            closing = None if char in flavor else next(
                (j for j in range(index + 1, len(lines))
                 if lines[j].startswith(char * length) and lines[j][length:length + 1] != char), None)
            if closing is not None:
                offset += sum(map(len, lines[index:closing + 1]))
                index = closing + 1
                continue
        elif line.startswith('# '):
            return re.compile(r'[^\n]+\n').match(text, offset + 2)
        offset += len(line)
        index += 1
    return None


def without_language_switch(text: str, source: Path) -> str:
    """Omit the heading-adjacent edition switch from staged PDF sources only.

    The switch links the same page of another language: `[label](../<dir>/<page>)`.
    """
    switches = {f'../{code}/{source.name}': language['label']
                for code, language in LANGUAGES.items() if code != source.parent.name}
    heading = first_heading(text)
    if not heading:
        return text
    match = re.match(
        r'(?:[ \t]*\n)*'
        r'(?P<switch>\[(?P<label>[^\]\n]+)\]\((?P<href>[^)\n]+)\)[ \t]*(?:\n|$)(?:[ \t]*\n)?)',
        text[heading.end():])
    if match and switches.get(match['href']) == match['label']:
        start, end = match.span('switch')
        return text[:heading.end() + start] + text[heading.end() + end:]
    return text


BULLET = re.compile(r' {0,3}(?:[*+-]|\d+[.)])(?: |$)', re.ASCII)
UNORDERED = re.compile(r' {0,3}[*+-](?: |$)')
ORDERED = {'.': re.compile(r' {0,3}\d+\.(?: |$)', re.ASCII),
           ')': re.compile(r' {0,3}\d+\)(?: |$)', re.ASCII)}
HEADER = re.compile(r' {0,3}#{1,6}(?: |$)')
QUOTE = re.compile(r' {0,3}> ?')
# PCRE's \w under UCP, as Julia's Markdown uses it: letters, numbers, nonspacing marks and
# connector punctuation. Python's \w lacks the marks and all connectors but `_`.
WORD = r'[\w' + re.escape(''.join(
    chr(code) for code in range(0x110000) if unicodedata.category(chr(code)) in ('Mn', 'Pc'))) + ']'
FOOTNOTE = re.compile(r'\[\^' + WORD + r'+\]:')
FOOTNOTE_REFERENCE = re.compile(r'\[\^' + WORD + r'+\]')
ADMONITION = re.compile(r'[a-z]+(?: ".*")?')
TABLE_PIPE = re.compile(r'(?<!\\)\|')
ESCAPABLE = '\\`*_#+-.!{}[]()$'
Line = tuple[str, int]  # a line without its line break, and its index in the source


def blank(text: str) -> bool:
    return not text.strip(' \t\r')


def group_end(text: str, start: int, closing: str, opening: str) -> int | None:
    """Index of the `closing` that ends a group, or None if a line break comes first."""
    depth = 0
    for index in range(start, len(text)):
        if text[index] == closing:
            if not depth:
                return index
            depth -= 1
        elif text[index] == opening:
            depth += 1
        elif text[index] == '\n':
            return None
    return None


def inline_links(text: str) -> list[tuple[int, int, bool]]:
    """Return the links of one paragraph as (start, stop, is image) of each target.

    The target is `text[start:stop]`: everything between the `(` and the `)` that closes
    it, as Julia reads it with balanced parentheses, whitespace and a title included.

    The text is read left to right like the Julia inline parser: an escape takes the
    character after its backslash (so `\\![a](b)` is a link after a literal `!`), a code
    span hides what it holds, and a link or image is taken before a backtick inside it can
    start a span. Julia ends a code span or a label at a line break, so a break kept by a
    trailing backslash keeps `` `a\\<newline>b` `` from being code.
    """
    links = []
    index = 0
    while index < len(text):
        char = text[index]
        if char == '\\':
            index += 2 if text[index + 1:index + 2] and text[index + 1] in ESCAPABLE + '\n' else 1
        elif char == '`':
            ticks = re.match(r'`+', text[index:])[0]
            closing = text.find(ticks, index + len(ticks))
            if closing >= 0 and '\n' not in text[index + len(ticks):closing]:
                index = closing + len(ticks)
            else:
                index += 1
        elif char == '[' and FOOTNOTE_REFERENCE.match(text, index):
            index = FOOTNOTE_REFERENCE.match(text, index).end()
        elif char == '[' or text.startswith('![', index):
            label = index + (2 if char == '!' else 1)
            end = group_end(text, label, ']', '[')
            target = opening = None
            if end is not None:
                opening = end + 1
                if char == '!':
                    opening += len(text[opening:]) - len(text[opening:].lstrip(' \t\r\n'))
                target = group_end(text, opening + 1, ')', '(') if text[opening:opening + 1] == '(' else None
            if target is None:
                index += 1
                continue
            links.append((opening + 1, target, char == '!'))
            if char == '[':
                links.extend((label + start, label + stop, image)
                             for start, stop, image in inline_links(text[label:end]))
            index = target + 1
        else:
            index += 1
    return links


class JuliaBlocks:
    """The block structure `Markdown.parse` (Documenter's parser) reads from a source.

    The parsers are tried in the order of Julia's own flavor, on the lines each container
    hands to its content, so what counts as code is decided exactly as it is for the
    documentation build: an unclosed fence is a paragraph, and a closing fence must start
    in the first column of its container. Fenced and indented blocks are consumed without
    being kept; only the text that Julia reads for inline links is collected.
    """
    BREAKING = ('header', 'bullets', 'fence', 'quote', 'admonition')
    REGULAR = ('indented', 'footnote', 'table', 'rule', 'setext', 'paragraph')

    def __init__(self):
        self.prose = []  # (text, [(offset in text, index in source)]) read for inline links

    def parse(self, lines: list[Line]) -> None:
        index = 0
        while True:
            while index < len(lines) and blank(lines[index][0]):
                index += 1
            if index >= len(lines):
                return
            index = self.block(lines, index, self.BREAKING + self.REGULAR)

    def block(self, lines: list[Line], index: int, parsers: tuple) -> int | None:
        for name in parsers:
            end = getattr(self, name)(lines, index)
            if end is not None:
                return end
        return None

    def add_text(self, text: str, position: int) -> None:
        self.prose.append((text, [(0, position)]))

    def header(self, lines: list[Line], index: int) -> int | None:
        text, position = lines[index]
        match = HEADER.match(text)
        if not match:
            return None
        body = text[match.end():]
        lead = len(body) - len(body.lstrip())
        body = re.match(r'(.*?)( +#+)?$', body.strip())[1]
        self.add_text(body, position + match.end() + lead)
        return index + 1

    def bullets(self, lines: list[Line], index: int) -> int | None:
        text = lines[index][0]
        bullet = BULLET.match(text)
        if not bullet:
            return None
        indent = bullet.end()
        regex = UNORDERED if UNORDERED.match(text) else ORDERED['.' if '.' in bullet[0] else ')']
        items, item, newline, count, closed = [], [], False, 0, False
        end = index
        while end < len(lines):
            text, position = lines[end]
            if text == '':
                if newline:
                    items.append(item)
                    closed, end = True, end + 1
                    break
                newline = True
                item.append(('', position))
                end += 1
                continue
            if text.startswith(' ' * indent):
                item.append((text[indent:], position + indent))
            else:
                match = regex.match(text)
                if not match:
                    items.append(item)
                    closed = True
                    break
                count += 1
                if count > 1:
                    items.append(item)
                    item = []
                item.append((text[match.end():], position + match.end()))
            newline = False
            end += 1
        if not closed:
            items.append(item)
        for item in items:
            self.parse(item)
        return end

    def indented(self, lines: list[Line], index: int) -> int | None:
        end, last = index, None
        while end < len(lines):
            text = lines[end][0]
            if text.startswith('    ') or text.startswith('\t'):
                last = end
            elif not blank(text):
                break
            end += 1
        return None if last is None else end

    def fence(self, lines: list[Line], index: int) -> int | None:
        text = lines[index][0].lstrip(' \t\r')
        if not text.startswith(('~~~', '```')):
            return None
        char = text[0]
        trailing = text[3:].strip()
        flavor = trailing.lstrip(char)
        length = 3 + len(trailing) - len(flavor)
        if char in flavor:
            return None
        for end in range(index + 1, len(lines)):
            closing = lines[end][0]
            if closing.startswith(char * length) and closing[length:length + 1] != char:
                # Whatever follows the fence on its closing line starts the next block.
                lines[end] = (closing[length:], lines[end][1] + length)
                return end
        return None

    def quote(self, lines: list[Line], index: int) -> int | None:
        content, end = [], index
        while end < len(lines):
            text, position = lines[end]
            match = QUOTE.match(text)
            if not match:
                break
            content.append((text[match.end():], position + match.end()))
            end += 1
        if not content:
            return None
        self.parse(content)
        if end < len(lines):
            # Looking for the next `>` consumes up to three spaces of the line that ends the quote.
            text, position = lines[end]
            indent = len(text) - len(text.lstrip(' '))
            if indent <= 3:
                lines[end] = (text[indent:], position + indent)
        return end

    def indented_content(self, lines: list[Line], index: int) -> tuple[int, list[Line]]:
        """Lines indented by four columns (or a tab) and the blank lines between them."""
        content = []
        while index < len(lines):
            text, position = lines[index]
            if text.startswith('    '):
                content.append((text[4:], position + 4))
            elif text.startswith('\t'):
                content.append((text[1:], position + 1))
            elif blank(text):
                content.append(('', position))
            else:
                break
            index += 1
        return index, content

    def admonition(self, lines: list[Line], index: int) -> int | None:
        text = lines[index][0]
        if not text.startswith('!!! ') or not ADMONITION.fullmatch(text[4:].strip()):
            return None
        end, content = self.indented_content(lines, index + 1)
        self.parse(content)
        return end

    def footnote(self, lines: list[Line], index: int) -> int | None:
        text, position = lines[index]
        match = FOOTNOTE.match(text)
        if not match:
            return None
        end, content = self.indented_content(lines, index + 1)
        self.parse([(text[match.end():], position + match.end()), *content])
        return end

    @staticmethod
    def row(line: Line) -> list[tuple[str, int]] | None:
        text, position = line
        cells, last = [], 0
        for pipe in TABLE_PIPE.finditer(text):
            cells.append((text[last:pipe.start()], position + last))
            last = pipe.end()
        cells.append((text[last:], position + last))
        if len(cells) == 1:
            return None
        if not cells[0][0]:
            cells.pop(0)
        if cells and not cells[-1][0].strip():
            cells.pop()
        return cells

    def table(self, lines: list[Line], index: int) -> int | None:
        rows, end, aligned = [], index, False
        while end < len(lines) and (row := self.row(lines[end])) is not None:
            if len(rows) == 1 and not aligned:
                marks = [cell.strip() for cell, _ in row]
                if len(marks) != len(rows[0]) or any(len(m) < 3 or set(m) - set('-:') for m in marks):
                    return None
                aligned = True
            else:
                rows.append(row)
            end += 1
        if len(rows) <= 1:
            return None
        # Julia keeps only as many cells of a body row as the header has.
        for row in [rows[0], *(body[:len(rows[0])] for body in rows[1:])]:
            for cell, position in row:
                self.add_text(cell, position)
        return end

    def rule(self, lines: list[Line], index: int) -> int | None:
        marks = ''.join(lines[index][0].split())
        return index + 1 if len(marks) >= 3 and len(set(marks)) == 1 and marks[0] in '*-' else None

    def setext(self, lines: list[Line], index: int) -> int | None:
        if index + 1 >= len(lines):
            return None
        (text, position), (below, _) = lines[index], lines[index + 1]
        underline = below.strip()
        if len(text) - len(text.lstrip(' ')) > 3 or not text.strip() or \
                len(below) - len(below.lstrip(' ')) > 3 or len(underline) < 3 or \
                underline[0] not in '-=' or set(underline) != {underline[0]}:
            return None
        self.add_text(text.strip(), position + len(text) - len(text.lstrip()))
        return index + 2

    def paragraph(self, lines: list[Line], index: int) -> int:
        text, position = lines[index]
        lead = len(text) - len(text.lstrip(' \t\r'))
        joined, parts = text[lead:], [(0, position + lead)]
        end = index + 1
        while end < len(lines):
            line, position = lines[end]
            if joined.endswith('\\'):
                separator = '\n'
            elif blank(line):
                end += 1
                break
            elif (after := self.block(lines, end, self.BREAKING)) is not None:
                end = after
                break
            else:
                separator = ' '
            parts.append((len(joined) + 1, position))
            joined += separator + line
            end += 1
        self.prose.append((joined, parts))
        return end


def link_targets(text: str) -> list[tuple[int, int, str, bool]]:
    """Return (start, stop, href, is image) for the target of every link or image of a page.

    The links are the ones `Markdown.parse` builds, found in the text its block parsers
    hand to the inline parser. Code blocks and inline code hold no link, and a `](` that
    Julia reads as plain text, such as one after an escaped `\\[`, is not listed.
    Where this differs from CommonMark the Julia reading wins, because it is the one the
    documentation build applies to the link. `href` is the target Julia builds, so it
    reads a line break inside the target as the space Julia joins lines with, while
    `text[start:stop]` is the source it comes from.
    """
    lines, position = [], 0
    for line in text.split('\n'):
        lines.append((line, position))
        position += len(line) + 1
    blocks = JuliaBlocks()
    blocks.parse(lines)
    targets = []
    for prose, parts in blocks.prose:
        offsets = [offset for offset, _ in parts]

        def source_index(offset: int) -> int:
            part = bisect_right(offsets, offset) - 1
            return parts[part][1] + offset - offsets[part]

        targets.extend((source_index(start), source_index(stop), prose[start:stop], image)
                       for start, stop, image in inline_links(prose))
    return sorted(targets)


def rewrite_links(text: str, resolve) -> str:
    """Apply `resolve(href, image)` to the target of every link or image.

    Only a target that `resolve` changes is replaced; the rest of the source is kept.
    """
    pieces, last = [], 0
    for start, stop, href, image in link_targets(text):
        rewritten = resolve(href, image)
        if rewritten != href:
            pieces += [text[last:start], rewritten]
            last = stop
    return ''.join(pieces) + text[last:]


def prepare_sources(sources: list[Path], others: list[Path], work: Path, stage=None) -> tuple[Path, dict]:
    """Resolve real repository links before isolating Documenter's inputs.

    Documenter builds both languages, so pages of the other language are copied too;
    links to them leave the PDF and point at their committed sources instead.
    """
    output = work / 'pdf-sources'
    output.mkdir(exist_ok=True)
    def probe(command, **kwargs):
        if stage is None:
            return subprocess.run(command, **kwargs)
        return stage.run(command,text=kwargs.get('text',False),allowed_nonzero=not kwargs.get('check',False))
    # The product release has no harness submodule; resolve harness links only when
    # the development checkout provides it.
    harness_root = ROOT / '.codex'
    checkouts = [('product', ROOT)]
    if (harness_root / '.git').exists():
        checkouts.append(('harness', harness_root))
    revisions = {name: probe(['git', '-C', str(path), 'rev-parse', 'HEAD'],
                 capture_output=True, text=True, check=True).stdout.strip()
                 for name, path in checkouts}
    origins = {}
    for name, checkout in checkouts:
        # A development checkout keeps its own history on origin_d; origin is the
        # product repository, which does not contain development revisions.
        remotes = probe(['git', '-C', str(checkout), 'remote'],
                                 capture_output=True, text=True, check=True).stdout.split()
        remote = 'origin_d' if name == 'product' and 'origin_d' in remotes else 'origin'
        origin = probe(['git', '-C', str(checkout), 'remote', 'get-url', remote],
                                capture_output=True, text=True, check=True).stdout.strip()
        if origin.startswith('git@github.com:'):
            origins[name] = 'https://github.com/' + origin.split(':',1)[1].removesuffix('.git')
        elif origin.startswith('https://github.com/'):
            origins[name] = origin.removesuffix('.git')
        else:
            raise ValueError('Unsupported origin; bind a credential-free source URL explicitly')
    selected = {p.resolve() for p in sources}
    links = []
    excluded_language_switches = []
    for source in [*sources, *others]:
        def resolve_link(href: str, image: bool) -> str:
            url = urlsplit(href)
            # A netloc marks a protocol-relative URL such as //example.org/page.
            if url.scheme or url.netloc or not url.path:
                return href
            if image:
                # The staged tree holds Markdown only and the renderer blocks network
                # access, so a local image could not be shown in the PDF.
                raise ValueError(f'Local images are not supported in the PDF build: {source}: {href}')
            target = (source.parent / unquote(url.path)).resolve()
            if not target.is_file() or not target.is_relative_to(ROOT):
                raise ValueError(f'Missing or out-of-repository link: {source}: {href}')
            if target in selected:
                return href
            harness = 'harness' in revisions and target.is_relative_to(harness_root)
            checkout = harness_root if harness else ROOT
            relative = target.relative_to(checkout).as_posix()
            revision = revisions['harness' if harness else 'product']
            key = 'harness' if harness else 'product'
            committed = probe(['git', '-C', str(checkout), 'show', f'{revision}:{relative}'], capture_output=True)
            exact_committed = committed.returncode == 0 and hashlib.sha256(committed.stdout).hexdigest() == digest(target)
            rewritten = f'{origins[key]}/blob/{revision}/{quote(relative, safe="/()")}' if exact_committed else target.as_uri()
            if url.query:
                rewritten += '?' + url.query
            if url.fragment:
                rewritten += '#' + url.fragment
            links.append({'source':source.relative_to(ROOT).as_posix(), 'original':href,
                          'target':target.relative_to(ROOT).as_posix(), 'target_sha256':digest(target),
                          'url':rewritten, 'revision':revision, 'origin':origins[key],
                          'exact_committed_target':exact_committed,
                          'publication_status':'NOT_RUN; remote availability not verified',
                          'route':'commit-pinned source' if exact_committed else 'unpublished local source'})
            return rewritten
        original = source.read_text(encoding='utf-8')
        staged = without_language_switch(original, source)
        if staged != original:
            excluded_language_switches.append(source.relative_to(ROOT).as_posix())
        text = rewrite_links(staged, resolve_link)
        staged_path = output / source.relative_to(DOCS)
        staged_path.parent.mkdir(parents=True, exist_ok=True)
        staged_path.write_text(text, encoding='utf-8', newline='\n')
    mapping = {'revisions':revisions, 'origins':origins, 'links':links,
               'excluded_language_switches':excluded_language_switches,
               'prepared_hashes':{p.relative_to(output).as_posix():digest(p) for p in sorted(output.rglob('*.md'))}}
    (work / 'link-targets.json').write_text(json.dumps(mapping,ensure_ascii=False,indent=2)+'\n',encoding='utf-8',newline='\n')
    return output, mapping


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--work-dir', type=Path, required=True)
    parser.add_argument('--language', choices=sorted(LANGUAGES), default='ja',
                        help='Edition language (default: ja, the canonical source)')
    parser.add_argument('--output', type=Path,
                        help='PDF destination (default: output/pdf/AspectWeaver-documentation[.jp].pdf)')
    parser.add_argument('--node-modules', type=Path, required=True,
                        help='Existing directory containing playwright')
    parser.add_argument('--chromium', type=Path, required=True,
                        help='Existing Chromium for Playwright source preparation only')
    parser.add_argument('--julia', type=Path, help='Existing Julia executable (default: resolve PATH once)')
    parser.add_argument('--mermaid-js', type=Path, help='Existing pinned Mermaid 11.16.1 script; no download')
    parser.add_argument('--pfpdf-template', type=Path,
                        help='Path to the carmine-technical template directory (default: docs/pdf/carmine-technical)')
    parser.add_argument('--prepare-only', action='store_true',
                        help='Prepare expanded Markdown and evidence without rendering a PDF')
    for name, default in [('documenter',900),('prepare',300),('render',900)]:
        parser.add_argument(f'--{name}-timeout-seconds',type=positive_seconds,default=default)
    args = parser.parse_args()
    language = LANGUAGES[args.language]
    code = args.language
    work = args.work_dir.resolve()
    output = (args.output or ROOT / 'output/pdf' / language['output']).resolve()
    if output.exists():
        raise SystemExit('Output already exists; choose a new candidate path')
    if work.exists():
        raise SystemExit('Work directory already exists; choose a new run')
    if output == work or work in output.parents or output in work.parents:
        raise SystemExit('Output must be separate from the work directory')
    if not args.chromium.is_file():
        raise SystemExit('An existing Chromium executable is required; no download')
    selected_julia = args.julia if args.julia is not None else shutil.which('julia')
    if selected_julia is None:
        raise SystemExit('An existing Julia executable is required')
    julia = Path(selected_julia).resolve()
    if not julia.is_file():
        raise SystemExit('An existing Julia executable file is required')
    julia_hash = digest(julia)
    mermaid_js = args.mermaid_js.resolve() if args.mermaid_js is not None else None
    if mermaid_js is not None:
        try:
            if not mermaid_js.is_file() or digest(mermaid_js) != MERMAID_SHA256:
                raise SystemExit('Mermaid 11.16.1 file with the pinned SHA-256 is required')
        except OSError as error:
            raise SystemExit(f'Cannot read Mermaid script: {error}') from error
    pdf_template = (args.pfpdf_template or ROOT / PFPDF_TEMPLATE).resolve()
    template_files = ('template.html', 'style.css', 'vivliostyle.css')
    template_hashes = {}
    if not args.prepare_only:
        try:
            template_hashes = {name: digest(pdf_template / name) for name in template_files}
        except OSError as error:
            raise SystemExit(f'Cannot read the shared carmine-technical template: {error}') from error
    work.mkdir(parents=True)
    stages = {name:Stage(name,getattr(args,name+'_timeout_seconds'),work,log) for name,log in
              [('documenter','documenter.log'),('prepare','prepare.log'),('render','renderer.log')]}
    manifest = dict(build_status='FAIL',preparation_status='NOT_RUN',output_sha256=None,
                    stages={name:stage.record for name,stage in stages.items()},failure=None,
                    semantic_review='NOT_RUN',visual_review='NOT_RUN',inputs={},cleanup_errors=[],
                    julia=None,julia_executable=dict(path=str(julia),sha256=julia_hash,version=None),
                    source_date_epoch=None,pfpdf_version=None,prepared_sha256=None,chromium_sha256=None,
                    output=str(output),python=sys.version,platform=sys.platform)
    manifest['template'] = {'path': str(pdf_template), 'sha256': template_hashes} if template_hashes else None
    pending = None
    pending_identity = None
    published_identity = None
    current = 'documenter'
    def save_manifest():
        (work/'build-manifest.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2)+'\n',encoding='utf-8',newline='\n')
    def identity(path):
        info = path.stat(follow_symlinks=False)
        return (info.st_dev,info.st_ino)
    def remove_owned(path, expected):
        if path.exists() or path.is_symlink():
            if expected is None or identity(path) != expected:
                raise OSError('Refusing to remove replaced path: '+str(path))
            path.unlink()
    def verify_inputs():
        stages[current].check()
        if hashes != {p.relative_to(ROOT).as_posix():digest(p) for p in inputs}:
            raise CommandFailure('INPUT_CHANGED',[],{},'Inputs changed during generation; candidate invalid')
        if browser_hash != digest(args.chromium):
            raise CommandFailure('INPUT_CHANGED',[],{},'Chromium changed during generation; candidate invalid')
        stages[current].check()
    try:
        with stages['documenter'] as documenter:
            julia_version = documenter.run([str(julia),'--version'],text=True).stdout.strip()
            julia_identity = dict(path=str(julia),sha256=julia_hash,version=julia_version)
            manifest['julia_executable'] = julia_identity
            manifest['julia'] = julia_version
            pfpdf = [shutil.which('npx.cmd') or shutil.which('npx') or 'npx','--yes',PFPDF]
            browser_hash = digest(args.chromium)
            manifest['chromium_sha256'] = browser_hash
            epoch = documenter.run(['git','-C',str(ROOT),'show','-s','--format=%ct','HEAD'],text=True).stdout.strip()
            manifest['source_date_epoch'] = epoch
            nav = ROOT / 'docs/make.jl'
            text = nav.read_text(encoding='utf-8')
            match = re.search(r'guides\s*=\s*\[(.*?)\]', text, re.S)
            if not match or not re.search(r'pages\s*=\s*\[\s*"[^"]+"\s*=>\s*"index.md"', text):
                raise SystemExit('Unsupported Documenter navigation: review source selection')
            guides = re.findall(r'"([\w-]+)"', match.group(1))
            if 'aop-comparison' not in guides:
                raise SystemExit('Final AOP comparison navigation is required before generation')
            navigation_guides = list(guides)
            guides.extend(guide for guide in APPENDICES if guide not in guides)
            sources = [DOCS / code / 'index.md'] + [DOCS / code / f'{x}.md' for x in guides]
            others = sorted(set(DOCS.rglob('*.md')) - set(sources))
            template = ROOT / 'docs/pdf/render.mjs'
            api_inputs = [ROOT / 'Project.toml', ROOT / 'docs/Project.toml', ROOT / 'docs/Manifest.toml',
                          *sorted((ROOT / 'src').rglob('*.jl'))]
            inputs = [nav, *sources, *others, *api_inputs, template, template.with_name('links.mjs'), template.with_name('mermaid.mjs'),
                      Path(__file__).resolve()]
            hashes = {p.relative_to(ROOT).as_posix(): digest(p) for p in inputs}
            manifest['inputs'] = hashes
            # Isolate Documenter's generated files; never instantiate, resolve or deploy.
            pdf_sources, link_mapping = prepare_sources(sources, others, work, documenter)
            manifest['link_mapping'] = link_mapping
            doc_inputs = {p.relative_to(ROOT).as_posix(): digest(p) for p in [nav, *sources, *others, *api_inputs]}
            doc_inputs['scripts/build_documentation_pdf.py'] = digest(Path(__file__).resolve())
            doc_inputs['link_mapping'] = link_mapping
            doc_manifest = work / 'documenter-manifest.json'
            html_root = work / 'documenter-html'
            script = work / 'build-documenter.jl'
            script.write_text(documenter_source(nav, pdf_sources, html_root),
                              encoding='utf-8', newline='\n')
            doc_command = [str(julia), '--startup-file=no', '--project=' + str(ROOT / 'docs'), str(script)]
            documenter.run(doc_command,cwd=ROOT)
            if any(digest(ROOT / p) != h for p,h in doc_inputs.items() if isinstance(h,str)):
                raise SystemExit('Documenter inputs changed during build')
            doc_manifest.write_text(json.dumps({'inputs':doc_inputs, 'command':doc_command, 'julia':julia_version, 'julia_executable':julia_identity}, indent=2) + '\n', encoding='utf-8', newline='\n')
            html_sources = [html_root / code / 'index.html'] + [html_root / code / f'{guide}.html' for guide in guides]
            manifest['inputs'] = hashes
        current = 'prepare'
        with stages['prepare'] as prepare:
            payload = {'title': language['title'], 'lang': language['lang'], 'edition': 'standard',
                       'sources': [{'path': p.relative_to(ROOT).as_posix(),
                                    'text': p.read_text(encoding='utf-8'),
                                    'html': html.read_text(encoding='utf-8')} for p, html in zip(sources, html_sources)]}
            request = work / 'render-input.json'
            request.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n', encoding='utf-8', newline='\n')
            prepared = work / 'document.md'
            prepare_command = [shutil.which('node') or 'node', str(template), str(request),
                               str(args.node_modules.resolve()), str(args.chromium.resolve()), str(prepared)]
            if mermaid_js is not None:
                prepare_command.extend(['--mermaid-js', str(mermaid_js)])
            prepare.run(prepare_command)
            verify_inputs()
            manifest['prepared_sha256'] = digest(prepared)
        manifest['preparation_status'] = 'PASS'
        pfpdf_version = None
        command = [*pfpdf,'--input',str(prepared),'--output',str(output),'--template',str(pdf_template)]
        if not args.prepare_only:
            current = 'render'
            with stages['render'] as render:
                version = render.run([*pfpdf,'--version'],text=True)
                pfpdf_version = version.stdout.strip()
                manifest['pfpdf_version'] = pfpdf_version
                if pfpdf_version.split()[-1:] != [PFPDF_VERSION]:
                    raise CommandFailure('INVALID_OUTPUT',version.args,{},f'pfpdf {PFPDF_VERSION} is required; got {pfpdf_version}')
                output.parent.mkdir(parents=True,exist_ok=True)
                pending = output.with_name('.'+output.name+'.'+uuid.uuid4().hex+'.pending.pdf')
                with pending.open('xb'):
                    pass
                pending_identity = identity(pending)
                command = [*pfpdf,'--input',str(prepared),'--output',str(pending),'--template',str(pdf_template)]
                render.run(command,env={**os.environ,'SOURCE_DATE_EPOCH':epoch})
                if pending.is_symlink() or not pending.is_file() or identity(pending)!=pending_identity:
                    raise CommandFailure('INVALID_OUTPUT',command,{},'Renderer replaced its owned pending file')
                with pending.open('rb') as pdf:
                    if pdf.read(5)!=b'%PDF-' or pending.stat().st_size<=5:
                        raise CommandFailure('INVALID_OUTPUT',command,{},'pfpdf did not produce a PDF candidate')
                verify_inputs()
                if template_hashes != {name: digest(pdf_template / name) for name in template_files}:
                    raise CommandFailure('INPUT_CHANGED',command,{},'PDF template changed during generation; candidate invalid')
                render.check()
                try:
                    os.link(pending,output)
                except OSError as error:
                    raise CommandFailure('INVALID_OUTPUT',command,{},f'Cannot publish PDF without clobbering: {error}') from error
                published_identity = pending_identity
                try:
                    remove_owned(pending,pending_identity)
                except OSError as error:
                    raise CommandFailure('CLEANUP_FAILED',command,{},str(error)) from error
                pending = None
                render.check()
        manifest.update({'edition': 'standard', 'language': args.language, 'inputs': hashes,
                    'renderer': PFPDF,
                    'pfpdf_version': pfpdf_version,
                    'chromium_sha256': browser_hash,
                    'source_date_epoch': epoch,
                    'prepared_sha256': digest(prepared),
                    'prepare_command': prepare_command,
                    'build_status': 'NOT_RUN' if args.prepare_only else 'PASS',
                    'semantic_review': 'NOT_RUN', 'visual_review': 'NOT_RUN',
                    'output': (output.relative_to(ROOT) if output.is_relative_to(ROOT) else output).as_posix(),
                    'output_sha256': None,
                    'python': sys.version, 'platform': sys.platform, 'command': command,
                    'julia': julia_version,
                    'julia_executable': julia_identity,
                    'mermaid_js': None if mermaid_js is None else {'path': str(mermaid_js), 'sha256': MERMAID_SHA256},
                    'node_modules': str(args.node_modules.resolve()),
                    'chromium': str(args.chromium.resolve()),
                    'documenter_execution': 'EXECUTED',
                    'documenter_html_hashes': {p.relative_to(html_root).as_posix():digest(p) for p in html_sources},
                    'link_mapping': link_mapping,
                    'navigation_sources': [f'docs/src/{code}/index.md', *[f'docs/src/{code}/{g}.md' for g in navigation_guides]],
                    'appendix_sources': [f'docs/src/{code}/{g}.md' for g in APPENDICES],
                    'excluded_duplicate_entries': [language['readme']],
                    'source_count': len(sources)})
        manifest['preparation_status'] = 'PASS'
        if not args.prepare_only and identity(output)!=published_identity:
            raise CommandFailure('INVALID_OUTPUT',command,{},'Published output was replaced')
        manifest['output_sha256'] = None if args.prepare_only else digest(output)
        save_manifest()
        print(f'Prepared {len(sources)} sources; build={manifest["build_status"]}; manifest: {work / "build-manifest.json"}')
    except BaseException as error:
        primary = dict(kind=getattr(error,'kind','INTERRUPTED' if isinstance(error,KeyboardInterrupt) else 'START_ERROR' if isinstance(error,OSError) else 'INPUT_CHANGED'),
                       stage=current,command=getattr(error,'command',[]),message=str(error),
                       limit_seconds=stages[current].limit,
                       elapsed_seconds=stages[current].record.get('elapsed_seconds'),
                       exit_code=(getattr(error,'evidence',None) or {}).get('returncode'),
                       cleanup_errors=list(stages[current].record['cleanup_errors']),
                       log=str(stages[current].log_path))
        manifest.update(build_status='FAIL',output_sha256=None,failure=primary)
        stages[current].record['status'] = 'FAIL'
        stages[current].record.setdefault('failure',primary)
        for path,owned in [(pending,pending_identity),(output,published_identity)]:
            if path is not None and owned is not None:
                try:
                    remove_owned(path,owned)
                except OSError as cleanup_error:
                    manifest['cleanup_errors'].append(dict(path=str(path),error=str(cleanup_error)))
        try:
            save_manifest()
        except OSError as manifest_error:
            print(f'Cannot write failure manifest: {manifest_error}',file=sys.stderr)
        if isinstance(error,KeyboardInterrupt):
            raise
        raise SystemExit(f'PDF build failed: {primary["kind"]}: {error}; see {work}') from error


if __name__ == '__main__':
    main()
