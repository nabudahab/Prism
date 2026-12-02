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
if {$fault eq "empty"} {set cells [lsearch -all -inline -glob $cells *CPU*]}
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
        cells += ['domain_cpu_release_reg[0]', 'uart/rx_sync_reg[0]',
                  'bridge/request_meta_reg', 'other/interrupt_crossing.external_sync_reg[2]',
                  'other/not_interrupt_crossing.timer_sync_reg[0]']
        result = self.run_helper(cells)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({line.removeprefix('EXEMPT ') for line in result.stdout.splitlines()
                          if line.startswith('EXEMPT ')}, {stem + '[0]/D' for stem in stems} |
                         {cell + '/D' for cell in software})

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
        expected.update(('soc/tile_reset/observed_reg/D', 'soc/soc_reset/observed_meta_reg[0]/D',
                         'soc/soc_reset/released_meta_reg[0]/D',
                         'soc/watchdog_application_restart.request_sync_reg[0]/D',
                         'soc/watchdog_application_restart.hold_sync_reg[0]/D'))
        self.assertEqual(actual, expected)


if __name__ == '__main__':
    unittest.main()
