"""Enforce the manifest boundary for hardware choices in framework Python."""
import ast
import io
from pathlib import Path
import re
import tempfile
import tokenize
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]

# These words also have framework meanings. A qualified path or a literal
# passed to a manifest selector still identifies an implementation.
CONTRACT_WORDS = {
    'replacement': 'substitution in template text and test fixtures',
    'boot_rom': 'generated ROM window key',
    'base': 'address, ISA base, or inheritance parent',
    'instruction': 'cache channel',
    'memory': 'manifest key and interface role',
    'soc': 'manifest kind, assembly entry point, and synthesis scope',
    'system_uart': 'framework module for UART bridge validation',
    'system': 'manifest kind',
    'interrupt_controller': 'component manifest key',
    'adc': 'board adapter role',
    'dma': 'DMA configuration and runner fixtures',
    'gpio': 'GPIO register interface',
    'i2c': 'peripheral integration fixtures',
    'irq': 'boot service MMIO region',
    'pwm': 'peripheral integration and register fixtures',
    'spi': 'board adapter role',
    'timer': 'architectural interrupt',
    'uart': 'boot service interface and transport',
    'uart_bridge': 'host protocol module',
    'watchdog': 'reset, exemption and peripheral integration fixtures',
}
MANIFEST_SELECTORS = {'Layout', 'soc_config', 'load_system', 'platform_path', 'platform_part', 'platform_defaults'}


def relative_files(root, directory, pattern):
    """Walk first-party files, excluding nested Git checkouts."""
    for path in (root / directory).rglob(pattern):
        relative = path.relative_to(root)
        if not any((root / parent / '.git').exists() for parent in relative.parents if parent != Path('.')):
            yield path, relative


def supplied_names(root):
    names = set()
    paths = set()
    source = root / 'source'
    for manifest, relative in relative_files(root, 'source', '*.toml'):
        if 'tb' in relative.parts or relative.parts[:2] == ('source', 'contracts'):
            continue
        data = tomllib.loads(manifest.read_text(encoding='utf-8'))
        if 'name' in data:
            names.update((data['name'], manifest.parent.name))
            paths.update((relative.as_posix(), relative.parent.as_posix()))
            for record in (data, *data.get('entrypoints', {}).values()):
                for filename in record.get('files', []):
                    selected = (manifest.parent / filename).resolve()
                    if selected.is_relative_to(source) and not selected.is_relative_to(source / 'contracts'):
                        paths.add(selected.relative_to(root).as_posix())
    for bench, relative in relative_files(root, 'source', '*_tb.sv'):
        if 'tb' not in relative.parts:
            continue
        names.add(bench.stem)
        text = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', ' ',
                      bench.read_text(encoding='utf-8'), flags=re.S)
        names.update(re.findall(r'\bmodule\s+(?:(?:automatic|static)\s+)?([\w$]+)', text))
        paths.add(relative.as_posix())
    for directory in ('configs', 'verification/configs'):
        for config in (root / directory).glob('*.toml'):
            names.add(config.stem)
            paths.add(config.relative_to(root).as_posix())
    return names, paths


def joined_path(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        suffix = joined_path(node.right)
        if suffix:
            prefix = joined_path(node.left)
            return prefix + '/' + suffix if prefix else suffix
    return None


def references(source, names, paths):
    tree = ast.parse(source)
    docstrings = set()
    selections = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            if ast.get_docstring(node, clean=False) is not None:
                docstrings.add(node.body[0].value)
        if isinstance(node, ast.Call):
            callee = getattr(node.func, 'id', getattr(node.func, 'attr', None))
            if callee in MANIFEST_SELECTORS:
                selections.update(node.args[:1])
                selections.update(keyword.value for keyword in node.keywords
                                  if keyword.arg in ('name', 'selection', 'manifest', 'platform'))

    distinct_names = names - CONTRACT_WORDS.keys()
    words = '|'.join(map(re.escape, sorted(distinct_names, key=lambda name: (-len(name), name))))
    spelled_name = re.compile(r"""(?:^|(?<=['"/=]))(?:%s)(?=$|['"/]|\.(?:toml|sv)\b)""" % words) if words else None
    for token in tokenize.generate_tokens(io.StringIO(source).readline):
        if token.type == tokenize.NAME and token.string in distinct_names:
            yield token.start[0], token.string

    filenames = {Path(path).name for path in paths if path.startswith(('configs/', 'verification/configs/'))}
    # AST strings handle escapes, adjacent literals and f-strings on Python 3.11 and later.
    for node in ast.walk(tree):
        if node in docstrings:
            continue
        value = joined_path(node)
        if value is None:
            if isinstance(node, ast.Name) and node.id in distinct_names:
                yield node.lineno, node.id
            continue
        if isinstance(node, ast.Constant):
            if (node in selections and value in names) or value in filenames:
                yield node.lineno, value
            if spelled_name is not None:
                for match in spelled_name.finditer(value):
                    yield node.lineno, match.group()
        for path in paths:
            if path in value and re.search(r'(?<![\w-])' + re.escape(path) + r'(?![\w./-])', value):
                yield node.lineno, path


class FrameworkGenericityTests(unittest.TestCase):
    """Detect executable references to supplied implementations in framework Python."""

    def test_framework_has_no_supplied_implementation_references(self):
        names, paths = supplied_names(ROOT)
        violations = []
        for directory in ('scripts', 'firmware', 'verification', 'tests'):
            for path, relative in sorted(relative_files(ROOT, directory, '*.py')):
                with tokenize.open(path) as source:
                    matches = set(references(source.read(), names, paths))
                for line, name in sorted(matches):
                    violations.append(f'{relative}:{line}: {name}')
        self.assertFalse(violations, '\n' + '\n'.join(violations))

    def test_guard_finds_names_and_paths_but_ignores_documentation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            component = root / 'source/cores/sample_engine'
            component.mkdir(parents=True)
            (component / 'component.toml').write_text('name = "probe_engine"\n', encoding='utf-8')
            python = root / 'probe.py'
            python.write_text(
                '"""probe_engine"""\n'
                '# sample_engine\n'
                'class Example:\n'
                '    """probe_engine"""\n'
                '    async def select(self):\n'
                '        """sample_engine"""\n'
                '        return "probe_" "engine"\n'
                'probe_engine = "source/cores/sample_engine/component.toml"\n'
                'path = ROOT / "source/cores" / "sample_engine" / "component.toml"\n',
                encoding='utf-8',
            )
            self.assertEqual(set(references(python.read_text(encoding='utf-8'), *supplied_names(root))), {
                (7, 'probe_engine'),
                (8, 'probe_engine'), (8, 'sample_engine'), (8, 'source/cores/sample_engine/component.toml'),
                (9, 'sample_engine'), (9, 'source/cores/sample_engine'),
                (9, 'source/cores/sample_engine/component.toml'),
            })
