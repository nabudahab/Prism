# Out-of-context place and route of a synthesized checkpoint, without board pin
# assignments or a bitstream, using one strategy of scripts/vivado/strategies.toml.
# Writes post_place.dcp, post_route.dcp, route/timing/DRC reports,
# setup_by_edge.csv, summary.txt and timing.json into the output directory.
# scripts/build/implementation.py runs it once per attempt for make route and
# scripts/gate_level.py (timing and routed modes) and writes the strategy file.
# vivado -mode batch -source scripts/vivado/implement_checkpoint.tcl -tclargs checkpoint output threads strategy_file
# Environment, set by hand:
#   PRISM_RESUME_ROUTED=1   treat the input checkpoint as routed and skip
#                           the strategy's steps

proc implement_checkpoint {arguments} {
    if {[llength $arguments] != 4} {error "Expected checkpoint output_directory threads strategy_file"}
    set checkpoint [file normalize [lindex $arguments 0]]
    set output [file normalize [lindex $arguments 1]]
    # The strategy file sets globals; source it at global scope.
    uplevel #0 [list source [file normalize [lindex $arguments 3]]]
    source [file join [file dirname [file normalize [info script]]] strategy_steps.tcl]
    set resume_routed [expr {[info exists ::env(PRISM_RESUME_ROUTED)] && $::env(PRISM_RESUME_ROUTED) == 1}]
    file mkdir $output
    foreach artifact {post_place.dcp post_route.dcp route_status.rpt utilization.rpt
                      timing_summary.rpt setup_paths.rpt hold_paths.rpt drc.rpt
                      check_timing.rpt clocks.rpt setup_by_edge.csv summary.txt timing.json
                      internal_setup_paths.rpt internal_hold_paths.rpt internal_summary.txt} {
        if {[file normalize [file join $output $artifact]] ne $checkpoint} {
            file delete -force [file join $output $artifact]
        }
    }
    set_param general.maxThreads [lindex $arguments 2]
    open_checkpoint $checkpoint
    # HD.CLK_SRC names the global buffer that drives each out-of-context clock
    # port, so clock routing is timed. The sites stand in for a board clock
    # buffer and come from no platform.
    set_property HD.CLK_SRC BUFGCTRL_X0Y0 [get_ports clk]
    if {[llength [get_ports -quiet peripheral_clk]]} {set_property HD.CLK_SRC BUFGCTRL_X0Y1 [get_ports peripheral_clk]}
    if {!$resume_routed} {
        run_strategy_steps $::prism_place_steps
        write_checkpoint -force [file join $output post_place.dcp]
        run_strategy_steps $::prism_route_steps
    }
    write_checkpoint -force [file join $output post_route.dcp]
    write_timing_result $output $::prism_strategy
    report_route_status -file [file join $output route_status.rpt]
    report_utilization -file [file join $output utilization.rpt]
    report_timing_summary -report_unconstrained -check_timing_verbose -max_paths 20 -file [file join $output timing_summary.rpt]
    report_timing -delay_type max -path_type full_clock_expanded -max_paths 20 -file [file join $output setup_paths.rpt]
    report_timing -delay_type min -path_type full_clock_expanded -max_paths 20 -file [file join $output hold_paths.rpt]
    # Register-to-register reports exclude the I/O ports, whose external
    # delays are provisional.
    set sequential [get_cells -hier -filter {IS_SEQUENTIAL == 1}]
    report_timing -delay_type max -from $sequential -to $sequential -path_type full_clock_expanded -max_paths 20 -file [file join $output internal_setup_paths.rpt]
    report_timing -delay_type min -from $sequential -to $sequential -path_type full_clock_expanded -max_paths 20 -file [file join $output internal_hold_paths.rpt]
    set internal_setup [get_timing_paths -quiet -setup -from $sequential -to $sequential -max_paths 1]
    set internal_hold [get_timing_paths -quiet -hold -from $sequential -to $sequential -max_paths 1]
    set internal_summary [open [file join $output internal_summary.txt] w]
    puts $internal_summary "Register-to-register setup slack: [get_property SLACK $internal_setup] ns"
    puts $internal_summary "Register-to-register hold slack: [get_property SLACK $internal_hold] ns"
    puts $internal_summary "Worst internal hold path: [get_property STARTPOINT_PIN $internal_hold] -> [get_property ENDPOINT_PIN $internal_hold]"
    close $internal_summary
    report_drc -file [file join $output drc.rpt]
    check_timing -verbose -file [file join $output check_timing.rpt]
    report_clocks -file [file join $output clocks.rpt]
    set csv [open [file join $output setup_by_edge.csv] w]
    puts $csv "launch_edge,capture_edge,requirement_ns,slack_ns,normalized_period_ns,startpoint,endpoint"
    set period [get_property PERIOD [get_clocks system_clk]]
    set limiting_period 0.0
    foreach launch_edge {rise fall} {
        foreach capture_edge {rise fall} {
            set paths [get_timing_paths -quiet -setup -${launch_edge}_from [get_clocks system_clk] -${capture_edge}_to [get_clocks system_clk] -max_paths 1]
            if {[llength $paths] == 0} {continue}
            set path [lindex $paths 0]
            set requirement [get_property REQUIREMENT $path]
            set slack [get_property SLACK $path]
            set needed [expr {$period * ($requirement - $slack) / $requirement}]
            if {$needed > $limiting_period} {set limiting_period $needed}
            puts $csv "$launch_edge,$capture_edge,$requirement,$slack,$needed,[get_property STARTPOINT_PIN $path],[get_property ENDPOINT_PIN $path]"
        }
    }
    close $csv
    set setup [get_timing_paths -quiet -setup -max_paths 1]
    set hold [get_timing_paths -quiet -hold -max_paths 1]
    set summary [open [file join $output summary.txt] w]
    puts $summary "OUT-OF-CONTEXT PLACED AND ROUTED INTERNAL DESIGN"
    puts $summary "Clock source: BUFGCTRL_X0Y0; target period: $period ns"
    puts $summary "Implementation strategy: $::prism_strategy"
    puts $summary "Worst setup slack: [get_property SLACK $setup] ns"
    puts $summary "Worst hold slack: [get_property SLACK $hold] ns"
    puts $summary [format "Setup-derived normalized period: %.3f ns (%.2f MHz)" $limiting_period [expr {1000.0 / $limiting_period}]]
    puts $summary "Worst setup path: [get_property STARTPOINT_PIN $setup] -> [get_property ENDPOINT_PIN $setup]"
    puts $summary "No board pin assignments or bitstream; debug I/O retains provisional zero external delay."
    close $summary
}
if {[catch {implement_checkpoint $argv} message options]} {
    puts stderr "Implementation failed: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
