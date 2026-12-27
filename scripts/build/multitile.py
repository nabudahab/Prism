"""Compose a SoC's tiles on an array fabric and its coherent bus.

Called by Layout, after tiles.expand, when the fabric declares
integration.tile_array. A tiles list names one tile manifest per slot, and
slots may select different cores; tile and num_tiles repeat one manifest.
Each slot is a one-tile child Layout below tiles/<slot>. Verilator
preprocesses the slot's Prism tile sources and prefixes their module names.
Boundary interfaces and identical packages and interfaces stay shared; a
package or tile-internal interface that differs between slots, such as each
data cache's dcache_uarch_pkg or each core's CSR interface, also takes the
slot prefix, as does every package or interface that names it. Slots with the
same upstream [vendor] tree share one copy: the first tree compiles
unmodified, and vendor.py renames the design units of each other tree.
Slot order assigns the fabric port, the coherent bus port and mhartid.
"""
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from scripts.build.isolation import TOKEN, check_units, rename_units, upstream_units

# Interfaces that the generated slot adapter and cluster connect to the fabric,
# the coherent bus and the SoC; every slot must declare them identically.
BOUNDARY_INTERFACES = ('cache_fabric_if', 'datapath_report_if', 'coherent_bus_if')


def module_sources(text, prefix, shared_types=None, boundary=BOUNDARY_INTERFACES):
    """Strip shared package/interface units and prefix declared modules and their uses.

    Return the text and renamed modules, packages and interfaces.
    shared_types records the first call's stripped
    token signatures. A later call strips the units that match them. A package,
    or an interface outside boundary, that differs or is absent there stays in
    this text under the prefix, with its references, and so does one that names
    it. A boundary interface that differs or names such a unit raises ValueError.
    """
    clean = TOKEN.sub(lambda m: ' ' * len(m[0]) if m[0].startswith(('//', '/*', '"')) else m[0], text)
    spans = []
    signatures = {}
    for match in re.finditer(r'\b(package|interface)\s+(?:(?:automatic|static)\s+)?([A-Za-z_][A-Za-z0-9_$]*)', clean):
        end = re.search(r'\bend' + match[1] + r'\b(?:\s*:\s*' + re.escape(match[2]) + r')?', clean[match.end():])
        if end is None:
            raise ValueError('Unterminated shared type unit in tile preprocessing')
        stop = match.end() + end.end()
        spans.append((match[2], match.start(), stop))
        signatures[(match[1], match[2])] = tuple(
            token[0] for token in re.finditer(
                r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z0-9_$]*|\d+|[^\s]',
                text[match.start():stop]) if not token[0].startswith(('//', '/*')))
    private = {}
    if shared_types:
        for (kind, name), signature in signatures.items():
            if shared_types.get((kind, name)) == signature:
                continue
            if kind != 'package' and name in boundary:
                raise ValueError(f'Tile-array slots require identical shared {kind} {name} definitions')
            private[name] = prefix + name
        # A package or interface that names a private one needs its own copy too.
        pending = True
        while pending:
            pending = [(kind, name) for (kind, name), signature in signatures.items()
                       if name not in private and private.keys() & set(signature)]
            for kind, name in pending:
                if kind != 'package' and name in boundary:
                    used = sorted(private.keys() & set(signatures[kind, name]))[0]
                    raise ValueError(f'Shared {kind} {name} uses {used}, which differs between tile-array slots')
                private[name] = prefix + name
    elif shared_types is not None:
        shared_types.update(signatures)
    for name, start, end in reversed(spans):
        if name not in private:
            text = text[:start] + '\n' + text[end:]
    if private:
        clean = TOKEN.sub(lambda m: ' ' * len(m[0]) if m[0].startswith(('//', '/*', '"')) else m[0], text)
        # A member selection such as bus.name keeps its name.
        uses = re.finditer(r'(?<![\w$.])(' + '|'.join(map(re.escape, private)) + r')(?![\w$])', clean)
        for match in reversed(list(uses)):
            text = text[:match.start()] + private[match[1]] + text[match.end():]
    clean = TOKEN.sub(lambda m: ' ' * len(m[0]) if m[0].startswith(('//', '/*', '"')) else m[0], text)
    declarations = list(re.finditer(r'\bmodule\s+(?:(?:automatic|static)\s+)?([A-Za-z_][A-Za-z0-9_$]*)', clean))
    names = {match[1]: prefix + match[1] for match in declarations}
    if len(names) != len(declarations):
        raise ValueError('Duplicate module declarations in tile preprocessing')
    replacements = {match.span(1): names[match[1]] for match in declarations}
    # Rename module declarations and instantiations. Renaming every matching
    # token would also rename interface members such as cif.control, whose
    # interface declaration stays shared.
    for name, renamed in names.items():
        pattern = r'(?<![\w$.])\b(' + re.escape(name) + r')(?![\w$])\s*(?:#\s*\(|[A-Za-z_][A-Za-z0-9_$]*\s*(?:\[[^\]]+\]\s*)?\()'
        for match in re.finditer(pattern, clean):
            replacements[match.span(1)] = renamed
        for match in re.finditer(r'\bendmodule\s*:\s*(' + re.escape(name) + r')(?![\w$])', clean):
            replacements[match.span(1)] = renamed
    for (start, end), renamed in sorted(replacements.items(), reverse=True):
        text = text[:start] + renamed + text[end:]
    return text, {**private, **names}


def configure(layout, selection, *, build_root):
    """Replace layout in place with per-slot graphs and a generated tile cluster.

    Build child Layouts below tiles/<slot>, isolate modules with Verilator and
    emit the cluster, tile selection and per-slot metadata. Reject combinations
    the shared package/interface boundary or the fabric cannot realize.
    """
    from scripts.build.layout import Layout, ROOT
    from scripts.build.dcache import check_coherent_line
    from scripts.build.soc import configure as configure_soc
    from scripts.build.software import json_metadata, target_description
    from scripts.build.tiles import has_cache_ports, integration_defines, load as load_tile
    config = deepcopy(layout.config)
    if 'tiles' in config:
        if 'tile' in config or 'num_tiles' in config:
            raise ValueError(f'{layout.config_path}: tiles replaces tile and num_tiles; remove them')
        paths = config.pop('tiles')
        if not isinstance(paths, list) or not paths or any(not isinstance(path, str) or not path for path in paths):
            raise ValueError(f'{layout.config_path}: tiles must be a nonempty array of tile manifest paths')
    else:
        count = config.get('num_tiles', 1)
        if type(count) is not int or count < 1:
            raise ValueError(f'{layout.config_path}: num_tiles must be a positive integer')
        paths = [config['tile']] * count
    count = len(paths)
    specs = [{'tile': path, 'hart_id': slot} for slot, path in enumerate(paths)]
    assembly_path = (layout.config_root / config['assembly']).resolve()
    fabric_path = (layout.config_root / config['fabric']).resolve()
    assembly = layout.components.load(assembly_path)
    fabric = layout.components.load(fabric_path)
    integration = fabric.get('integration', {})
    if (assembly.get('tile_array', {}).get('supported') is not True or
            integration.get('tile_array') is not True or integration.get('tile_count_parameter') != 'NUM_TILES'):
        raise ValueError('A tile-array fabric requires an array-capable assembly and a NUM_TILES fabric parameter')
    coherent_interface = fabric.get('interfaces', {}).get('coherent')
    if fabric.get('max_tiles') is not None and (type(fabric['max_tiles']) is not int or count > fabric['max_tiles']):
        raise ValueError(f'{count} tiles exceed the selected fabric capacity')
    if assembly['tile_array'].get('cache_boundary') is not False:
        raise ValueError('An array-capable assembly must declare its cluster cache-boundary audit applicability')
    identity = layout.name
    if isinstance(selection, Path) or str(selection).endswith('.toml') or '/' in str(selection):
        identity = 'objects/' + layout.name + '-' + hashlib.sha256(str(layout.config_path).encode()).hexdigest()[:10]
    # An array searches its own generated headers before slot 0's. A one-tile build
    # also writes headers that an array takes from slot 0, so the two kinds of build
    # need separate directories even when they use one build_root.
    root = (Path(build_root).resolve() if build_root is not None else ROOT / 'build' / identity) / 'tile-array'
    coherent_line = None
    for slot, spec in enumerate(specs):
        tile_path = (layout.config_root / spec['tile']).resolve()
        tile, core_path = load_tile(tile_path)
        if not has_cache_ports(layout.components.load(core_path)):
            raise ValueError(f'Slot {slot}: {core_path}: a tile array requires both '
                             'interfaces.instruction and interfaces.data; '
                             'use one tile on a scalar fabric for a direct fabric adapter')
        if coherent_interface:
            reference = tile['data_cache']
            if reference is False:
                raise ValueError(f'Slot {slot}: a coherent fabric requires an explicit data_cache component')
            data_path = (tile_path.parent / reference).resolve()
            data_cache = layout.components.load(data_path)
            if data_cache.get('interfaces', {}).get('coherent') != coherent_interface:
                raise ValueError(f'Slot {slot}: data cache {data_path} requires interfaces.coherent = '
                                 f'{coherent_interface!r} for fabric {fabric_path}')
            line = check_coherent_line(data_cache, data_path, fabric, fabric_path)
            if line is not None:
                if coherent_line is not None and line != coherent_line:
                    raise ValueError(f'Slot {slot}: {data_path}: DLINE_BYTES={line} differs from the '
                                     f'{coherent_line}-byte line of the other coherent caches')
                coherent_line = line
    layouts = []
    for slot, spec in enumerate(specs):
        child_config = deepcopy(config)
        child_config.update(tile=spec['tile'], num_tiles=1)
        try:
            child = Layout(selection, build_root=root / 'tiles' / str(slot), _config=child_config,
                           _coherent_line=coherent_line)
        except ValueError as error:
            raise ValueError(f'Slot {slot}: {error}') from error
        layouts.append(child)
    first = layouts[0]
    # LR/SC and AMOs stay atomic across harts only when each core declares it.
    for slot, child in enumerate(layouts):
        capabilities = child.core['capabilities']
        if (count > 1 and 'a' in capabilities['native_extensions'] and
                capabilities.get('shared_memory_atomics') is not True):
            raise ValueError(f'Slot {slot}: {child.core_path}: atomic instructions are atomic only within one hart; '
                             'use one tile or remove a from the core ISA')
    from scripts.build.vendor import distinct, unit_names, write_renamed
    owners = distinct(layouts)
    # Adopt slot 0's resolved peripherals and shared types. The per-slot
    # graphs generated below supply each tile's selected sources.
    layout.__dict__.update(first.__dict__)
    layout.multitile = True
    layout.config = {**config, 'num_tiles': count}
    layout.build_root = root
    layout.verify_dir = root / 'verify'
    layout.generated = root / 'generated'
    layout.generated.mkdir(parents=True, exist_ok=True)
    layout.tiles = layouts
    layout.vendor_owners = owners
    layout.vendor_include_dirs = owners[0].vendor_include_dirs if owners else []
    layout.vendor_root = owners[0].vendor_root if owners else None
    configure_soc(layout)
    layout.tile_checks = {'cache_boundary': False}
    # Slots share the memory primitives, which compile once under their own
    # names, so an FPGA build can replace them (memory_primitives.py).
    # Selecting a slot's sources loads the components that only its entry points
    # depend on, so it comes before the lookup.
    slot_sources = [child.synthesis_sources('tile', wrapper=False) for child in layouts]
    primitives = layout.memory_primitives()
    original_sources = [path for path in slot_sources[0] if path not in first.vendor_files]
    contracts = layout.generated / 'shared_tile_contracts.sv'
    layout._write_generated(contracts, '`include "core_uarch_pkg.vh"\n`include "coherent_bus_if.vh"\n')
    generated_sources = []
    records = []
    instances = []
    wrappers = []
    shared_views = [{}, {}]
    units = set()
    # A slot's text names the shared primitives without declaring them.
    primitive_text = '\n'.join(path.read_text() for path in primitives)
    # verilator -E resolves SYNTHESIS conditionals, so sources are preprocessed
    # for both views and rewrapped for the consuming tool's SYNTHESIS selection.
    view_flags = (('--timing',), ('-DSYNTHESIS', '-UVERILATOR'))

    def preprocess(sources, include_dirs, *flags):
        command = [os.environ.get('VERILATOR', 'verilator'), '-E', *flags,
                   *['-I' + str(p) for p in include_dirs], *map(str, sources)]
        return subprocess.run(command, cwd=ROOT, capture_output=True, text=True,
                              errors='surrogateescape', check=True).stdout

    # The cluster's report array has the widest slot's lane count.
    lanes = max(child.core['capabilities']['retirement_lanes'] for child in layouts)
    for slot, (child, spec) in enumerate(zip(layouts, specs)):
        data_path, _, data_cache = child.cache_components['data']
        tile_sources = [path for path in slot_sources[slot] if path not in primitives]
        prism_sources = [contracts, *(path for path in tile_sources if path not in child.vendor_files)]
        views = []
        names = None
        for view, defines in enumerate(view_flags):
            processed = preprocess(prism_sources, child.include_dirs, '-P', *defines)
            if child.vendor_files:
                # Separate compilation must leave both sides unchanged, so the
                # slot's Prism text may not use upstream design units or macros.
                found = upstream_units(
                    preprocess, f'Slot {slot}', child.vendor_files, child.vendor_include_dirs, child.vendor_root,
                    [contracts, *tile_sources], prism_sources, processed + primitive_text, child.include_dirs,
                    ['-P', *defines])
                renamed = unit_names(found, child, owners)
                units.update(renamed.values())
                processed = rename_units(processed, {old: new for old, new in renamed.items() if old != new})
            text, mapping = module_sources(processed, f'prism_slot{slot}_', shared_views[view])
            if view == 0:
                child.profile_package = mapping.get('core_uarch_pkg', 'core_uarch_pkg')
            views.append(text)
            names = mapping
        destination = layout.generated / f'tile_{slot}.sv'
        layout._write_generated(destination, '`ifdef SYNTHESIS\n' + views[1] + '\n`else\n' + views[0] + '\n`endif\n')
        generated_sources.append(destination)
        top = names[child.tile_entry['top']]
        coherent_connection = ', .coherent(coherent)' if coherent_interface else ''
        coherent_port = '    coherent_bus_if.cache coherent,\n' if coherent_interface else ''
        slot_lanes = child.core['capabilities']['retirement_lanes']
        tile_report = 'report'
        narrow_report = ''
        if slot_lanes < lanes:
            # The tile publishes on its own lane count; the lanes above it stay invalid.
            tile_report = 'tile_report'
            narrow_report = f'''    datapath_report_if #(.LANES({slot_lanes})) tile_report();
    assign report.retired = {{{{({lanes - slot_lanes} * $bits(datapath_report_pkg::retirement_t)){{1'b0}}}},
        tile_report.retired}};
'''
        wrappers.append(f'''// Slot {slot} adapter: the slot's clk, asynchronous active-low n_rst and IRQ
// levels synchronous to that clk. report has the cluster's {lanes} lanes.
module prism_tile_port_{slot} #(parameter logic [31:0] RESET_PC = 0) (
    input logic clk,
    input logic n_rst,
    input logic soft_irq,
    input logic timer_irq,
    input logic external_irq,
    cache_fabric_if cache_bus,
    datapath_report_if.producer report,
{coherent_port}    output logic halted,
    output logic flushed
);
{narrow_report}    {top} #(.CORE_ID({slot}), .HART_ID(32'd{spec['hart_id']}), .RESET_PC(RESET_PC)) implementation (
        .clk(clk), .n_rst(n_rst), .cache_bus(cache_bus), .report({tile_report}){coherent_connection},
        .halted(halted), .flushed(flushed),
        .soft_irq(soft_irq), .timer_irq(timer_irq), .external_irq(external_irq)
    );
endmodule
''')
        cluster_connection = f', .coherent(coherent[{slot}])' if coherent_interface else ''
        instances.append(f'''    prism_tile_port_{slot} #(.RESET_PC(RESET_PC)) tile_{slot} (
        .clk(clk[{slot}]), .n_rst(n_rst[{slot}]), .cache_bus(cache_bus[{slot}]), .report(reports[{slot}]),
        .halted(halted[{slot}]), .flushed(flushed[{slot}]){cluster_connection},
        .soft_irq(soft_irq[{slot}]), .timer_irq(timer_irq[{slot}]), .external_irq(external_irq[{slot}])
    );''')
        from scripts.build.dcache import capabilities, protocol
        cache_capabilities = capabilities(data_cache)
        records.append({'slot': slot, 'hart_id': spec['hart_id'], 'tile': str(child.tile_path),
                        'core': str(child.core_path), 'core_name': child.core['name'],
                        'isa': child.isa, 'extensions': child.extensions, 'data_cache': str(data_path),
                        'sources': list(map(str, tile_sources)),
                        'hardware': json_metadata(child.core['capabilities']),
                        'cache_capabilities': json_metadata(cache_capabilities),
                        'coherent_interface': data_cache.get('interfaces', {}).get('coherent'),
                        'coherence_protocol': protocol(data_cache),
                        'coherence': cache_capabilities.get('coherence', 'unimplemented')})
    cluster_port = '    coherent_bus_if.cache coherent[NUM_HARTS],\n' if coherent_interface else ''
    cluster = layout.generated / 'tile_cluster.sv'
    layout._write_generated(cluster, f'''`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "coherent_bus_if.vh"
{chr(10).join(wrappers)}
// Connects the tiles to fabric ports. Slot n runs on clk[n] with asynchronous
// active-low n_rst[n]; its IRQ levels and cache_bus[n], coherent[n] and
// reports[n] signals are synchronous to clk[n].
module prism_tile_cluster #(
    parameter int NUM_HARTS = {count},
    parameter logic [31:0] RESET_PC = 0
) (
    input logic [NUM_HARTS-1:0] clk,
    input logic [NUM_HARTS-1:0] n_rst,
    input logic [NUM_HARTS-1:0] soft_irq,
    input logic [NUM_HARTS-1:0] timer_irq,
    input logic [NUM_HARTS-1:0] external_irq,
    cache_fabric_if cache_bus[NUM_HARTS],
{cluster_port}    datapath_report_if.producer reports[NUM_HARTS],
    output logic [NUM_HARTS-1:0] halted,
    output logic [NUM_HARTS-1:0] flushed
);
    initial begin
        assert (NUM_HARTS == {count})
        else begin
            $fatal(1, "NUM_HARTS must match the generated tile count");
        end
    end
{chr(10).join(instances)}
endmodule
''')
    if units:
        check_units(units, cluster.read_text())
    layout.vendor_files = vendor_files = [] if not owners else [
        *owners[0].vendor_files, *write_renamed(layout.generated, owners, preprocess, *view_flags)]
    layout._write_generated(layout.generated / 'tiles.json', json.dumps(records, indent=2) + '\n')
    from scripts.build.isa import common_profile
    profile = common_profile([child.core['capabilities'] for child in layouts])
    common_extensions = (1 << 26) - 1
    retirement = 0
    for slot, child in enumerate(layouts):
        common_extensions &= child.extensions
        retirement |= int(child.core['retirement_stream']) << slot
    header = merged_header(layouts, count, common_extensions, retirement, lanes, integration_defines)
    if coherent_interface:
        ending = header.rfind('`endif\n')
        header = header[:ending] + '`define PRISM_FABRIC_COHERENT\n' + header[ending:]
    layout._write_generated(layout.generated / 'tile_selection.vh', header)
    from scripts.build.fabric import configuration
    layout._write_generated(layout.generated / 'fabric_config.vh', configuration(fabric, fabric_path))
    layout.include_dirs = [layout.generated, *first.include_dirs, *layout.vendor_include_dirs]
    # Upstream sources come first, so no Prism macro reaches them. Slot 0
    # supplies shared packages/interfaces and an unused native module graph.
    # Every active tile uses its isolated graph, including slot 0.
    slot_primitives = [path for sources in slot_sources for path in sources if path in primitives]
    layout.tile_sources = list(dict.fromkeys([*vendor_files, contracts, *original_sources, *slot_primitives,
                                              *generated_sources, cluster]))
    layout.cluster_modules = ('prism_tile_cluster', *(f'prism_tile_port_{slot}' for slot in range(count)))
    layout.files = [*vendor_files, contracts,
                    *[p for p in first.files if p != first.generated / 'soc_peripherals.sv' and p not in first.vendor_files]]
    layout.files += [*slot_primitives, *generated_sources, cluster, layout.generated / 'soc_peripherals.sv']
    layout.test_dirs = list(first.test_dirs)
    layout.files = list(dict.fromkeys(layout.files))
    layout.include_dirs = list(dict.fromkeys(layout.include_dirs))
    layout.core_inputs = list(dict.fromkeys(p for child in layouts for p in child.core_inputs))
    layout.manifests = list(dict.fromkeys([p for child in layouts for p in child.manifests] +
                                        list(layout.components.order) + [Path(__file__)]))
    layout.tile_records = records
    layout.extensions = common_extensions
    layout.isa = 'rv32' + ''.join(letter for letter in profile['native_extensions'] if len(letter) == 1)
    layout.core = shared_core(layouts, profile)
    layout.software_target = target_description(layout)
    layout._write_generated(layout.generated / 'software-target.json', json.dumps(layout.software_target, indent=2) + '\n')
    from scripts.software_target import compiler_makefile
    layout._write_generated(layout.generated / 'compiler.mk', compiler_makefile(layout.software_target))


def merged_header(layouts, count, extensions, retirement, lanes, integration_defines):
    """Build the array's tile_selection.vh from slot 0's header and every slot's defines.

    A bench reaches cache state or probe signals in every tile under a global
    define, so the array keeps one only when every slot declares it. A name
    that a selected cache entry point declares stays only when every slot's
    cache entry points declare it, whatever the cores declare. Each slot
    keeps its own copies as PRISM_SLOT<n>_* defines. PRISM_CORE_EXTENSIONS is
    the MISA mask common to all slots, bit n of PRISM_RETIREMENT_HARTS is
    set when slot n writes retirement records, and PRISM_RETIREMENT_LANES is
    lanes, the widest slot's report.
    """
    from scripts.build.layout import slot_define
    headers = [(child.generated / 'tile_selection.vh').read_text() for child in layouts]
    header = headers[0]
    for define in ('`define PRISM_HAS_ICACHE\n', '`define PRISM_HAS_DCACHE\n'):
        if any(define not in text for text in headers):
            header = header.replace(define, '')
    cores = [set(child.core.get('integration', {}).get('defines', [])) for child in layouts]
    caches = [set(integration_defines(child)) for child in layouts]
    every_cache = set.intersection(*caches)
    for name in (set.union(*caches) - every_cache) | (set.union(*cores) - set.intersection(*cores) - every_cache):
        header = header.replace(f'`define {name}\n', '')
    replacements = {
        '`define PRISM_NUM_HARTS 1\n': f'`define PRISM_NUM_HARTS {count}\n',
        f"`define PRISM_CORE_EXTENSIONS 26'h{layouts[0].extensions:07x}\n":
            f"`define PRISM_CORE_EXTENSIONS 26'h{extensions:07x}\n",
        f"`define PRISM_RETIREMENT_HARTS 32'h{int(layouts[0].core['retirement_stream']):x}\n":
            f"`define PRISM_RETIREMENT_HARTS 32'h{retirement:x}\n",
        f"`define PRISM_RETIREMENT_LANES {layouts[0].core['capabilities']['retirement_lanes']}\n":
            f"`define PRISM_RETIREMENT_LANES {lanes}\n",
    }
    opens = len(re.findall(r'(?m)^`if(?:n)?def\b', header))
    closes = len(re.findall(r'(?m)^`endif\b', header))
    if (any(header.count(anchor) != 1 for anchor in replacements) or
            not header.endswith('`endif\n') or opens != closes):
        raise ValueError('Scalar tile-selection header requires one count, extension, retirement-hart and '
                         'retirement-lane definition and a closing guard')
    for anchor, replacement in replacements.items():
        header = header.replace(anchor, replacement)
    prefix = slot_define(0, '')
    additions = '`define PRISM_TILE_ARRAY\n`define PRISM_TILE_CLUSTER_MODULE prism_tile_cluster\n'
    for slot, text in enumerate(headers[1:], start=1):
        additions += ''.join(line.replace(prefix, slot_define(slot, ''), 1) + '\n'
                             for line in text.splitlines() if line.startswith('`define ' + prefix))
    if count >= 2:
        # Benches guard references to cluster instance tile_1 with this define, because a
        # one-tile cluster has no such instance even inside a generate branch it never elaborates.
        additions += '`define PRISM_MULTI_HART\n'
    ending = header.rfind('`endif\n')
    return header[:ending] + additions + header[ending:]


def shared_core(layouts, profile):
    """Describe the slots' cores as one core for array-wide tools.

    Capabilities keep the values that every slot declares identically, and
    the ISA fields describe the common compiler profile. Lint waivers and
    evidence cover every slot; retirement_stream holds only when every slot
    writes retirement records, and retirement_lanes is the widest slot's.
    tile_records keep each slot's own description.
    """
    first = layouts[0]
    capabilities = [child.core['capabilities'] for child in layouts]
    merged = {key: value for key, value in capabilities[0].items()
              if all(other.get(key) == value for other in capabilities[1:])}
    for key in ('xlen', 'mmio'):
        if key in capabilities[0] and key not in merged:
            raise ValueError(f'A tile array requires the same capabilities.{key} in every slot')
    merged.update(
        status='partial' if any(item['status'] == 'partial' for item in capabilities) else 'implemented',
        native_extensions=profile['native_extensions'], custom_extensions=profile['custom_extensions'],
        compiler_march=profile['march'], native_march=profile['march'], compiler_abi=profile['abi'],
        retirement_lanes=max(item['retirement_lanes'] for item in capabilities),
        evidence=list(dict.fromkeys(str((child.core_root / path).resolve()) for child in layouts
                                    for path in child.core['capabilities']['evidence'])),
        limitations=list(dict.fromkeys(item for other in capabilities for item in other['limitations'])))
    return {**first.core, 'capabilities': merged,
            'name': '+'.join(dict.fromkeys(child.core['name'] for child in layouts)),
            'retirement_stream': all(child.core['retirement_stream'] for child in layouts),
            'lint_waivers': list(dict.fromkeys(warning for child in layouts
                                               for warning in child.core.get('lint_waivers', [])))}
