"""Generate a component's HDL from a pinned upstream generator inside the build.

A component manifest's [generator] table pins an upstream Git commit, the tools
that its generator needs and the SHA-256 of every file it produces.
Components.sources calls outputs() for a component that a build compiles, so a
design without such a component fetches nothing. The first call fetches the
commit and tools, runs the commands and keeps the checked outputs and licence
notices under build/upstream/. Later calls reuse them without a network.
"""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
SHA256 = re.compile(r'[0-9a-f]{64}\Z')
COMMIT = re.compile(r'[0-9a-f]{40}\Z')
PLACEHOLDER = re.compile(r'\{(source|downloads|output|component)\}')
GLOB = 'glob:'
SWITCH = 'GENERATE'


def _inside(value, label):
    if not isinstance(value, str) or not value or Path(value).is_absolute() or '..' in Path(value).parts:
        raise ValueError(f'{label} must be a relative path without ".."')
    return value


def _strings(values, label):
    if not isinstance(values, list) or not values or not all(isinstance(item, str) and item for item in values):
        raise ValueError(f'{label} must be a nonempty array of strings')
    return values


def validate(path, component):
    """Reject an incomplete pin before any command runs."""
    spec, label = component['generator'], f'{path}: generator'
    name = component.get('name')
    if not isinstance(name, str) or not re.fullmatch(r'[A-Za-z0-9_-]+', name):
        raise ValueError(f'{path}: a component with [generator] needs a name usable as a directory')
    if not isinstance(spec.get('repository'), str) or not spec['repository']:
        raise ValueError(f'{label}.repository must name the upstream Git repository')
    if not isinstance(spec.get('commit'), str) or not COMMIT.match(spec['commit']):
        raise ValueError(f'{label}.commit must be a full 40-digit commit')
    if not isinstance(spec.get('host'), str) or not spec['host']:
        raise ValueError(f'{label}.host must name the system and machine that the tools run on')
    outputs = spec.get('outputs')
    if not isinstance(outputs, dict) or not outputs:
        raise ValueError(f'{label}.outputs must map each generated file to its SHA-256')
    for output, digest in outputs.items():
        _inside(output, f'{label}.outputs.{output}')
        if Path(output).suffix not in ('.v', '.sv') or not isinstance(digest, str) or not SHA256.match(digest):
            raise ValueError(f'{label}.outputs.{output} needs a .v or .sv name and a 64-digit SHA-256')
    names = set()
    for index, download in enumerate(spec.get('downloads', [])):
        item = f'{label}.downloads[{index}]'
        if not isinstance(download.get('url'), str) or not download['url']:
            raise ValueError(f'{item}.url must be a nonempty string')
        if not isinstance(download.get('sha256'), str) or not SHA256.match(download['sha256']):
            raise ValueError(f'{item}.sha256 must be a 64-digit SHA-256')
        target = _inside(download.get('unpack', _file_name(download)), f'{item}.unpack')
        if target in names:
            raise ValueError(f'{item}: two downloads use the name {target}')
        names.add(target)
    commands = spec.get('commands')
    if not isinstance(commands, list) or not commands:
        raise ValueError(f'{label}.commands must list at least one command')
    for index, command in enumerate(commands):
        _strings(command, f'{label}.commands[{index}]')
    for notice in _strings(spec.get('notices'), f'{label}.notices'):
        _inside(notice, f'{label}.notices')
    for source in spec.get('inputs', []):
        if not (path.parent / _inside(source, f'{label}.inputs')).is_file():
            raise ValueError(f'{label}.inputs names a missing file: {source}')


def _file_name(download):
    return download['url'].rsplit('/', 1)[-1]


def _sha256(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def directory(path, component):
    """Directory of one pin's outputs, named by the pin and the component's own generator inputs."""
    spec = component['generator']
    key = hashlib.sha256(json.dumps(spec, sort_keys=True).encode())
    for source in spec.get('inputs', []):
        key.update((path.parent / source).read_bytes())
    return ROOT / 'build/upstream' / f'{component["name"]}-{key.hexdigest()[:16]}'


def _complete(target, spec):
    return (all((target / name).is_file() and _sha256(target / name) == digest
                for name, digest in spec['outputs'].items()) and
            all((target / 'notices' / notice).is_file() for notice in spec['notices']))


def unavailable(path, component):
    """Return why the outputs are absent when GENERATE=0 keeps them from being produced, else None."""
    if os.environ.get(SWITCH) != '0' or _complete(directory(path, component), component['generator']):
        return None
    return f'the generated {component["name"]} sources (build once without {SWITCH}=0)'


def missing(components, manifest):
    """Return the reason for each component in manifest's closure whose sources GENERATE=0 leaves absent."""
    records = [(path, components.records[path]) for path in components.closure(manifest)]
    return [reason for path, record in records if 'generator' in record
            for reason in [unavailable(path, record)] if reason]


def outputs(path, component):
    """Return the generated files of the component at path, producing them when they are absent."""
    path = Path(path).resolve()
    spec = component['generator']
    target = directory(path, component)
    if not _complete(target, spec):
        reason = unavailable(path, component)
        if reason:
            raise ValueError(f'{path}: needs {reason}')
        target.parent.mkdir(parents=True, exist_ok=True)
        # Parallel builds wait here, then find the first build's outputs.
        with (target.parent / f'.{target.name}.lock').open('w') as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            if not _complete(target, spec):
                _generate(path, component, target)
    return [target / name for name in spec['outputs']]


def _generate(path, component, target):
    spec, name = component['generator'], component['name']
    host = f'{platform.system()}-{platform.machine()}'.lower()
    if host != spec['host']:
        raise ValueError(f'{path}: the generator of {name} runs on {spec["host"]}, and this is {host}. Build {name} once '
                         f'on {spec["host"]}, then copy {target} to the same place here')
    print(f'Generating {name} from {spec["repository"]} at {spec["commit"][:12]}; later builds reuse the result', flush=True)
    with tempfile.TemporaryDirectory(prefix=f'.{name}-', dir=target.parent) as temporary:
        work = Path(temporary)
        places = {'source': work / 'source', 'downloads': work / 'downloads', 'output': work / 'output',
                  'component': path.parent}
        for place in ('source', 'downloads', 'output'):
            places[place].mkdir()
        _checkout(path, spec, places['source'])
        with ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda download: _download(path, download, places['downloads']), spec.get('downloads', [])))
        # Only the pinned tools and the system directories are visible, so a
        # user's own installation cannot change the result.
        environment = {'PATH': '/usr/bin:/bin', 'HOME': str(work), 'LANG': 'C.UTF-8', 'TMPDIR': str(work)}
        log = target.parent / f'{target.name}.log'
        with log.open('w') as stream:
            for command in spec['commands']:
                arguments = _expand(path, command, places)
                stream.write(' '.join(arguments) + '\n')
                stream.flush()
                result = subprocess.run(arguments, cwd=work, env=environment, stdout=stream, stderr=subprocess.STDOUT)
                if result.returncode:
                    raise ValueError(f'{path}: the generator of {name} failed ({result.returncode}); see {log}')
        kept = work / 'kept'
        for output, digest in spec['outputs'].items():
            produced = places['output'] / output
            if not produced.is_file():
                raise ValueError(f'{path}: the generator of {name} wrote no {output}; see {log}')
            actual = _sha256(produced)
            if actual != digest:
                raise ValueError(f'{path}: generated {output} has SHA-256 {actual}, but generator.outputs pins {digest}')
            _copy(produced, kept / output)
        for notice in spec['notices']:
            if not (places['source'] / notice).is_file():
                raise ValueError(f'{path}: generator.notices names a file missing upstream: {notice}')
            _copy(places['source'] / notice, kept / 'notices' / notice)
        shutil.rmtree(target, ignore_errors=True)
        kept.rename(target)


def _copy(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)


def _checkout(path, spec, source):
    # Git verifies the fetched objects against the pinned commit's hash.
    for arguments in (['init', '-q'], ['fetch', '-q', '--depth', '1', spec['repository'], spec['commit']],
                      ['-c', 'advice.detachedHead=false', 'checkout', '-q', 'FETCH_HEAD']):
        result = subprocess.run(['git', '-C', str(source), *arguments], capture_output=True, text=True)
        if result.returncode:
            raise ValueError(f'{path}: cannot fetch {spec["repository"]} at {spec["commit"]}. The first build of this '
                             f'component needs a network connection: {result.stderr.strip()}')


def _download(path, download, directory):
    file = directory / _file_name(download)
    try:
        with urllib.request.urlopen(download['url'], timeout=60) as response, file.open('wb') as stream:
            shutil.copyfileobj(response, stream)
    except (urllib.error.URLError, OSError) as error:
        raise ValueError(f'{path}: cannot download {download["url"]}. The first build of this component needs a '
                         f'network connection: {error}') from error
    actual = _sha256(file)
    if actual != download['sha256']:
        raise ValueError(f'{path}: {download["url"]} has SHA-256 {actual}, but the manifest pins {download["sha256"]}')
    if 'unpack' in download:
        with tarfile.open(file) as archive:
            # Python before 3.11.4 has no filter; the checksum already fixes the content.
            options = {'filter': 'data'} if hasattr(tarfile, 'data_filter') else {}
            archive.extractall(directory / download['unpack'], **options)
        file.unlink()


def _expand(path, command, places):
    """Fill {source}, {downloads}, {output} and {component}; a glob: argument becomes its sorted matches."""
    result = []
    for argument in command:
        pattern = argument.removeprefix(GLOB)
        text = PLACEHOLDER.sub(lambda match: str(places[match[1]]), pattern)
        if pattern == argument:
            result.append(text)
            continue
        root = next((places[name] for name in places if pattern.startswith('{' + name + '}/')), None)
        if root is None:
            raise ValueError(f'{path}: generator command argument {argument} must start its glob at a placeholder')
        matches = sorted(map(str, root.glob(pattern.split('}/', 1)[1])))
        if not matches:
            raise ValueError(f'{path}: generator command argument {argument} matches no file')
        result += matches
    return result
