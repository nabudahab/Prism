"""Audit a system checkpoint's ports, clocks and declared storage primitives.

Run: make sim source/platform/nexys_video/platform.toml (--system fixture), or
     python3 verification/check_system_netlist.py CHECKPOINT BOARD_MANIFEST --output DIR
     python3 verification/check_system_netlist.py --system SYSTEM.toml --output DIR
BOARD_MANIFEST is the generated board manifest.json; the system manifest.json
two directories up supplies the SoC list. --system first runs make synth on
that system manifest into DIR/system and audits its post_synth.dcp. Emits
audit.tcl and runs Vivado on the checkpoint, saving clock and exception reports
and logs. Checks the platform and memory-controller ports, realized clock
periods and storage primitive requirements declared by the installed memory
components.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import manifests
from scripts.build.components import rtl_identifier
from scripts.build.system_platform import ControllerClock, _tcl, clock_endpoint, clock_resources
from scripts.build.platforms import load_platform, platform_path


def storage_checks(soc):
    """Yield the assembly paths and primitive globs that selected storage declares."""
    config, _ = manifests.load_inherited(ROOT / soc['config'], manifests.SOC, manifests.SOC_PATHS,
                                         ('peripherals',))
    assembly, _ = manifests.load_inherited(config['assembly'], manifests.COMPONENT, ())
    for role, component_path in config['components'].items():
        component, _ = manifests.load_inherited(component_path, manifests.COMPONENT, ())
        primitive = component.get('capabilities', {}).get('storage_primitive')
        if primitive is None:
            continue
        instance = assembly['component_slots'][role].get('instance')
        if not rtl_identifier(instance) or not isinstance(primitive, str) or not re.fullmatch(r'[A-Za-z0-9_*?]+', primitive):
            raise ValueError(f'{component_path}: storage_primitive requires a cell glob and assembly slot instance')
        yield f"system_i/{soc['name']}/system_i/{instance}/*", primitive


def audit_script(checkpoint, board, spec, out):
    """Build Vivado commands from generated board and system metadata."""
    platform, _ = load_platform(platform_path(board['platform']))
    clock = clock_resources(platform)
    input_port = clock['input_port']
    resources = {pin['resource'] for pin in board['pins']}
    if board.get('adc'):
        resources.add(board['adc']['resource'])
    # Each logical resource contributes its physical width once.
    physical_ports = {input_port: 1, clock['reset_port']: 1}
    for name in sorted(resources):
        resource = platform['resources'][name]
        physical_ports[resource['port']] = resource['width']
    # A bound memory controller adds its pads and clocks its SoC's CPU domain.
    memory = board.get('memory')
    controller_domain, controller_hz = None, None
    if memory:
        controller, _ = manifests.load_inherited(memory['controller'], manifests.COMPONENT, ())
        for name, pad in controller['pads'].items():
            physical_ports[name] = pad['width']
        controller_domain = next(soc['clock'] for soc in spec['socs'] if soc['name'] == memory['soc'])
        controller_hz = controller['memory_controller']['user_hz']
    expected_ports = sum(physical_ports.values())
    script = ['if {[catch {', 'open_checkpoint ' + _tcl(checkpoint),
              'source ' + _tcl(ROOT / 'scripts/vivado/physical_io.tcl'),
              f'assert_board_constraints {input_port}',
              f'if {{[llength [get_ports]] != {expected_ports}}} {{error "Physical port count mismatch"}}']
    for port, width in physical_ports.items():
        selector = _tcl(port + ('[*]' if width > 1 else ''))
        script.append(f'if {{[llength [get_ports -quiet {selector}]] != {width}}} {{error "Missing physical port: {port}"}}')

    # Vivado reports periods in nanoseconds. Check within 0.001 ns on
    # the input clock or the generated endpoint that drives the domain.
    for domain in board['clocks']:
        name, mhz = domain['domain'], domain['mhz']
        period = 1000 / mhz
        if name == controller_domain:
            divider = ControllerClock(controller_hz)
        elif mhz == clock['input_hz'] / 1_000_000:
            divider = None
        else:
            divider = round(clock['vco_hz'] / (mhz * 1_000_000))
        selector = clock_endpoint(clock, name, divider)
        script += [f'set clocks [get_clocks -of_objects [{selector}]]',
                   f'if {{[llength $clocks] != 1 || abs([get_property PERIOD $clocks] - {period:.12g}) > 0.001}} {{error "Clock period mismatch: {name}"}}']

    # A storage component can require a primitive in its assembly slot.
    for soc in spec['socs']:
        for instance, primitive in storage_checks(soc):
            selector = _tcl(f'NAME =~ {instance} && REF_NAME =~ {primitive}')
            script += [f'set storage [get_cells -hier -filter {selector}]',
                       f'if {{![llength $storage]}} {{error "Missing {primitive} storage under {instance}"}}',
                       f'puts "PRIVATE_STORAGE: {instance} [llength $storage] primitive(s)"']
    script += ['report_clocks -file ' + _tcl(out / 'clocks.rpt'),
               'report_exceptions -coverage -file ' + _tcl(out / 'exceptions.rpt'),
               'puts "PASS: physical ports, clock periods and declared storage primitives"',
               '} message options]} {puts stderr $message; puts stderr [dict get $options -errorinfo]; exit 1}', 'exit 0']
    return script


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('checkpoint', type=Path, nargs='?')
    parser.add_argument('manifest', type=Path, nargs='?', help='generated board manifest.json')
    parser.add_argument('--system', type=Path, help='synthesize this system manifest, then audit it')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    if (args.system is None) == (args.checkpoint is None or args.manifest is None):
        parser.error('give CHECKPOINT and BOARD_MANIFEST, or --system')
    if args.system is not None:
        from scripts import workflow
        if workflow.main(['synth', str(args.system), f'OUTPUT={out / "system"}'], environ={}):
            sys.exit('System synthesis failed')
        board_directory = out / 'system/generated/synth/board'
        args.checkpoint, args.manifest = board_directory / 'post_synth.dcp', board_directory / 'manifest.json'
    board = json.loads(args.manifest.read_text())['board']
    spec = json.loads((args.manifest.parent.parent / 'manifest.json').read_text())
    script = audit_script(args.checkpoint.resolve(), board, spec, out)
    path = out / 'audit.tcl'
    path.write_text('\n'.join(script) + '\n')
    with (out / 'vivado.log').open('w') as stream:
        subprocess.run([os.environ.get('VIVADO', 'vivado'), '-mode', 'batch', '-source', str(path),
                        '-journal', str(out / 'vivado.jou')], cwd=out, stdout=stream, stderr=subprocess.STDOUT, check=True)
    print('PASS: generic physical netlist audit', flush=True)


if __name__ == '__main__':
    main()
