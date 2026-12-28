"""Serialize verification runners and bound their logs and disk use.

Imported by verification runners as scripts.build.artifacts; any other module
path loads a second copy whose BudgetExceeded and patch targets differ.
session() takes the store lock, binds output directories under build/ to
entries in PRISM_VERIFY_ROOT (default build/verification) and writes
usage.json when the owning session ends.
bind(..., generated=True) also accepts a fresh external model directory; the
budget covers its managed model while the caller retains result files separately.
execute() runs one command with a deadline and keeps the last LOG_LIMIT bytes
of output. Periodic checks and a final session scan enforce PRISM_VERIFY_BUDGET_MIB
(default 2048) and FILE_COUNT_LIMIT. Unsafe bindings, tool failures and an
exhausted budget raise."""
from contextlib import contextmanager, suppress
from collections import deque
import fcntl
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import resource
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[2]
LOG_LIMIT = 256 * 1024  # bytes of each command's output tail written to its log
FILE_LIMIT = 256 * 1024 * 1024  # RLIMIT_FSIZE for every process in a session
FILE_COUNT_LIMIT = 16384  # files and directories the store may hold
HDL_SUFFIXES = ('.v', '.sv', '.vh', '.svh')
SIMULATION_ERROR = re.compile(rb'\b(?:FAIL|FAILED)\b|CSR_CHECK\|FAIL\||^(?:# )?(?:Fatal:|Error:|ERROR:)', re.M)
# Make macros that set a Verilator model's compiler, its flags or its libraries.
COMPILER_MACROS = {'CXX', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS', 'LDLIBS', 'OPT_FAST', 'OPT_SLOW',
                   'OPT_GLOBAL', 'OPT', 'M32', 'USER_CPPFLAGS', 'USER_LDFLAGS', 'USER_LDLIBS'}


class BudgetExceeded(RuntimeError):
    pass


def skip_line(line):
    """Normalize a runner or bench SKIP line to 'SKIP ...', or return None."""
    line = line.rstrip('\r')
    if line.startswith('SKIP '):
        return line
    if line.startswith('SKIP:'):
        detail = line[5:].lstrip()
        return f'SKIP {detail}' if detail else 'SKIP'
    return None


def emit_bench_skips(text):
    """Print each normalized SKIP line from a bench log to stdout."""
    for line in text.splitlines():
        skipped = skip_line(line)
        if skipped is not None:
            print(skipped, flush=True)


def measure(path):
    """Return the disk bytes and the number of files and directories under path.

    Linked files count their bytes once. execute calls this around every
    command, so it takes entry types from the directory listing."""
    total = 0
    count = 0
    seen = set()
    pending = [path]
    while pending:
        directory = pending.pop()
        try:
            with os.scandir(directory) as listing:
                entries = list(listing)
            total += os.stat(directory).st_blocks * 512
        except OSError:
            continue
        count += 1
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                pending.append(entry.path)
                continue
            if entry.is_symlink():
                count += not entry.is_dir()
                continue
            count += 1
            try:
                status = entry.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            key = (status.st_dev, status.st_ino)
            if key not in seen:
                seen.add(key)
                total += status.st_blocks * 512
    return total, count


def size(path):
    return measure(path)[0]


def descendants(pid):
    result = []
    try:
        tasks = list(Path(f'/proc/{pid}/task').iterdir())
    except OSError:
        return result
    children = set()
    for task in tasks:
        try:
            children.update((task / 'children').read_text().split())
        except OSError:
            pass
    for child in children:
        result += descendants(int(child))
        result.append(int(child))
    return result


def stop_descendants(pid):
    targets = descendants(pid)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for child in targets:
            try:
                os.kill(child, sig)
            except ProcessLookupError:
                pass
        if targets and sig == signal.SIGTERM:
            time.sleep(.05)


def terminate(process):
    """Stop and reap the producer and its compiler/simulator descendants."""
    if process is None:
        return
    targets = descendants(process.pid) + [process.pid]
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            pass
        for pid in targets:
            if pid == process.pid and process.poll() is not None:
                continue
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        if sig == signal.SIGTERM:
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
    process.wait()


class TailLog:
    """Drain a process continuously while retaining a bounded diagnostic tail."""

    def __init__(self, pipe, path, *, live=False):
        self.path = Path(path)
        self.parts = deque()
        self.length = 0
        self.pipe = pipe
        self.live = live
        self.error_seen = False
        self.thread = threading.Thread(target=self._drain, daemon=True)
        self.thread.start()

    def _drain(self):
        previous = b''
        start = 0
        read = getattr(self.pipe, 'read1', self.pipe.read)
        while data := read(8192):
            if self.live:
                destination = getattr(sys.stdout, 'buffer', None)
                if destination is None:
                    sys.stdout.write(data.decode(errors='replace'))
                    sys.stdout.flush()
                else:
                    destination.write(data)
                    destination.flush()
            # A pipe read can split a marker or end halfway through a word.
            # Wait for a following byte or EOF to confirm its right boundary.
            window = previous + data
            match = SIMULATION_ERROR.search(window, start)
            self.error_seen |= match is not None and match.end() < len(window)
            # Keep more than the longest marker. After trimming, byte zero
            # supplies left context so the cut cannot invent a line start.
            previous = window[-64:]
            start = int(len(window) > len(previous))
            self.parts.append(data)
            self.length += len(data)
            while self.length > LOG_LIMIT:
                excess = self.length - LOG_LIMIT
                first = self.parts.popleft()
                if len(first) > excess:
                    self.parts.appendleft(first[excess:])
                    self.length -= excess
                else:
                    self.length -= len(first)
        self.error_seen |= SIMULATION_ERROR.search(previous, start) is not None
        self.pipe.close()

    def finish(self):
        self.thread.join(timeout=5)
        if self.thread.is_alive():
            raise RuntimeError('Process output pipe did not close')
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.write_bytes(b''.join(self.parts))


def verification_root():
    root = Path(os.environ.get('PRISM_VERIFY_ROOT', ROOT / 'build/verification')).resolve()
    if any(character.isspace() for path in (ROOT, root) for character in str(path)):
        raise ValueError('Repository and verification store paths must not contain whitespace')
    return root


def output_key(alias):
    return hashlib.sha256(str(alias).encode()).hexdigest()[:24]


def is_output_binding(target, key):
    return target.is_absolute() and target.parts[-2:] == ('outputs', key)


def output_path(path):
    """Resolve a user output path while preserving a verification store's alias."""
    alias = path.parent.resolve() / path.name
    try:
        target = alias.readlink()
    except OSError:
        return alias.resolve()
    if is_output_binding(target, output_key(alias)):
        return alias
    return alias.resolve()


# Commands and stream comparisons open separate handles to the same store.
_last_check = {}


class ArtifactStore:
    """Bounded generated-output store with active-entry protection and LRU eviction."""

    def __init__(self):
        self.root = verification_root()
        if ROOT.is_relative_to(self.root) or (self.root.is_relative_to(ROOT) and not self.root.is_relative_to(ROOT / 'build')):
            raise ValueError('A verification store inside the project must be below build/')
        self.limit = int(os.environ.get('PRISM_VERIFY_BUDGET_MIB', '2048')) * 1024**2
        if self.limit < 16 * 1024**2:
            raise ValueError('Verification budget must be at least 16 MiB')
        self.target = self.limit - 64 * 1024  # Leave room for final diagnostics/accounting.
        self.root.mkdir(parents=True, exist_ok=True)
        for name in ('outputs', 'cache', 'tmp', 'active', 'blobs'):
            (self.root / name).mkdir(exist_ok=True)

    def protected(self, root=None):
        active = (root or self.root) / 'active'
        return {p.read_text().strip() for p in active.iterdir() if p.is_file()} if active.is_dir() else set()

    def check_progress(self):
        """Only a session guarantees a final scan after short commands."""
        self.check(interval=.1 if os.environ.get('PRISM_VERIFY_SESSION') else 0)

    def check(self, *, interval=0):
        started = time.monotonic()
        # Leave time for the runner between walks and cap the extra delay so checks catch growth.
        last, duration = _last_check.get(self.root, (float('-inf'), 0.))
        delay = max(interval, min(5, 10 * duration))
        if interval and started - last < delay:
            return
        with (self.root / '.metadata.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self._check()
        finished = time.monotonic()
        _last_check[self.root] = finished, finished - started

    def _check(self):
        """Evict unprotected entries, least recently used first, until the store
        is within its byte target and FILE_COUNT_LIMIT; raise naming the limit it
        cannot meet. Every entry counts toward FILE_COUNT_LIMIT, which therefore
        also bounds the number of entries."""
        protected = self.protected()
        entries = [p for kind in ('outputs', 'cache') for p in (self.root / kind).iterdir() if p.is_dir()]
        self.collect_blobs()
        used, files = measure(self.root)
        for p in sorted(entries, key=lambda p: p.stat().st_mtime_ns):
            if used <= self.target and files <= FILE_COUNT_LIMIT:
                break
            if str(p) in protected:
                continue
            self.remove(p)
            # Another model may still reference a removed model's binary.
            used, files = measure(self.root)
        if used > self.target:
            raise BudgetExceeded(f'Verification exceeded its {self.limit // 1024**2} MiB disk budget; '
                                 'active work stopped. Increase PRISM_VERIFY_BUDGET_MIB to retry.')
        if files > FILE_COUNT_LIMIT:
            raise BudgetExceeded(f'Verification exceeded its {FILE_COUNT_LIMIT}-file store limit; active work '
                                 'stopped. Run fewer benches per command, or without '
                                 'PRISM_VERIFY_KEEP_MODELS=1, to retry.')

    def remove(self, path):
        marker = path / '.binding.json'
        if marker.exists():
            alias = Path(json.loads(marker.read_text())['alias'])
            if alias.is_symlink() and alias.resolve() == path:
                alias.unlink()
                parent = alias.parent
                while parent.is_relative_to(ROOT / 'build') and parent != ROOT / 'build':
                    try:
                        parent.rmdir()
                    except OSError:
                        break
                    parent = parent.parent
        shutil.rmtree(path)
        self.collect_blobs()

    def collect_blobs(self):
        """Discard canonical binaries once no model references them."""
        for blob in (self.root / 'blobs').iterdir():
            if blob.stat().st_nlink == 1:
                blob.unlink()

    def deduplicate(self, binary):
        """Replace a managed model binary with a link to its content-addressed copy."""
        if not binary.resolve().is_relative_to(self.root):
            return
        temporary = binary.with_name(f'st{uuid.uuid4().hex}')
        try:
            with (self.root / '.metadata.lock').open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with binary.open('rb') as stream:
                    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
                blob = self.root / 'blobs' / digest
                try:
                    os.link(binary, blob)
                except FileExistsError:
                    if not binary.samefile(blob) and binary.stat().st_mode == blob.stat().st_mode:
                        try:
                            os.link(blob, temporary)
                            os.replace(temporary, binary)
                        finally:
                            temporary.unlink(missing_ok=True)
        except OSError:
            # The binary remains usable on filesystems without hardlink support.
            pass

    def bind(self, path, *, generated=False):
        """Bind an output alias and protect its active entry.

        generated also permits a fresh model directory outside the checkout.
        An unmanaged ordinary directory at that path is preserved and rejected; the
        caller must choose a fresh path rather than adopt unrelated files.
        """
        alias = Path(os.path.abspath(path))
        if generated:
            location = alias.parent.resolve() / alias.name
            if ROOT.is_relative_to(location) or (
                    location.is_relative_to(ROOT) and not location.is_relative_to(ROOT / 'build')):
                raise ValueError('Generated model output must stay outside maintained sources')
        if alias.is_relative_to(self.root):
            if not any(alias.is_relative_to(self.root / k) for k in ('outputs', 'cache', 'tmp')):
                raise ValueError('Managed output must be inside outputs/, cache/ or tmp/, not the store root')
            alias.mkdir(parents=True, exist_ok=True)
            for target in (alias, *alias.parents):
                if target.parent in (self.root / 'outputs', self.root / 'cache'):
                    key = hashlib.sha256(str(target).encode()).hexdigest()[:24]
                    (self.root / 'active' / key).write_text(str(target))
                    os.utime(target, None)
                    break
            return alias
        if not generated and not alias.is_relative_to(ROOT / 'build'):
            raise ValueError(f'Verification output must be under {ROOT / "build"} or {self.root}')
        if self.root.is_relative_to(alias):
            raise ValueError('An output directory cannot contain the verification store')
        # Derive the store entry from the alias so repeat runs resolve to one target.
        key = output_key(alias)
        target = self.root / 'outputs' / key
        if alias.is_symlink() and alias.resolve() != target:
            # Another store's link for this alias moves here once that store releases it.
            previous = alias.readlink()
            if not is_output_binding(previous, key):
                raise ValueError(f'Output alias points outside its managed location: {alias}')
            if str(previous) in self.protected(previous.parent.parent):
                raise ValueError(f'Output alias {alias} is active in verification store {previous.parent.parent}')
            alias.unlink()
        if not alias.is_symlink():
            if alias.exists():
                if generated:
                    raise ValueError(f'Generated model directory already exists; choose a fresh output: {alias}')
                if target.exists():
                    raise ValueError(f'Two verification outputs collide: {alias}')
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.move(str(alias), str(target))
            alias.parent.mkdir(parents=True, exist_ok=True)
            alias.symlink_to(target, target_is_directory=True)
        target.mkdir(parents=True, exist_ok=True)
        (target / '.binding.json').write_text(json.dumps({'alias': str(alias)}))
        os.utime(target, None)
        (self.root / 'active' / key).write_text(str(target))
        return alias

    def cache(self, key):
        name = hashlib.sha256(key.encode()).hexdigest()[:24]
        path = self.root / 'cache' / name
        path.mkdir(parents=True, exist_ok=True)
        os.utime(path, None)
        (self.root / 'active' / ('cache-' + name)).write_text(str(path))
        return path

    def emergency_cleanup(self):
        # Called only after children have stopped. A budget error must not leave
        # the oversized partial build behind to break every subsequent run.
        for name in ('tmp',):
            shutil.rmtree(self.root / name, ignore_errors=True)
            (self.root / name).mkdir()
        self.collect_blobs()
        entries = sorted([p for kind in ('outputs', 'cache') for p in (self.root / kind).iterdir()],
                       key=lambda p: p.stat().st_mtime_ns)
        for p in entries:
            used, files = measure(self.root)
            if used <= self.target and files <= FILE_COUNT_LIMIT:
                break
            if p.is_dir():
                self.remove(p)


def store():
    return ArtifactStore()


def _nested(root):
    """Only descendants of the live lock owner can reuse its session."""
    try:
        state = json.loads((root / 'session.json').read_text())
        if state['token'] != os.environ.get('PRISM_VERIFY_SESSION'):
            return False
        pid = os.getpid()
        while pid > 1:
            if pid == state['pid']:
                return True
            pid = int(Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[1])
    except (OSError, ValueError, KeyError):
        pass
    return False


@contextmanager
def session(outputs=()):
    """Serialize runners; nested descendants reuse the owner lock and protected outputs."""
    budget = store()
    nested = _nested(budget.root)
    lock = None
    owner = False
    handlers = {}
    previous = {k: os.environ.get(k) for k in ('PRISM_VERIFY_SESSION', 'TMPDIR')}
    old_core = resource.getrlimit(resource.RLIMIT_CORE)
    old_file = resource.getrlimit(resource.RLIMIT_FSIZE)
    try:
        # The owner holds the filesystem lock. Descendant runners inherit its
        # session and can reach the same outputs without reacquiring it.
        if not nested:
            lock = (budget.root / '.lock').open('a')
            fcntl.flock(lock, fcntl.LOCK_EX)
            owner = True
            if threading.current_thread() is threading.main_thread():
                def interrupted(signum, frame):
                    stop_descendants(os.getpid())
                    if signum == signal.SIGINT:
                        raise KeyboardInterrupt
                    raise SystemExit(128 + signum)
                for sig in (signal.SIGINT, signal.SIGTERM):
                    handlers[sig] = signal.signal(sig, interrupted)
            for p in (budget.root / 'active').iterdir():
                p.unlink()
            token = uuid.uuid4().hex
            (budget.root / 'session.json').write_text(json.dumps({'pid': os.getpid(), 'token': token}))
            os.environ['PRISM_VERIFY_SESSION'] = token
        os.environ['TMPDIR'] = str(budget.root / 'tmp')
        resource.setrlimit(resource.RLIMIT_CORE, (0, old_core[1]))
        resource.setrlimit(resource.RLIMIT_FSIZE, (min(FILE_LIMIT, old_file[1]) if old_file[1] >= 0 else FILE_LIMIT, old_file[1]))
        for p in outputs:
            budget.bind(p)
        yield budget
        budget.check()
    finally:
        if owner:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
            stop_descendants(os.getpid())
            for p in (budget.root / 'active').iterdir():
                p.unlink()
            budget.emergency_cleanup()
            (budget.root / 'usage.json').write_text(json.dumps({'budget_bytes': budget.limit,
                'retained_bytes': size(budget.root), 'log_limit_bytes': LOG_LIMIT,
                'per_file_limit_bytes': FILE_LIMIT}, indent=2) + '\n')
        resource.setrlimit(resource.RLIMIT_CORE, old_core)
        resource.setrlimit(resource.RLIMIT_FSIZE, old_file)
        for k, v in previous.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        if lock:
            lock.close()


def execute(command, log, *, cwd=ROOT, timeout=180, env=None, live=False, check_output=True):
    """Enforce deadline/budget, drain logs and reap the producer tree on every exit path.

    A Verilator --binary build into --Mdir starts from a directory without the
    files an earlier build generated there (clear_model) and ends compacted."""
    budget = store()
    keep = keep_models()
    model = None
    if '--binary' in command and '--Mdir' in command:
        model = Path(cwd) / command[command.index('--Mdir') + 1]
    completed = False
    try:
        if model is not None:
            clear_model(model, command)
        budget.check_progress()
        process = subprocess.Popen(list(map(str, command)), cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
        tail = None
        try:
            tail = TailLog(process.stdout, log, live=live)
            deadline = time.monotonic() + timeout
            while process.poll() is None:
                budget.check(interval=.1)
                if time.monotonic() > deadline:
                    raise subprocess.TimeoutExpired(command, timeout)
                # Return as soon as a short command exits.
                with suppress(subprocess.TimeoutExpired):
                    process.wait(timeout=.1)
        finally:
            terminate(process)
            if tail is not None:
                tail.finish()
            else:
                process.stdout.close()
        if process.returncode:
            gcc = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
            if Path(command[0]).name == Path(gcc).name:
                from scripts.firmware import compiler_diagnostic
                message = compiler_diagnostic(command[0], Path(log).read_text(errors='replace'), log)
                if message:
                    raise ValueError(message)
            raise RuntimeError(f'Command failed ({process.returncode}); see {log}')
        if check_output and Path(command[0]).name == 'simulate' and tail.error_seen:
            raise RuntimeError(f'Simulator reported a failure; see {log}')
        if model is not None:
            compact_model(model, command)
        budget.check_progress()
        completed = True
        return tail
    finally:
        if model is not None and not completed and not keep:
            clear_model(model, command)


def keep_models():
    """Select retained Verilator compile inputs for debugging generated C++ and compiler output."""
    keep = os.environ.get('PRISM_VERIFY_KEEP_MODELS', '0')
    if keep not in ('0', '1'):
        raise ValueError('PRISM_VERIFY_KEEP_MODELS must be 0 or 1')
    return keep == '1'


def retained_model_input(path):
    """Preserve caller diagnostics, freshness markers and generated HDL inputs."""
    return (path.name == 'generated' or path.suffix in ('.log', '.json', '.sha256', '.stamp')
            or (path.suffix == '.txt' and not path.name.startswith(('V', 'verilated', 'st'))))


def clear_model(directory, command):
    """Clear a model's owned build directory before compiling with the requested flags."""
    if not directory.is_dir():
        return
    words = list(map(str, command))
    executable = words[words.index('-o') + 1] if '-o' in words else None
    for p in directory.iterdir():
        if p.name != executable and retained_model_input(p):
            continue
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p)
        else:
            p.unlink()


def compact_model(directory, command=()):
    """Keep linked executables, the Verilator dependency list and caller inputs."""
    if keep_models():
        return
    words = list(map(str, command))
    executable = words[words.index('-o') + 1] if '-o' in words else None
    binaries = []
    for p in directory.iterdir():
        if retained_model_input(p) or p.name.endswith('__ver.d'):
            continue
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p)
        elif (not p.is_symlink() and p.is_file() and p.stat().st_mode & 0o111
              and (p.name == executable or (not p.name.startswith(('st', 'verilated'))
                   and p.suffix not in ('.gch', '.o', '.a', '.cpp', '.h', '.mk', '.d')))):
            binaries.append(p)
        else:
            p.unlink()
    strip = shutil.which('strip')
    for binary in binaries:
        # A canonical hardlink is immutable; strip before sharing its inode.
        if strip and binary.stat().st_nlink == 1:
            try:
                with binary.open('rb') as stream:
                    elf = stream.read(4) == b'\x7fELF'
                if elf:
                    subprocess.run([strip, '--strip-unneeded', binary], check=False,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            except OSError:
                pass
        if binary.name == 'simulate':
            store().deduplicate(binary)


def verilator_jobs():
    """Parallel C++ compile jobs for one Verilator model build (--build-jobs).

    JOBS sets the count; the default is the number of CPUs this process may
    run on. Verilation keeps Verilator's default single job: -j would also
    start --verilate-jobs threads, and Verilator 5.020 can abort after a
    successful link while tearing down that thread pool. compile_model leaves
    the count out of the model fingerprint."""
    value = os.environ.get('JOBS')
    if value is None:
        return len(os.sched_getaffinity(0))
    if not value.isdigit() or int(value) < 1:
        raise ValueError(f'JOBS must be a positive integer, got {value!r}')
    return int(value)


def model_command(command):
    """The words of a Verilator command that decide the model: all but --build-jobs and its count."""
    words = list(map(str, command))
    if '--build-jobs' in words:
        index = words.index('--build-jobs')
        del words[index:index + 2]
    return words


def model_directory(root, top, command):
    """root/models/<top>-<hash>: one directory per Verilator command without --Mdir.

    Cases whose commands differ only in the job count share the model."""
    key = hashlib.sha256('\0'.join(model_command(command)).encode()).hexdigest()[:16]
    return Path(root) / 'models' / f'{top}-{key}'


def search_directories(words):
    """Verilator include and library directories in search order."""
    directories = []
    for previous, word in zip(['', *words], words):
        if previous in ('-I', '-y'):
            directories.append(word)
        elif word.startswith('-I') and len(word) > 2:
            directories.append(word[2:])
        elif word.startswith('+incdir+'):
            directories.extend(name for name in word.split('+')[2:] if name)
    return tuple(dict.fromkeys(ROOT / name for name in directories))


def search_listing(directories):
    """Direct HDL names can change which file supplies an include or library unit."""
    listing = []
    for directory in directories:
        try:
            names = sorted(entry.name for entry in os.scandir(directory) if entry.name.endswith(HDL_SUFFIXES))
        except OSError:
            names = None
        listing.append([str(directory), names])
    return json.dumps(listing).encode()


@lru_cache(maxsize=None)
def _file_digest(path, device, inode, size, modified, changed):
    # Every write or utime call sets the ctime to the current time and a
    # replacement by rename changes the inode, so a rewrite that keeps the size
    # and restores the mtime misses this per-process cache.
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def dependency_digest(directory, *, unchanged_since=None, search=()):
    """Digest of every file Verilator read for the model in directory.

    V<top>__ver.d lists those files after ' : ', including includes found
    through search paths and generated headers; relative names resolve from
    ROOT, the build's working directory. Returns None, so the model is not
    reused, when the list is missing or a listed file is gone, when a file
    changes while its digest is taken, or when unchanged_since (a filesystem
    timestamp) is given and the ctime of a file, or of a symbolic link naming
    it, is at or after it."""
    lists = list(directory.glob('*__ver.d'))
    if len(lists) != 1:
        return None
    return prerequisite_digest(lists[0].read_text(), unchanged_since, search=search)


def prerequisite_digest(text, unchanged_since=None, *, search=()):
    """Resolve the prerequisites in one Verilator dependency file against this checkout."""
    _, separator, prerequisites = text.partition(' : ')
    if not separator:
        return None
    digest = hashlib.sha256()
    earlier = {root: search[:index] for index, root in enumerate(search) if index}
    for name in sorted(set(prerequisites.split())):
        path = ROOT / name
        try:
            status = path.stat()
            key = (status.st_dev, status.st_ino, status.st_size, status.st_mtime_ns, status.st_ctime_ns)
            contents = _file_digest(str(path), *key)
            after = path.stat()
            link = path.lstat()
        except OSError:
            return None
        if (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) != key:
            return None
        if unchanged_since is not None and max(status.st_ctime_ns, link.st_ctime_ns) >= unchanged_since:
            return None
        digest.update(name.encode() + b'\0')
        digest.update(contents.encode())
        # The dependency list names the file that won the search. Check
        # that relative name in earlier roots without scanning entire trees.
        for root in path.parents:
            if root not in earlier or (root == path.parent and path.suffix in HDL_SUFFIXES):
                continue
            relative = path.relative_to(root)
            for directory in earlier[root]:
                candidate = directory / relative
                try:
                    if not candidate.is_file():
                        continue
                    if unchanged_since is not None and max(candidate.stat().st_ctime_ns,
                                                           candidate.lstat().st_ctime_ns) >= unchanged_since:
                        return None
                except OSError:
                    return None
                digest.update(str(candidate).encode() + b'\0')
    return digest.hexdigest()


def build_stamp(directory):
    """Touch directory/build.stamp until the filesystem clock passes its first
    time; return its mtime, the build start for dependency_digest.

    A file changed before the call has an earlier ctime, even within one
    timestamp tick, and one changed during the build has a ctime at or after
    the result. utime cannot set a ctime."""
    stamp = directory / 'build.stamp'
    stamp.touch()
    first = stamp.stat().st_mtime_ns
    started = first
    while started == first:
        time.sleep(.001)
        stamp.touch()
        started = stamp.stat().st_mtime_ns
    return started


def restore_model(archive, directory, command, log, fingerprint):
    """Check a CI model against this checkout before publishing its local identity."""
    try:
        with zipfile.ZipFile(archive) as saved:
            listing = saved.read('dependencies').decode()
            expected = saved.read('identity').decode()
            search = search_directories(list(map(str, command)))
            if expected.split() != [fingerprint, prerequisite_digest(listing, search=search)]:
                return False
            binary = saved.read('simulate')
            diagnostics = saved.read('compile.log')
    except (OSError, KeyError, ValueError, zipfile.BadZipFile):
        return False
    clear_model(directory, command)
    (directory / 'Vmodel__ver.d').write_text(listing)
    (directory / 'simulate').write_bytes(binary)
    (directory / 'simulate').chmod(0o755)
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_bytes(diagnostics)
    (directory / 'inputs.sha256').write_text(expected)
    os.utime(archive, None)
    return True


def save_model(archive, directory, log):
    """Store only the compiler outputs. The CI cache compresses the archive in transit."""
    archive.parent.mkdir(parents=True, exist_ok=True)
    temporary = archive.with_suffix(f'.{uuid.uuid4().hex}')
    try:
        with zipfile.ZipFile(temporary, 'w') as saved:
            saved.write(directory / 'inputs.sha256', 'identity')
            saved.write(next(directory.glob('*__ver.d')), 'dependencies')
            saved.write(directory / 'simulate', 'simulate')
            saved.write(log, 'compile.log')
        temporary.replace(archive)
    finally:
        temporary.unlink(missing_ok=True)


def compile_model(command, log, *, inputs=(), timeout=900):
    """Build the model unless an earlier build in its --Mdir has the same inputs.

    inputs.sha256 holds two digests. The first covers the command without its
    --build-jobs count, the tools, the HDL file names in the command's search
    directories (search_listing), this file and the caller's extra inputs.
    The second covers every file the build read, from its V<top>__ver.d
    (dependency_digest), so an edit rebuilds only the models that read the
    edited file. A build starts from a cleared directory (execute) and
    publishes the digests only when no file it read changed while it ran.
    Compacted models reuse the linked binary; with PRISM_VERIFY_KEEP_MODELS=1
    a compacted model rebuilds once to retain its compile inputs. Returns
    True when it built the model and False when it reused it.
    """
    directory = Path(command[command.index('--Mdir') + 1])
    identity = directory / 'inputs.sha256'
    words = model_command(command)
    digest = hashlib.sha256('\0'.join(words).encode())
    digest.update(tool_identity())
    search = search_directories(words)
    digest.update(search_listing(search))
    digest.update(Path(__file__).read_bytes())
    for path in sorted(set(map(Path, inputs))):
        digest.update(str(path).encode())
        digest.update(path.read_bytes())
    fingerprint = digest.hexdigest()
    recorded = identity.read_text().split() if identity.exists() else []
    if ((directory / 'simulate').exists() and recorded[:1] == [fingerprint]
            and (not keep_models() or any(directory.glob('*.mk')))
            and recorded[1:] == [dependency_digest(directory, search=search)]):
        return False
    identity.unlink(missing_ok=True)
    directory.mkdir(parents=True, exist_ok=True)
    archive = None
    if os.environ.get('PRISM_CI_MODELS') and not keep_models():
        archive = Path(os.environ['PRISM_CI_MODELS']) / f'{fingerprint}.zip'
        if restore_model(archive, directory, command, Path(log), fingerprint):
            budget = store()
            budget.deduplicate(directory / 'simulate')
            budget.check()
            return False
    print(f'Building model {directory}', flush=True)
    started = build_stamp(directory)
    try:
        execute(command, log, timeout=timeout, env=verilator_environment())
        dependencies = dependency_digest(directory, unchanged_since=started, search=search)
    finally:
        (directory / 'build.stamp').unlink(missing_ok=True)
    if dependencies is not None:
        identity.write_text(f'{fingerprint}\n{dependencies}\n')
        if archive is not None:
            save_model(archive, directory, log)
    return True


# Simulation models build despite lint warnings, which make lint reports, but an
# elaboration $error marks parameters that the RTL does not support.
MODEL_WARNINGS = ('-Wno-fatal', '-Werror-USERERROR')


def compiler_flags(opt_fast='-O1', opt_slow='-O0'):
    """Pass the compiler and optimization macros through the generated makefile.

    Verilator compiles start-up code, which runs once, with OPT_SLOW and the
    rest with OPT_FAST."""
    compiler = os.environ.get('CXX', 'g++')
    flags = ['-MAKEFLAGS', f'CXX={compiler}', '-MAKEFLAGS', f'LINK={compiler}']
    assigned = {word.split('=', 1)[0] for word in compiler_assignments()}
    for key, default in (('OPT_FAST', opt_fast), ('OPT_SLOW', opt_slow)):
        if key not in assigned:
            # A makefile assignment overrides an exported variable, so propagate it explicitly.
            flags.extend(['-MAKEFLAGS', f'{key}={os.environ.get(key, default)}'])
    return flags


def make_flag_words(flags):
    """Split GNU Make flags without treating literal quotes as shell syntax."""
    return re.findall(r'(?:\\[\s\S]|[^\s\\])+', flags)


def compiler_assignments():
    """The COMPILER_MACROS assignments among the words of MAKEFLAGS, as Make escaped them.

    GNU Make also puts flags, jobserver descriptors and the command's other
    assignments, such as PROGRAM or CONFIG, in MAKEFLAGS."""
    words = make_flag_words(os.environ.get('MAKEFLAGS', ''))
    return [word for word in words if word.split('=', 1)[0] in COMPILER_MACROS]


def verilator_environment():
    """Environment for a Verilator model build.

    MAKEFLAGS keeps only compiler_assignments, so an outer make's -j or
    jobserver cannot replace the --build-jobs count (JOBS).
    OBJCACHE prefixes every compiler command in Verilator's makefile. It
    defaults to objcache.sh when ccache is installed; an empty value turns it off.
    CCACHE_PCH_EXTSUM makes ccache read the .sum files that objcache.sh writes.
    The sloppiness settings let ccache store files that use Verilator's
    precompiled header and include headers written just before the compile.
    Verilator finishes every generated header before Make starts the compiler."""
    environment = {key: value for key, value in os.environ.items() if key not in ('MAKEFLAGS', 'MFLAGS')}
    assignments = compiler_assignments()
    if assignments:
        environment['MAKEFLAGS'] = '-- ' + ' '.join(assignments)
    if 'OBJCACHE' not in environment and shutil.which('ccache'):
        environment['OBJCACHE'] = shlex.quote(str(Path(__file__).with_name('objcache.sh')))
        environment.setdefault('CCACHE_PCH_EXTSUM', '1')
    if environment.get('OBJCACHE'):
        environment.setdefault('CCACHE_SLOPPINESS',
                               'pch_defines,time_macros,include_file_mtime,include_file_ctime')
    return environment


def tool_identity():
    """Compiler replacement or environment flags must invalidate model caches."""
    keys = ('VERILATOR', 'VERILATOR_ROOT', 'VERILATOR_BIN', 'CXX', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS',
            'OPT', 'M32', 'USER_CPPFLAGS', 'USER_LDFLAGS', 'USER_LDLIBS')
    data = {'environment': {k: os.environ.get(k) for k in keys}, 'tools': []}
    data['environment']['MAKEFLAGS'] = '\0'.join(compiler_assignments()) or None
    for key in ('OPT_FAST', 'OPT_SLOW', 'OPT_GLOBAL', 'LDLIBS'):
        if key in os.environ:
            data['environment'][key] = os.environ[key]
    for tool in (os.environ.get('VERILATOR', 'verilator'), os.environ.get('VERILATOR_BIN', 'verilator_bin'),
                 os.environ.get('CXX', 'g++'), 'make'):
        resolved = shutil.which(tool)
        if resolved:
            path = Path(resolved).resolve()
            stat = path.stat()
            data['tools'].append((str(path), stat.st_size, stat.st_mtime_ns))
        else:
            data['tools'].append((tool, None))
    return json.dumps(data, sort_keys=True).encode()


def finish_case(work, *, passed, keep=16):
    """Discard successful trace/dump artifacts and retain the most recent case directories."""
    if passed:
        for pattern in ('*.hex', 'spike.mask', 'spike-ram.bin', '*.csv', '*.mem', '*.o'):
            for p in work.glob(pattern):
                p.unlink()
    os.utime(work, None)
    siblings = sorted([p for p in work.parent.iterdir() if p.is_dir() and not p.is_symlink()],
                      key=lambda p: p.stat().st_mtime_ns, reverse=True)
    for old in siblings[keep:]:
        if old != work:
            shutil.rmtree(old)
    store().check_progress()


def reset_case(work):
    """Invalidate saved comparison and metric outputs before a new attempt."""
    for name in ('rtl.csv', 'rtl.hex', 'spike.csv', 'spike.hex', 'spike.mask', 'spike-ram.bin', 'caches.csv',
                 'comparison.txt', 'stream.json', 'failure.json', 'metrics.json', 'sample.hex'):
        (work / name).unlink(missing_ok=True)
