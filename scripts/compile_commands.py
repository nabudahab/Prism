"""Write C/C++ editor compilation databases from explicit compiler arguments.

Run: python3 scripts/compile_commands.py --output DB SOURCES... -- COMPILER FLAGS...
Preserves argument boundaries and cwd, writes JSON atomically, and refreshes
matching entries in the repository database. Requires a compiler command.
examples/standalone/Makefile runs it; firmware.py imports its functions."""
import argparse
import json
from pathlib import Path
import shutil
import sys
import tempfile
import os


def entries(sources, command, directory=None):
    """One translation unit per entry; preserve argument boundaries and cwd."""
    directory = Path(directory or Path.cwd()).resolve()
    command = list(command)
    command[0] = shutil.which(command[0]) or command[0]
    return [
        {'directory': str(directory), 'file': str((directory / source).resolve()),
         'arguments': [*command, '-c', str(source)]}
        for source in sources
    ]


def write_database(path, records):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    content = json.dumps(records, indent=2) + '\n'
    if not path.exists() or path.read_text() != content:
        # Rename a completed temporary file so readers observe complete JSON.
        with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(content)
        try:
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def publish(records, root=None):
    """Create or refresh checkout-local entries; preserve other translation units."""
    root = Path(root).resolve() if root is not None else Path(__file__).resolve().parents[1]
    database = root / 'compile_commands.json'
    local = [record for record in records if Path(record['file']).is_relative_to(root)]
    replacements = {record['file']: record for record in local}
    if not replacements:
        return
    previous = json.loads(database.read_text()) if database.exists() else []
    previous = [record for record in previous if record['file'] not in replacements]
    write_database(database, sorted([*previous, *local], key=lambda record: record['file']))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('compile_commands.json'))
    parser.add_argument('sources', nargs='*')
    arguments = sys.argv[1:]
    if '--' not in arguments:
        parser.error('provide the compiler and its flags after --')
    separator = arguments.index('--')
    args = parser.parse_args(arguments[:separator])
    command = arguments[separator + 1:]
    if not command:
        parser.error('the compiler command must not be empty')
    records = entries(args.sources, command)
    write_database(args.output, records)
    publish(records)


if __name__ == '__main__':
    main()
