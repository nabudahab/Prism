"""Resolve component TOML dependencies and entry-point source lists for Layout.

Imported by Layout, soc, platforms and the system builders. Returns dependency-first paths and
compilation units; rejects cycles, invalid entry points and missing sources."""
from pathlib import Path
import re
from scripts.build import manifests

IDENTIFIER = re.compile(r'[A-Za-z_][A-Za-z0-9_]*\Z')
SV_KEYWORDS = frozenset('''
accept_on alias always always_comb always_ff always_latch and assert assign assume
automatic before begin bind bins binsof bit break buf bufif0 bufif1 byte case casex
casez cell chandle checker class clocking cmos config const constraint context
continue cover covergroup coverpoint cross deassign default defparam design disable
dist do edge else end endcase endchecker endclass endclocking endconfig endfunction
endgenerate endgroup endinterface endmodule endpackage endprimitive endprogram
endproperty endspecify endsequence endtable endtask enum event eventually expect
export extends extern final first_match for force foreach forever fork forkjoin
function generate genvar global highz0 highz1 if iff ifnone ignore_bins illegal_bins
implements implies import incdir include initial inout input inside instance int
integer interconnect interface intersect join join_any join_none large let liblist
library local localparam logic longint macromodule matches medium modport module
nand negedge nettype new nexttime nmos nor noshowcancelled not notif0 notif1 null or
output package packed parameter pmos posedge primitive priority program property
protected pull0 pull1 pulldown pullup pulsestyle_ondetect pulsestyle_onevent pure
rand randc randcase randsequence rcmos real realtime ref reg reject_on release
repeat restrict return rnmos rpmos rtran rtranif0 rtranif1 s_always s_eventually
s_nexttime s_until s_until_with scalared sequence shortint shortreal showcancelled
signed small soft solve specify specparam static string strong strong0 strong1 struct
super supply0 supply1 sync_accept_on sync_reject_on table tagged task this throughout
time timeprecision timeunit tran tranif0 tranif1 tri tri0 tri1 triand trior trireg
type typedef union unique unique0 unsigned until until_with untyped use uwire var
vectored virtual void wait wait_order wand weak weak0 weak1 while wildcard wire with
within wor xnor xor
'''.split())


def rtl_identifier(value):
    """Generated names use unescaped identifiers and exclude SystemVerilog keywords."""
    return isinstance(value, str) and IDENTIFIER.fullmatch(value) and value not in SV_KEYWORDS


def path_list(data, key, owner):
    """Return data[key], or [] when absent, after requiring an array of nonempty path strings."""
    value = data.get(key, [])
    if not isinstance(value, list) or not all(isinstance(item, str) and item for item in value):
        raise ValueError(f'{owner}: {key} must be an array of nonempty path strings')
    return value


class Components:
    """Index resolved component manifests and their dependency order."""
    def __init__(self):
        self.records = {}
        self.order = []
        self.inherited_files = []

    def load(self, path, active=()):
        """Load dependencies before their parent; active records detect recursion cycles."""
        path = Path(path).resolve()
        if path in active:
            raise ValueError('Component dependency cycle: ' + ' -> '.join(map(str, (*active, path))))
        if path in self.records:
            return self.records[path]
        data = manifests.load(path, manifests.COMPONENT)
        if 'extends' in data:
            data, inputs = manifests.load_inherited(path, manifests.COMPONENT, (
                'dependencies', 'files', 'include_dirs', 'test_dirs', 'examples', 'drivers', 'verification', 'uarch',
                'entrypoints.*.files', 'entrypoints.*.dependencies', 'entrypoints.*.constraints',
                'test_runners.script', 'test_runners.system', 'test_tile', 'test_soc', 'vendor.submodule',
                'capabilities.evidence', 'capabilities.private_unit_sources',
                'system_clock.constraints', 'resources.*.constraints', 'synthesis_component',
                'memory_controller.generate_ip', 'memory_controller.ip_inputs',
                'memory_controller.constraints', 'memory_controller.init_files'))
            self.inherited_files.extend(inputs)
        if 'fabric' in data.get('entrypoints', {}):
            from scripts.build.fabric import configuration
            configuration(data, path)
        if data.get('entrypoints', {}).keys() & {'instruction_cache', 'data_cache'}:
            from scripts.build.dcache import configuration
            channel = 'data' if 'data_cache' in data['entrypoints'] else 'instruction'
            configuration(data, path, channel)
        for name, interface in data.get('interfaces', {}).items():
            if not isinstance(interface, str) or not interface:
                raise ValueError(f'{path}: interfaces.{name} must be a nonempty interface ID string')
        for module, bench in data.get('covered_by', {}).items():
            if not rtl_identifier(module):
                raise ValueError(f'{path}: covered_by.{module} must be a valid module identifier')
            if not rtl_identifier(bench):
                raise ValueError(f'{path}: covered_by.{module} must name a valid bench module')
        for key in ('files', 'include_dirs', 'test_dirs'):
            path_list(data, key, path)
        for source in path_list(data.get('capabilities', {}), 'private_unit_sources', f'{path}: capabilities'):
            if not (path.parent / source).is_file():
                raise ValueError(f'{path}: missing private unit source {source}')
        if 'vendor' in data:
            from scripts.build.vendor import validate
            validate(path, data)
        if 'generator' in data:
            from scripts.build.generator import validate
            validate(path, data)
        for dependency in path_list(data, 'dependencies', path):
            self.load(path.parent / dependency, (*active, path))
        for entry, description in data.get('entrypoints', {}).items():
            if not isinstance(description, dict) or not path_list(description, 'files', f'{path}: entry point {entry}'):
                raise ValueError(f'{path}: entry point {entry} requires a nonempty source list')
            path_list(description, 'dependencies', f'{path}: entry point {entry}')
            if not rtl_identifier(description.get('top')):
                raise ValueError(f'{path}: entry point {entry} requires a valid module top')
        self.records[path] = data
        self.order.append(path)
        return data

    def closure(self, path):
        """Dependency-first paths for one selected root, with shared nodes once."""
        result = []
        def visit(current):
            current = Path(current).resolve()
            for dependency in self.records[current].get('dependencies', []):
                visit(current.parent / dependency)
            if current not in result:
                result.append(current)
        visit(path)
        return result

    def entry(self, path, name):
        path = Path(path).resolve()
        try:
            return self.records[path]['entrypoints'][name]
        except KeyError as error:
            raise ValueError(f'{path}: no {name} entry point declared') from error

    def sources(self, path, entry):
        """Return the .v/.sv compilation units for one entry point, dependencies first.

        An entry point's own dependencies list replaces the component-level one.
        Every listed file must exist, but headers are not returned. A component's
        generated files come before its own, and are produced when absent.
        """
        path = Path(path).resolve()
        result = []
        description = self.entry(path, entry)
        dependencies = []
        for selected in description.get('dependencies', self.records[path].get('dependencies', [])):
            self.load(path.parent / selected, (path,))
            dependencies.extend(self.closure(path.parent / selected))
        for dependency in dict.fromkeys([*dependencies, path]):
            data = self.records[dependency]
            # Entry-point lists choose top-level compilation units; included RTL
            # remains in files/include_dirs for tool discovery and fingerprints.
            files = description['files'] if dependency == path else data.get('files', [])
            for filename in files:
                if not (dependency.parent / filename).is_file():
                    raise ValueError(f'{dependency}: missing {entry} source {filename}')
            if 'generator' in data:
                from scripts.build.generator import outputs
                result.extend(outputs(dependency, data))
            result.extend((dependency.parent / f).resolve() for f in files if Path(f).suffix in ('.v', '.sv'))
        return list(dict.fromkeys(result))
