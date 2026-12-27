"""Namespace preprocessed SV and keep it apart from upstream RTL.

Imported by system, multitile and vendor. namespace() returns translated text
and its name map, rejecting duplicate design units. rename_units() renames only
design units, and preprocess_with_comments() keeps the comments of upstream
files. upstream_units() and check_units() reject Prism text that a separate
upstream compilation would change."""
from pathlib import Path
import re
import subprocess
import tempfile

from scripts.build.components import SV_KEYWORDS

TOKEN = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z0-9_$]*')


# TOKEN plus escaped identifiers, directives, numbers, :: and single characters.
LEXEME = re.compile(TOKEN.pattern + r"|\\\S+|`\w+|'[sS]?[bodhBODH]\s*[\w?]+|\d[\w$]*|::|\S")


def design_units(text):
    """List every module, interface, package and primitive declared in text."""
    # Mask comments and strings before locating declarations.
    clean = TOKEN.sub(lambda m: ' ' * len(m[0]) if m[0].startswith(('//', '/*', '"')) else m[0], text)
    # A module, interface or package header may name a lifetime before the unit name.
    return re.findall(r'\b(?:module|interface|package|primitive)\s+(?:(?:automatic|static)\s+)?'
                      r'([A-Za-z_][A-Za-z0-9_$]*)', clean)


def namespace(text, prefix, public, protected=()):
    """Prefix every module, interface, package and primitive declared in text, except public.

    Every identifier token equal to a declared name is renamed, which covers
    instantiations and package references; comments and string literals are
    matched as whole tokens and stay unchanged. Protected wrapper ports must
    not share a design-unit name. Returns (text, {old: new}).
    """
    declarations = design_units(text)
    if len(declarations) != len(set(declarations)):
        raise ValueError('Duplicate design-unit declarations in isolated SoC')
    names = {name: prefix + name for name in declarations if name != public}
    collisions = set(names) & set(protected)
    if collisions:
        raise ValueError('SoC ports collide with isolated design-unit names: ' + ', '.join(sorted(collisions)))
    return TOKEN.sub(lambda m: names.get(m[0], m[0]), text), names


def rename_units(text, names):
    """Rename the design units in names, {old: new}, where text declares or uses them as units.

    An instance, port, signal, block or parameter that shares a unit's name
    keeps it, so port connections and hierarchical paths stay valid. A
    reference to a unit is a declaration, its end label, an instantiation or
    interface type, or a package scope.
    """
    if not names:
        return text
    lexemes = [match for match in LEXEME.finditer(text) if not match[0].startswith(('//', '/*'))]
    words = ['', '', *(match[0] for match in lexemes), '', '', '']

    def identifier(word):
        return re.match(r'[A-Za-z_\\]', word) and word not in SV_KEYWORDS

    def unit(index):
        second, first, _, after, member, last = words[index - 2:index + 4]
        kinds = ('module', 'interface', 'package', 'primitive')
        if first in kinds or (first in ('automatic', 'static') and second in kinds):
            return True
        if first == ':' and second.removeprefix('end') in kinds:
            return True
        # A delay or event control can precede a statement: #WIDTH x = y;
        if first in ('.', '#', '@'):
            return False
        # A block label can precede a statement: begin : name  child u(...);
        if first == ':' and re.fullmatch(r'begin|fork|generate|join\w*|end\w*', second):
            return False
        return (after == '::' or identifier(after) or (after == '#' and member != '#') or
                (after == '.' and identifier(member) and identifier(last)))
    pieces, end = [], 0
    for index, match in enumerate(lexemes, 2):
        if match[0] in names and unit(index):
            pieces += [text[end:match.start()], names[match[0]]]
            end = match.end()
    return ''.join([*pieces, text[end:]])


def preprocess_with_comments(preprocess, root, files, sources, include_dirs, *flags):
    """Preprocess sources and keep the comments of every active region.

    files maps the relative paths of the source tree at root to its contents;
    sources and include_dirs are paths within it. Verilator can keep comments
    itself, but a line comment in a macro body then hides the code after the
    macro's use. Its own directive comments survive as block comments, so each
    comment passes through as one and returns to its first form afterwards.
    """
    comment = r'//[^\r\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"'
    comments = []

    def replace(match, macro=False):
        found = match[0]
        if found.startswith('`'):
            return re.sub(comment, lambda inner: replace(inner, macro=True), found)
        if found.startswith('"'):
            return found
        # The final backslash of a line comment continues a macro definition.
        joined = macro and found.startswith('//') and found.endswith('\\')
        comments.append(found[:-1] if joined else found)
        # The line breaks keep __LINE__ correct.
        return f'/*verilator prism_comment {len(comments) - 1}' + '\n' * found.count('\n') + '*/' + '\\' * joined

    def restore(match):
        found, line_end = comments[int(match[1])], match[2] or ''
        if found.startswith('//') and not line_end:
            found = '/*' + found[2:].replace('*/', '* /') + ' */'
        return found + line_end

    def code(text):
        return ''.join(re.sub(comment, lambda m: m[0] if m[0].startswith('"') else ' ', text).split())
    with tempfile.TemporaryDirectory() as directory:
        for name, content in files.items():
            path = Path(directory) / name
            path.parent.mkdir(parents=True, exist_ok=True)
            marked = re.sub(comment + r'|`define\b(?:\\\r?\n|[^\n])*', replace,
                            content.decode(errors='surrogateescape'))
            path.write_bytes(marked.encode(errors='surrogateescape'))
        # __FILE__ expands to the path of the preprocessed file.
        text, plain = (preprocess([base / name for name in sources], [base / name for name in include_dirs],
                                  '-P', *flags).replace(str(base), str(root)) for base in (Path(directory), root))
    if code(text) != code(plain):
        raise ValueError('comments change the preprocessed upstream sources')
    return re.sub(r'/\*verilator prism_comment (\d+)\s*\*/([ \t]*(?:\n|\Z))?', restore, text)


def upstream_units(preprocess, label, vendor_files, vendor_include_dirs, vendor_root,
                   sources, prism_sources, prism_text, include_dirs, flags):
    """Return the upstream design units, rejecting sources that separate compilation would change.

    A renamed upstream copy is compiled apart too, so the same rule covers it.

    preprocess(sources, include_dirs, *flags) returns Verilator -E text.
    sources lists the Prism and upstream compilation units in order, with the
    upstream ones contiguous; prism_sources omits the upstream ones, and
    prism_text is the Prism text that will be compiled. Prism sources may use
    upstream macros and constants, but not design units from upstream headers
    below vendor_root. The text preprocessed here is only compared.
    """
    try:
        alone = preprocess(vendor_files, vendor_include_dirs, *flags)
    except subprocess.CalledProcessError as error:
        raise ValueError(f'{label}: upstream sources must preprocess by themselves:\n{error.stderr}') from error
    units = design_units(alone)
    repeated = {unit for unit in units if units.count(unit) > 1}
    if repeated:
        raise ValueError(f'{label}: upstream sources repeat design units: ' + ', '.join(sorted(repeated)))
    # Each `line marker names the file that supplies the text after it. Units that
    # an upstream header adds to Prism's text count as upstream units too.
    parts = re.split(r'`line \d+ "([^"]*)" \d', preprocess(prism_sources, include_dirs))
    paths = parts[1::2]
    upstream = {path for path in dict.fromkeys(paths) if Path(path).resolve().is_relative_to(vendor_root)}
    headers = ' '.join(text for path, text in zip(paths, parts[2::2]) if path in upstream)
    found = {*units, *design_units(headers)}
    check_units(found, prism_text)
    texts = [preprocess(files, include_dirs, *flags) for files in (sources, prism_sources)]
    # Ignore only blank lines, because spaces within a line can be part of a string.
    together, prism_only, alone = (''.join(line + '\n' for line in text.split('\n') if line.strip())
                                   for text in (*texts, alone))
    if together.replace(alone, '', 1) != prism_only:
        raise ValueError(f'{label}: upstream and Prism sources use macros or headers from each other, '
                         'so they cannot be compiled apart from the upstream sources')
    return found


def check_units(units, text):
    """Reject Prism text that declares an upstream unit, because either could replace the other."""
    repeated = set(units).intersection(design_units(text))
    if repeated:
        raise ValueError('Prism and upstream sources declare the same design units: ' + ', '.join(sorted(repeated)))
