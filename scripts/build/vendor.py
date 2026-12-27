"""Prepare build copies from the Git submodule pinned by a core manifest.

SoC layout calls prepare to copy the pinned HDL tree byte for byte. A tile
array and a system call distinct to find the different trees that they compile
together: the first compiles from its byte-for-byte copy, and write_renamed
writes a copy of each other tree with its design units renamed.
Verification uses the checkout check to report missing inputs before trying
to elaborate the core.
"""
from io import BytesIO
import re
import stat
from pathlib import Path
import shlex
import subprocess

from scripts.build.manifests import write_changed
from scripts.build import manifests
from scripts.build.isolation import design_units, preprocess_with_comments, rename_units
from scripts.build.components import Components, path_list


def _tree_path(value, label):
    if not isinstance(value, str) or not value:
        raise ValueError(f'{label} must be a nonempty path')
    path = Path(value)
    if path.is_absolute() or '..' in path.parts:
        raise ValueError(f'{label} must be a path within its pinned directory')
    return path


def validate(core_path, core):
    spec = core['vendor']
    name = core.get('name')
    if not isinstance(name, str) or not name or name == '..' or Path(name).name != name:
        raise ValueError(f'{core_path}: a vendored core needs a name usable as a directory')
    if not isinstance(spec.get('submodule'), str) or not spec['submodule']:
        raise ValueError(f'{core_path}: vendor.submodule must be a nonempty path')
    _tree_path(spec.get('hdl'), f'{core_path}: vendor.hdl')
    if ('file_list' in spec) == ('files' in spec):
        raise ValueError(f'{core_path}: vendor requires exactly one of file_list or files')
    if 'file_list' in spec:
        _tree_path(spec['file_list'], f'{core_path}: vendor.file_list')
    else:
        files = path_list(spec, 'files', f'{core_path}: vendor')
        if not files:
            raise ValueError(f'{core_path}: vendor.files must name at least one source')
        for file in files:
            _tree_path(file, f'{core_path}: vendor.files')
    for directory in path_list(spec, 'include_dirs', f'{core_path}: vendor'):
        _tree_path(directory, f'{core_path}: vendor.include_dirs')


def _checkout(core_path, core):
    return (core_path.parent / core['vendor']['submodule']).resolve()


def _install_command(checkout):
    return f'git submodule update --init -- {shlex.quote(str(checkout))}'


def missing_checkout(core_path, core):
    """Return an installation remedy if this core's submodule is unavailable."""
    if 'vendor' in core:
        checkout = _checkout(core_path, core)
        if not (checkout / '.git').exists():
            return f'{checkout}: initialize the submodule with `{_install_command(checkout)}`'
    return None


def missing_for_socs(configs):
    """Check every distinct core selected by the supplied SoC manifests."""
    from scripts.build import tiles
    components = Components()
    cores = {}
    for config in configs:
        record, _ = manifests.load_inherited(config, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
        record = tiles.expand(record, config)
        for tile in record.get('tiles') or [record['tile']]:
            _, core_path = tiles.load(tile)
            if core_path not in cores:
                cores[core_path] = missing_checkout(core_path, components.load(core_path))
    return list(dict.fromkeys(remedy for remedy in cores.values() if remedy))


def _pin(core_path, checkout):
    # The checkout's containing directory locates the parent repository's index.
    git = ['git', '--no-replace-objects', '--literal-pathspecs', '-C', str(checkout.parent)]
    result = subprocess.run([*git, 'ls-files', '--stage', '-z', '--', checkout.name], capture_output=True)
    entry = result.stdout.removesuffix(b'\0')
    metadata, _, name = entry.partition(b'\t')
    fields = metadata.split()
    if (result.returncode or b'\0' in entry or name != bytes(checkout.name, 'utf-8') or
            len(fields) != 3 or fields[0] != b'160000' or fields[2] != b'0'):
        raise ValueError(f'{core_path}: {checkout} must be a pinned Git submodule in the parent index')
    return fields[1].decode()


def read_git_tree(checkout, revision, directory):
    """Read regular files as bytes directly from a commit's Git objects."""
    git = ['git', '--no-replace-objects', '-C', str(checkout)]
    treeish = revision if directory == Path('.') else f'{revision}:{directory}'
    tree = subprocess.run([*git, 'ls-tree', '-rz', treeish], capture_output=True)
    if tree.returncode:
        raise ValueError(f'{checkout}: cannot read {directory} at pinned commit {revision}: '
                         f'{tree.stderr.decode().strip()}')
    entries = []
    for entry in tree.stdout.split(b'\0')[:-1]:
        metadata, name = entry.split(b'\t', 1)
        mode, kind, object_id = metadata.split()
        if kind != b'blob' or mode not in (b'100644', b'100755'):
            raise ValueError(f'{checkout}: pinned input must be a regular file: {name.decode()}')
        entries.append((Path(name.decode()), object_id))

    # Read all blobs in one Git process. The size separates each file from the next header.
    objects = subprocess.run([*git, 'cat-file', '--batch'], check=True, capture_output=True,
                             input=b''.join(object_id + b'\n' for _, object_id in entries))
    stream = BytesIO(objects.stdout)
    files = {}
    for path, object_id in entries:
        header = stream.readline().split()
        if header[:2] != [object_id, b'blob']:
            raise ValueError(f'{checkout}: cannot read pinned Git file {directory}/{path}')
        files[path] = stream.read(int(header[2]))
        stream.read(1)
    return files


def _sources(spec, pinned, core_path):
    if 'file_list' in spec:
        listing = Path(spec['file_list'])
        label = f'{core_path}: vendor.file_list {listing}'
        if listing not in pinned:
            raise ValueError(f'{label} is missing from the pinned HDL tree')
        names = []
        for line in pinned[listing].decode('utf-8').splitlines():
            line = line.strip()
            parts = line.split(maxsplit=1)
            # Include directives in upstream lists are covered by the manifest's include_dirs.
            if not parts or line.startswith('#') or (len(parts) == 2 and parts[0] == 'include'):
                continue
            names.append(parts[1] if len(parts) == 2 and parts[0] == 'file' else line)
    else:
        label = f'{core_path}: vendor.files'
        names = spec['files']
    sources = list(dict.fromkeys(_tree_path(name, label) for name in names))
    if not sources:
        raise ValueError(f'{label} must name at least one source')
    for source in sources:
        if source not in pinned:
            raise ValueError(f'{label} names an unpinned file: {source}')
    return sources


def prepare(layout):
    """Write the selected core's vendor closure and return its compilation units.

    Sets layout.vendor_include_dirs, layout.vendor_root and layout.vendor_tree.
    layout.vendor_owners lists the layouts that hold a compilation's distinct
    trees, here only this one.
    """
    core_path, core = layout.core_path, layout.core
    spec = core['vendor']
    missing = missing_checkout(core_path, core)
    if missing:
        raise FileNotFoundError(missing)
    checkout = _checkout(core_path, core)
    revision = _pin(core_path, checkout)
    hdl = Path(spec['hdl'])
    try:
        pinned = read_git_tree(checkout, revision, hdl)
    except ValueError as error:
        raise ValueError(f'{error}\nSubmodule checkout: `{_install_command(checkout)}`') from error
    sources = _sources(spec, pinned, core_path)
    includes = [Path(path) for path in spec.get('include_dirs', [])]
    for path in includes:
        if path != Path('.') and not any(path in file.parents for file in pinned):
            raise ValueError(f'{core_path}: vendor.include_dirs names an unpinned directory: {path}')

    copies = layout.generated / 'vendor' / core['name']
    if copies.is_symlink() or copies.parent.is_symlink():
        raise ValueError(f'{copies}: vendor build copies require ordinary directories')
    # Scan reused include paths before adding them to the compiler search path.
    for path in copies.rglob('*'):
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            # A concurrent writer can rename its temporary after directory enumeration.
            continue
        if stat.S_ISDIR(mode):
            continue
        relative = path.relative_to(copies)
        temporary = re.fullmatch(r'\.(.+)\.[0-9]+\.tmp', path.name)
        if stat.S_ISREG(mode) and (relative in pinned or
                                   (temporary and relative.with_name(temporary[1]) in pinned)):
            continue
        raise ValueError(f'{path}: unexpected vendor build input; use a fresh build directory')

    for source, content in pinned.items():
        write_changed(copies / source, content)
    layout.vendor_include_dirs = [copies / path for path in includes]
    layout.vendor_root = copies
    layout.vendor_tree = (sources, includes, pinned)
    layout.vendor_owners = [layout]
    layout.include_dirs.extend(layout.vendor_include_dirs)
    layout.manifests.extend([Path(__file__).resolve(), core_path,
                             *(copies / path for path in pinned if path not in sources)])
    return [copies / source for source in sources]


def distinct(layouts):
    """Return the layouts that hold the different upstream trees of one compilation, in order.

    Trees are equal when their pinned files, source order and include
    directories match; equal trees compile once.
    """
    owners = []
    for layout in layouts:
        for owner in layout.vendor_owners:
            if all(owner.vendor_tree != other.vendor_tree for other in owners):
                owners.append(owner)
    return owners


def _prefix(index):
    # Upstream module, macro and header names apply to a whole compilation. The
    # first tree keeps its names, and the raw Prism sources that use them.
    return f'prism_upstream{index}_' if index else ''


def unit_names(units, layout, owners):
    """Map upstream units, as layout's Prism text names them, to their names in a build of owners."""
    names = {}
    positions = [next(index for index, other in enumerate(owners) if other.vendor_tree == owner.vendor_tree)
                 for owner in layout.vendor_owners]
    for unit in units:
        local = next(index for index in reversed(range(len(positions))) if unit.startswith(_prefix(index)))
        names[unit] = _prefix(positions[local]) + unit.removeprefix(_prefix(local))
    return names


def write_renamed(generated, owners, preprocess, *views):
    """Write a preprocessed, renamed copy of every tree after the first; return the copies.

    preprocess(sources, include_dirs, *flags) returns Verilator -E text. Each
    view is a tuple of its flags: one view is written as it is, and of two the
    second is for tools that define SYNTHESIS. Preprocessing each tree by
    itself also keeps its macros and headers apart from the others.
    """
    copies = []
    for index, owner in enumerate(owners[1:], start=1):
        sources, includes, pinned = owner.vendor_tree
        texts = []
        for flags in views:
            text = preprocess_with_comments(preprocess, owner.vendor_root, pinned, sources, includes, *flags)
            texts.append(rename_units(text, {unit: _prefix(index) + unit for unit in design_units(text)}))
        body = texts[0] if len(texts) == 1 else f'`ifdef SYNTHESIS\n{texts[1]}\n`else\n{texts[0]}\n`endif'
        # Some tools ignore resetall, so default_nettype is also set by itself.
        reset = '`resetall\n`default_nettype wire\n'
        # Verilog tools read a .v file with Verilog's keywords.
        suffix = '.v' if all(source.suffix == '.v' for source in sources) else '.sv'
        copies.append(write_changed(
            generated / 'vendor' / owner.core['name'] / f'upstream{index}{suffix}',
            f'// Generated from the pinned [vendor] sources of core {owner.core["name"]}: preprocessed, with the\n'
            f'// prefix {_prefix(index)} on each module, interface, package and primitive name.\n'
            f'{reset}{body}\n{reset}'.encode(errors='surrogateescape')))
    return copies
