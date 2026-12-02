"""Prepare slang-server paths and indexing for one declared SoC.

Run: make editor-sv SOC.toml (workflow.py calls prepare()).
Zed launches this file with --serve to refresh generated inputs before starting
slang-server. The last prepared manifest survives build cleanup and resolves
relative to the checkout when it lives inside it.
"""
from contextlib import redirect_stdout
import json
import os
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build.layout import Layout


def relative(path):
    return path.relative_to(ROOT).as_posix() if path.is_relative_to(ROOT) else str(path)


def prepare(config):
    layout = Layout(config)

    # Restrict indexing to the selected component closure to avoid duplicate packages.
    directories = set(layout.include_dirs + layout.test_dirs + [p.parent for p in layout.files])
    roots = [path for path in sorted(directories)
             if not any(parent in directories for parent in path.parents)]
    settings = {
        # Quote -I paths so repository names containing spaces remain one argument.
        'flags': ' '.join('-I ' + json.dumps(relative(path)) for path in layout.include_dirs),
        'index': [{'dirs': [relative(path) for path in roots]}],
    }
    destination = ROOT / '.slang/server.json'
    destination.parent.mkdir(parents=True, exist_ok=True)
    text = json.dumps(settings, indent=2) + '\n'
    if not destination.exists() or destination.read_text() != text:
        destination.write_text(text)
    selected = ROOT / '.slang/local/soc.json'
    selected.parent.mkdir(parents=True, exist_ok=True)
    selected.write_text(json.dumps({'manifest': relative(layout.config_path)}, indent=2) + '\n')
    print(f'SystemVerilog editor: {layout.name} -> {destination}')
    print('Restart Zed\'s language server after changing the editing configuration.')


def selected_config():
    selected = ROOT / '.slang/local/soc.json'
    if not selected.is_file():
        raise ValueError('Choose the editing configuration first: make editor-sv <SoC manifest>')
    return ROOT / json.loads(selected.read_text())['manifest']


def find_server():
    """Use an explicit executable, PATH, or a server downloaded by Zed."""
    override = os.environ.get('PRISM_SLANG_SERVER')
    if override:
        binary = shutil.which(os.path.expanduser(override))
        if binary is None:
            raise ValueError(f'PRISM_SLANG_SERVER is not executable: {override}')
        return binary
    binary = shutil.which('slang-server')
    if binary:
        return binary
    if sys.platform == 'darwin':
        data = Path.home() / 'Library/Application Support/Zed'
    else:
        data = Path(os.environ.get('FLATPAK_XDG_DATA_HOME') or
                    os.environ.get('XDG_DATA_HOME') or Path.home() / '.local/share') / 'zed'
    candidates = [*data.glob('languages/slang-server*/slang-server'),
                  data / 'extensions/work/verilog/slang-server']
    candidates = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    if not candidates:
        raise ValueError('Install slang-server on PATH or set PRISM_SLANG_SERVER in Zed\'s '
                         'lsp.slang.binary.env to its executable path')
    return str(max(candidates, key=lambda path: path.stat().st_mtime_ns))


def serve():
    binary = find_server()
    # stdout carries LSP frames; preparation messages belong on stderr.
    with redirect_stdout(sys.stderr):
        prepare(selected_config())
    os.chdir(ROOT)
    os.execv(binary, [binary])


if __name__ == '__main__':
    if sys.argv[1:] != ['--serve']:
        sys.exit('Use make editor-sv SOC.toml, or --serve to launch slang-server for Zed')
    try:
        serve()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f'Prism SystemVerilog editor: {error}')
