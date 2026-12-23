"""Check Vivado timing exceptions and cache request boundaries with Tcl netlist stubs.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_tcl_audits
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class CacheBoundaryTests(unittest.TestCase):
    """Check the structural audit against valid IRQ paths and deliberately bypassed caches."""

    def run_audit(self, fault='none', *, stateless=False):
        stubs = r'''
set cells {soc/tile_reset/release_sync_reg[2] soc/RAM/data_reg soc/peripheral_crossing/bridge/response_reg
           soc/interrupt_crossing.timer_sync_reg[0] soc/interrupt_crossing.timer_sync_reg[1]
           soc/interrupt_crossing.external_sync_reg[0] soc/interrupt_crossing.external_sync_reg[1]
           soc/interrupt_crossing.software_meta_reg[0] soc/interrupt_crossing.software_sync_reg[0]
           soc/CPU/fabric/pending_reg soc/CPU/fabric/selected_data_reg
           soc/CPU/tile/core/csr_reg soc/CPU/tile/data_cache/state_reg
           soc/CPU/tile/data_cache/data_bram
           soc/CPU/tile/instruction_cache/state_reg}
foreach {cache count} {data_cache 103 instruction_cache 30} {
    for {set i 0} {$i < $count} {incr i} {
        lappend cells [format {soc/CPU/tile/%s/memory_request_r_reg[%d]} $cache $i]
    }
}
if {$fault eq "nested"} {set cells [string map {data_cache/ data_cache/engine/} $cells]}
if {$fault eq "empty"} {set cells [lsearch -all -inline -glob $cells *CPU*]}
# The stub matches every NAME clause against the cell name, so the bridge
# query (ORIG_REF_NAME/REF_NAME =~ *tile_fabric_cdc) finds this cell only.
if {$fault eq "tile_crossing"} {lappend cells {soc/CPU/hart_links[0].crossing.bridge/tile_fabric_cdc}}
if {$fault eq "irq_only"} {
    set cells [lsearch -all -inline -not -glob $cells *RAM*]
    set cells [lsearch -all -inline -not -glob $cells *bridge*]
}
proc option {arguments name} {
    return [lindex $arguments [expr {[lsearch -exact $arguments $name] + 1}]]
}
proc get_cells {args} {
    set result {}
    set filter [option $args -filter]
    foreach cell $::cells {
        set include 1
        foreach {match operator pattern} [regexp -all -inline {NAME (=[~]|![~]) ([^ ]+)} $filter] {
            set matches [string match $pattern $cell]
            if {($operator eq "=~" && !$matches) || ($operator eq "!~" && $matches)} {set include 0}
        }
        if {$include} {lappend result $cell}
    }
    return $result
}
proc get_property {property cell} {
    if {$property eq "NAME"} {return $cell}
    if {$property eq "DONT_TOUCH"} {return [string match *release_sync_reg* $cell]}
    if {$property eq "ASYNC_REG"} {
        if {[string match *release_sync_reg* $cell]} {return 1}
        if {$::fault eq "unmarked_software_irq" && [string match *software* $cell]} {return 0}
        return [expr {$::fault ne "unmarked_irq" && [string match *interrupt_crossing.* $cell] ? 1 : 0}]
    }
    error "Unexpected property $property"
}
proc get_pins {args} {
    set result {}
    set direction [expr {[string first {DIRECTION == OUT} [option $args -filter]] >= 0 ? "Q" : "D"}]
    foreach cell [option $args -of_objects] {
        if {$direction eq "Q" && [string match *data_bram $cell]} {
            if {[string first {REF_PIN_NAME =~ Q*} [option $args -filter]] < 0} {
                lappend result "$cell/DOADO\[0\]"
            }
        } else {
            lappend result "$cell/$direction"
        }
    }
    return $result
}
proc get_timing_paths {args} {
    set edges {{soc/tile_reset/release_sync_reg[2]/Q soc/CPU/tile/core/csr_reg/CLR}
               {soc/RAM/data_reg/Q soc/CPU/tile/data_cache/state_reg/D}
               {soc/peripheral_crossing/bridge/response_reg/Q soc/CPU/tile/instruction_cache/state_reg/D}
               {soc/interrupt_crossing.timer_sync_reg[1]/Q soc/CPU/tile/core/csr_reg/D}
               {soc/interrupt_crossing.external_sync_reg[1]/Q soc/CPU/tile/core/csr_reg/D}
               {soc/interrupt_crossing.software_sync_reg[0]/Q soc/CPU/tile/core/csr_reg/D}
               {soc/CPU/fabric/pending_reg/Q soc/RAM/data_reg/D}
               {soc/RAM/data_reg/Q soc/CPU/fabric/pending_reg/D}}
    switch $::fault {
        fabric_inbound {lappend edges {soc/CPU/fabric/pending_reg/Q soc/CPU/tile/core/csr_reg/D}}
        core_to_fabric {lappend edges {soc/CPU/tile/core/csr_reg/Q soc/CPU/fabric/selected_data_reg/D}}
        reset_data {lappend edges {soc/tile_reset/release_sync_reg[2]/Q soc/CPU/tile/core/csr_reg/D}}
        inbound {lappend edges {soc/RAM/data_reg/Q soc/CPU/tile/core/csr_reg/D}}
        mmio_inbound {lappend edges {soc/peripheral_crossing/bridge/response_reg/Q soc/CPU/tile/core/csr_reg/D}}
        core_outbound {lappend edges {soc/CPU/tile/core/csr_reg/Q soc/RAM/data_reg/D}}
        cache_outbound {lappend edges {soc/CPU/tile/data_cache/state_reg/Q soc/RAM/data_reg/D}}
        bram_outbound {lappend edges {{soc/CPU/tile/data_cache/data_bram/DOADO[0]} soc/RAM/data_reg/D}}
    }
    foreach edge $edges {
        lassign $edge launch capture
        if {$launch in [option $args -from] && $capture in [option $args -to]} {return {bypass}}
    }
    return {}
}
proc report_timing {args} {}
'''
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'audit.tcl'
            harness.write_text(f'set fault {fault}\n' + stubs +
                               'source {' + str(ROOT / 'scripts/vivado/cache_request_boundary.tcl') + '}\n' +
                               'set code [catch {check_cache_request_boundary {' + directory +
                               '/reports} 1 ' + str(int(stateless)) + '} message]\n'
                               'if {$code} {puts stderr $message}\n'
                               'if {[file exists {' + directory + '/reports/summary.txt}]} {\n'
                               '    set summary [open {' + directory + '/reports/summary.txt}]\n'
                               '    puts [read $summary]\n'
                               '}\n'
                               'exit $code\n')
            return subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)

    def test_irq_sidebands_can_reach_csr_while_memory_stops_at_caches(self):
        result = self.run_audit()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('zero bypass paths', result.stdout)

    def test_request_bank_may_sit_in_a_cache_submodule(self):
        result = self.run_audit('nested')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_each_failing_path_category_is_named(self):
        inbound = 'system/RAM registers reach CPU inputs'
        outbound = 'CPU registers outside the request banks reach system/RAM inputs'
        cache = 'dcache registers outside the request bank reach system/RAM inputs'
        reset = 'reset release reaches CPU data'
        expected = {'inbound': inbound, 'mmio_inbound': inbound, 'fabric_inbound': inbound,
                    'unmarked_irq': inbound, 'unmarked_software_irq': inbound,
                    'core_outbound': outbound, 'core_to_fabric': outbound,
                    'cache_outbound': cache, 'bram_outbound': cache, 'reset_data': reset}
        for fault, category in expected.items():
            with self.subTest(fault=fault):
                result = self.run_audit(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Structural audit failed: ', result.stderr)
                self.assertIn(category, result.stderr)
        # A reset-release path alone names only its own category and summary line.
        result = self.run_audit('reset_data')
        for category in (inbound, outbound, cache):
            self.assertNotIn(category, result.stderr)
        self.assertIn('Reset-release -> CPU data paths: found', result.stdout)
        self.assertIn('System/RAM -> core bypass paths: none', result.stdout)
        self.assertIn('CPU -> system/RAM bypass paths: none', result.stdout)

    def test_tile_clock_crossing_refuses_the_audit(self):
        result = self.run_audit('tile_crossing')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('applies to tiles on the fabric clock', result.stderr)

    def test_stateless_manifest_still_rejects_fabric_registers(self):
        result = self.run_audit(stateless=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Memory controller must be fully combinational', result.stderr)

    def test_missing_memory_endpoints_cannot_pass(self):
        for fault in ('empty', 'irq_only'):
            with self.subTest(fault=fault):
                result = self.run_audit(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Missing system/RAM endpoints', result.stderr)

    def test_standalone_audit_passes_explicit_arguments_and_defaults(self):
        # open_checkpoint runs after the script sources the audit, so its stub
        # replaces the audit with a recorder of the arguments it receives.
        trials = {('dcp', 'reports'): '1 0 0 {}',
                  ('dcp', 'reports', '2'): '2 0 0 {}',
                  ('dcp', 'reports', '2', '1', '106', 'a/capture_reg b/capture_reg'):
                      '2 1 106 {a/capture_reg b/capture_reg}'}
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'standalone.tcl'
            for arguments, expected in [*trials.items(), (('dcp',), None)]:
                harness.write_text('set argv [list ' + ' '.join('{' + word + '}' for word in arguments) + ']\n'
                                   'proc open_checkpoint {path} {\n'
                                   '    proc ::check_cache_request_boundary {output args} {puts "AUDIT $args"}\n'
                                   '}\n'
                                   'source {' + str(ROOT / 'scripts/vivado/check_cache_request_boundary.tcl') + '}\n')
                result = subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)
                with self.subTest(arguments=arguments):
                    if expected is None:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn('Expected checkpoint, output_directory', result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(result.stdout.strip(), f'AUDIT {expected}')


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class InterruptConstraintTests(unittest.TestCase):
    """Limit IRQ false paths to complete first-stage data endpoints with Tcl netlist stubs."""

    def run_helper(self, cells, *, missing_data=False):
        # Execute the real helper against named netlist objects. Reject any
        # attempt to exempt clock groups, reset pins or more than the D input.
        stubs = r'''
proc get_cells {args} {return $::cells}
proc get_property {property object} {
    if {$property ne "NAME"} {error "Unexpected property $property"}
    return $object
}
proc get_pins {args} {
    if {[lindex $args end] ne "REF_PIN_NAME == D"} {error "Non-data pin selection"}
    if {$::missing_data} {return {}}
    set cell [lindex $args [expr {[lsearch -exact $args -of_objects] + 1}]]
    return [list "$cell/D"]
}
proc set_false_path {args} {
    if {[llength $args] != 2 || [lindex $args 0] ne "-to"} {error "Overbroad exception"}
    puts "EXEMPT [lindex [lindex $args 1] 0]"
}
'''
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'irq.tcl'
            harness.write_text('set cells [list ' + ' '.join('{' + cell + '}' for cell in cells) + ']\n'
                               f'set missing_data {int(missing_data)}\n' + stubs +
                               'source {' + str(ROOT / 'scripts/vivado/interrupt_cdc.tcl') + '}\n'
                               'if {[catch {constrain_interrupt_cdc} message]} {puts stderr $message; exit 1}\n')
            return subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)

    def test_only_first_irq_data_pins_across_independent_socs(self):
        stems = [f'system_i/{soc}/system_i/interrupt_crossing.{kind}_sync_reg'
                 for soc in ('left', 'right') for kind in ('timer', 'external')]
        cells = [stem + f'[{stage}]' for stem in stems for stage in (0, 1)]
        software = [f'system_i/{soc}/system_i/interrupt_crossing.software_meta_reg[{hart}]'
                    for soc in ('left', 'right') for hart in (0, 1, 31)]
        cells += software + [cell.replace('software_meta', 'software_sync') for cell in software]
        tiles = [f'system_i/left/system_i/CPU/hart_links[{hart}].crossing.{kind}_sync_reg'
                 for hart in (0, 3) for kind in ('soft_irq', 'timer_irq', 'external_irq', 'halt')]
        cells += [stem + f'[{stage}]' for stem in tiles for stage in (0, 1)]
        devices = ['system_i/left/system_i/serial/dma_link.irq_sync_reg']
        cells += [stem + f'[{stage}]' for stem in devices for stage in (0, 1)]
        requests = [f'system_i/left/system_i/serial/dma_link.request_meta_reg[{line}]' for line in (1, 31)]
        cells += requests + [cell.replace('request_meta', 'request_sync') for cell in requests]
        cells += ['domain_cpu_release_reg[0]', 'uart/rx_sync_reg[0]',
                  'bridge/request_meta_reg', 'other/interrupt_crossing.external_sync_reg[2]',
                  'other/not_interrupt_crossing.timer_sync_reg[0]']
        result = self.run_helper(cells)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({line.removeprefix('EXEMPT ') for line in result.stdout.splitlines()
                          if line.startswith('EXEMPT ')}, {stem + '[0]/D' for stem in stems + tiles + devices} |
                         {cell + '/D' for cell in software + requests})

    def test_tile_irq_without_second_stage_fails(self):
        for cell in ('CPU/hart_links[1].crossing.timer_irq_sync_reg[0]', 'serial/dma_link.irq_sync_reg[0]',
                     'serial/dma_link.request_meta_reg[1]'):
            with self.subTest(cell=cell):
                result = self.run_helper([cell])
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Missing second IRQ synchronizer stage', result.stderr)

    def test_missing_second_stage_or_data_pin_fails_instead_of_widening_scope(self):
        first = 'interrupt_crossing.timer_sync_reg[0]'
        result = self.run_helper([first])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Missing second IRQ synchronizer stage', result.stderr)
        result = self.run_helper([first, 'interrupt_crossing.timer_sync_reg[1]'], missing_data=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Expected one first-stage IRQ data pin', result.stderr)

    def test_each_software_bit_requires_its_matching_second_stage(self):
        first = 'soc/interrupt_crossing.software_meta_reg[7]'
        second = 'soc/interrupt_crossing.software_sync_reg[7]'
        for cells, missing_data in (([first], False), ([first, second], True)):
            with self.subTest(cells=cells, missing_data=missing_data):
                result = self.run_helper(cells, missing_data=missing_data)
                self.assertNotEqual(result.returncode, 0)
        result = self.run_helper([first, second])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('EXEMPT ' + first + '/D', result.stdout)
        self.assertNotIn('EXEMPT ' + second + '/D', result.stdout)

    def test_no_retained_irq_sampler_needs_no_exception(self):
        result = self.run_helper([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('EXEMPT ', result.stdout)


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class TileCdcConstraintTests(unittest.TestCase):
    """Constrain each tile_fabric_cdc handshake and bundle with Tcl netlist stubs."""

    TOGGLES = ('fetch_request_toggle', 'fetch_request_meta', 'fetch_response_toggle', 'fetch_response_meta',
               'data_tx_toggle', 'data_tx_meta', 'data_tx_ack_toggle', 'data_tx_ack_meta',
               'data_rx_toggle', 'data_rx_meta', 'data_rx_ack_toggle', 'data_rx_ack_meta')
    # Registers clocked by the tile clock; the rest run on the fabric clock.
    TILE_SIDE = ('fetch_request_toggle', 'fetch_response_meta', 'data_tx_toggle', 'data_tx_ack_meta',
                 'data_rx_meta', 'data_rx_ack_toggle', 'fetch_request_payload', 'fetch_response',
                 'rx_head', 'data_tx_payload')

    def run_helper(self, bridges, fault='none'):
        cells = []
        for bridge in bridges:
            cells += [f'{bridge}/{name}_reg' for name in self.TOGGLES]
            cells += [f'{bridge}/{name}_reg[{bit}]' for name in
                      ('fetch_request_payload', 'fetch_address', 'fetch_response_payload', 'fetch_response',
                       'data_rx_payload', 'rx_head', 'data_tx_payload') for bit in (0, 1)]
            witness = bridge.removesuffix('.bridge')
            cells += [f'{witness}.tile_reset_sync_reg[{stage}]' for stage in (0, 1)]
        if fault == 'missing_meta':
            cells.remove(f'{bridges[0]}/data_rx_meta_reg')
        if fault == 'missing_bundle':
            cells = [cell for cell in cells if '/rx_head_reg' not in cell]
        if fault == 'missing_witness':
            cells = [cell for cell in cells if not cell.endswith('tile_reset_sync_reg[1]')]
        stubs = r'''
proc option {arguments name} {
    return [lindex $arguments [expr {[lsearch -exact $arguments $name] + 1}]]
}
proc get_cells {args} {
    set filter [option $args -filter]
    if {[string match *REF_NAME* $filter]} {return $::bridges}
    if {$filter ne "IS_SEQUENTIAL"} {error "Unexpected cell filter $filter"}
    return $::cells
}
proc get_property {property object} {
    if {$property eq "NAME"} {return $object}
    if {$property eq "PERIOD"} {return [expr {$object eq "tile_clk" ? 7.0 : 10.0}]}
    error "Unexpected property $property"
}
proc get_pins {args} {
    set result {}
    set filter [option $args -filter]
    foreach cell [option $args -of_objects] {
        if {$filter eq "IS_CLOCK"} {lappend result "$cell/C"} elseif {[string match *tile_reset_sync* $cell]} {
            lappend result "$cell/PRE"
        }
    }
    return $result
}
proc get_clocks {args} {
    set result {}
    foreach pin [option $args -of_objects] {
        set clock clk
        foreach name $::tile_side {
            if {[string match */${name}_reg* $pin]} {set clock tile_clk}
        }
        if {$clock ni $result} {lappend result $clock}
    }
    return $result
}
proc set_false_path {args} {
    if {[lsearch -exact $args -hold] >= 0} {return}
    if {[lsearch -exact $args -from] >= 0} {
        puts "FALSE [join [option $args -from]] [join [option $args -to]]"
    } else {
        puts "ASYNC [join [option $args -to]]"
    }
}
proc set_max_delay {bound args} {
    puts "BOUND $bound [lindex [option $args -from] 0] [join [option $args -to]]"
}
'''
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / 'tile.tcl'
            harness.write_text('set bridges [list ' + ' '.join('{' + bridge + '}' for bridge in bridges) + ']\n'
                               'set cells [list ' + ' '.join('{' + cell + '}' for cell in cells) + ']\n'
                               'set tile_side [list ' + ' '.join(self.TILE_SIDE) + ']\n' + stubs +
                               'source {' + str(ROOT / 'scripts/vivado/tile_cdc.tcl') + '}\n'
                               'if {[catch {constrain_tile_cdc} message]} {puts stderr $message; exit 1}\n')
            return subprocess.run(['tclsh', str(harness)], capture_output=True, text=True)

    def test_handshakes_bundles_and_witnesses_per_bridge(self):
        bridges = [f'soc/CPU/hart_links[{hart}].crossing.bridge' for hart in (0, 2)]
        result = self.run_helper(bridges)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        for bridge in bridges:
            pairs = list(zip(self.TOGGLES[::2], self.TOGGLES[1::2]))
            for source, receiver in pairs:
                self.assertIn(f'FALSE {bridge}/{source}_reg {bridge}/{receiver}_reg', lines)
            # A bundle is bounded by the shorter of its launch and capture periods.
            self.assertIn(f'BOUND 7.000 {bridge}/fetch_request_payload_reg[0] '
                          f'{bridge}/fetch_address_reg[0] {bridge}/fetch_address_reg[1]', lines)
            self.assertIn(f'BOUND 7.000 {bridge}/data_rx_payload_reg[0] '
                          f'{bridge}/rx_head_reg[0] {bridge}/rx_head_reg[1]', lines)
            self.assertIn(f'BOUND 7.000 {bridge}/data_tx_payload_reg[0] clk', lines)
            witness = bridge.removesuffix('.bridge')
            for stage in (0, 1):
                self.assertIn(f'ASYNC {witness}.tile_reset_sync_reg[{stage}]/PRE', lines)
        self.assertEqual(sum(line.startswith('FALSE ') for line in lines), 12)
        self.assertIn('TILE_CDC: constrained 2 bridge(s)', result.stdout)

    def test_no_bridge_adds_no_exception(self):
        result = self.run_helper([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('FALSE ', result.stdout)
        self.assertIn('TILE_CDC: constrained 0 bridge(s)', result.stdout)

    def test_missing_registers_fail_instead_of_skipping(self):
        bridges = ['soc/CPU/hart_links[1].crossing.bridge']
        expected = {'missing_meta': 'Missing handshake synchronizer',
                    'missing_bundle': 'Missing bundled-data registers',
                    'missing_witness': 'two-stage tile-reset witness'}
        for fault, message in expected.items():
            with self.subTest(fault=fault):
                result = self.run_helper(bridges, fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class ResetConstraintTests(unittest.TestCase):
    """Verify that reset recovery and removal paths remain in the timing analysis."""

    def test_block_reset_recovery_and_removal_remain_timed(self):
        harness = r'''
set cells {soc/tile_reset/release_sync_reg[0] soc/tile_reset/release_sync_reg[1]
           soc/tile_reset/release_sync_reg[2] soc/tile_reset/observed_reg
           soc/tile_reset/released_reg soc/soc_reset/observed_meta_reg[0]
           soc/soc_reset/observed_sync_reg[0] soc/soc_reset/released_meta_reg[0]
           soc/soc_reset/released_sync_reg[0]
           soc/watchdog_application_restart.request_sync_reg[0]
           soc/watchdog_application_restart.request_sync_reg[1]
           soc/watchdog_application_restart.hold_sync_reg[0]
           soc/watchdog_application_restart.hold_sync_reg[1]
           soc/soc_reset/observed_meta_reg[1] soc/soc_reset/released_meta_reg[1]
           {soc/tile_resets[1].tile_domain.tile_reset/release_sync_reg[0]}
           {soc/tile_resets[1].tile_domain.tile_reset/release_sync_reg[2]}
           {soc/tile_resets[1].tile_domain.tile_reset/observed_reg}
           soc/CPU/tile/state_reg soc/serial/adc/enabled_reg}
set exceptions {}
proc get_cells {args} {return $::cells}
proc get_property {property cell} {return $cell}
proc get_pins {args} {
    set cell [lindex $args [expr {[lsearch -exact $args -of_objects] + 1}]]
    set filter [lindex $args [expr {[lsearch -exact $args -filter] + 1}]]
    return [list "$cell/[expr {[string first CLR $filter] >= 0 ? "CLR" : "D"}]"]
}
proc set_false_path {args} {lappend ::exceptions [lindex $args end]}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'constraints.tcl'
            path.write_text(harness + 'source {' + str(ROOT / 'scripts/vivado/soc_reset.tcl') + '}\n'
                            'constrain_soc_reset\nforeach item $exceptions {puts "EXCEPTION $item"}\n')
            result = subprocess.run(['tclsh', str(path)], capture_output=True, text=True, check=True)
        actual = {line.removeprefix('EXCEPTION ').strip('{}') for line in result.stdout.splitlines()
                  if line.startswith('EXCEPTION ')}
        expected = {f'soc/tile_reset/release_sync_reg[{stage}]/CLR' for stage in range(3)}
        # The witnesses clear with the board reset, which can release on another clock.
        expected.update(('soc/tile_reset/observed_reg/CLR', 'soc/tile_reset/released_reg/CLR',
                         'soc/tile_resets[1].tile_domain.tile_reset/observed_reg/CLR'))
        # A tile on its own clock gets its own leaf and controller witness bit.
        expected.update(f'soc/tile_resets[1].tile_domain.tile_reset/release_sync_reg[{stage}]/CLR'
                        for stage in (0, 2))
        expected.update(('soc/tile_resets[1].tile_domain.tile_reset/observed_reg/D',
                         'soc/soc_reset/observed_meta_reg[1]/D', 'soc/soc_reset/released_meta_reg[1]/D'))
        expected.update(('soc/tile_reset/observed_reg/D', 'soc/soc_reset/observed_meta_reg[0]/D',
                         'soc/soc_reset/released_meta_reg[0]/D',
                         'soc/watchdog_application_restart.request_sync_reg[0]/D',
                         'soc/watchdog_application_restart.hold_sync_reg[0]/D'))
        self.assertEqual(actual, expected)


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class NetlistExportTests(unittest.TestCase):
    """Check the names in an exported netlist, which a bench compiles beside its own RTL modules."""

    def test_modules_are_prefixed_before_the_netlist_is_written(self):
        harness = '''
foreach command {open_checkpoint rename_ref write_sdf write_verilog} {
    proc $command {args} "puts \\"CALL $command \\$args\\""
}
'''
        for mode, writers in (('functional', ['write_verilog']), ('timing', ['write_sdf', 'write_verilog'])):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'export.tcl'
                path.write_text(f'{harness}set argv [list netlist design.dcp {{{directory}}} wrapper {mode}]\n'
                                f'source {{{ROOT / "scripts/vivado/gate_level.tcl"}}}\n')
                result = subprocess.run(['tclsh', str(path)], capture_output=True, text=True, check=True)
                calls = [line.split()[1:] for line in result.stdout.splitlines() if line.startswith('CALL ')]
                self.assertEqual([call[0] for call in calls], ['open_checkpoint', 'rename_ref', *writers])
                self.assertEqual(calls[1][1:], ['-prefix_all', 'netlist_'])


@unittest.skipUnless(shutil.which('tclsh'), 'Tcl unavailable')
class GateLevelBoundaryTests(unittest.TestCase):
    """Check the clock that times each port of a gate-level simulation wrapper."""

    def test_every_bit_of_a_peripheral_bus_stays_in_the_peripheral_domain(self):
        # Vivado reports one port object per bit of a bus.
        harness = '''
set directions [dict create clk IN n_rst IN {request[0]} IN {request[1]} IN {pads_in[0]} IN {pads_in[1]} IN \\
    serial_in IN {reply[0]} OUT {pads_out[0]} OUT {pads_out[1]} OUT serial_out OUT]
proc open_checkpoint {args} {}
proc read_xdc {args} {}
proc write_checkpoint {args} {}
proc get_clocks {args} {return clock}
proc get_property {property object} {
    if {$property eq "PERIOD"} {return 10.0}
    return $object
}
proc get_ports {args} {
    set direction [lindex [lindex $args end] end]
    return [dict keys [dict filter $::directions value $direction]]
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'constrain.tcl'
            path.write_text(f'{harness}set argv [list constrain in.dcp {{{directory}/out.dcp}} registered '
                            '{pads_in pads_out serial_in serial_out}]\n'
                            f'source {{{ROOT / "scripts/vivado/gate_level.tcl"}}}\n')
            subprocess.run(['tclsh', str(path)], capture_output=True, text=True, check=True)
            lines = (Path(directory) / 'gate_level_boundary.xdc').read_text().splitlines()
        timed = {}
        for line in lines:
            if line.startswith('set_') and '-max' in line:
                words = line.replace('{', ' ').replace('}', ' ').replace('get_ports', ' ').split()
                timed[words[0], words[2]] = {word for word in words[5:] if word not in ('[', ']')}
        self.assertEqual(timed, {
            ('set_input_delay', 'system_clk'): {'request[0]', 'request[1]'},
            ('set_output_delay', 'system_clk'): {'reply[0]'},
            ('set_output_delay', 'peripheral_clk'): {'pads_out[0]', 'pads_out[1]', 'serial_out'}})


if __name__ == '__main__':
    unittest.main()
