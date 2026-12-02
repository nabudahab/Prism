# Reports and the setup-derived frequency estimate (frequency_estimate.csv,
# summary.txt) for an open synthesized design; called by synthesize.tcl. Can
# also be sourced after reopening post_synth.dcp; cpu_mhz/system_period must
# match that checkpoint's constraints. description and hierarchy label the
# summary.
proc write_synthesis_reports {output part cpu_mhz system_period {tile_count 1} {description ""} {hierarchy soc}} {
    report_utilization -file [file join $output utilization.rpt]
    report_utilization -hierarchical -file [file join $output utilization_hierarchical.rpt]
    report_clocks -file [file join $output clocks.rpt]
    report_clock_interaction -file [file join $output clock_interaction.rpt]
    check_timing -verbose -file [file join $output check_timing.rpt]
    report_timing_summary -report_unconstrained -check_timing_verbose -max_paths 20 -file [file join $output timing_summary.rpt]
    report_timing -delay_type max -path_type full_clock_expanded -max_paths 20 -file [file join $output critical_paths.rpt]

    # Scale the worst system_clk setup path of each launch/capture edge pair to
    # the full period: needed = period * (requirement - slack) / requirement.
    # Half-cycle register-file/CSR paths have a half-period requirement, so
    # period - WNS would understate the limiting period. peripheral_clk paths
    # appear only in timing_summary.rpt.
    set csv [open [file join $output frequency_estimate.csv] w]
    puts $csv "launch_clock,launch_edge,capture_clock,capture_edge,requirement_ns,slack_ns,estimated_system_period_ns"
    set limiting_period 0.0
    set limiting_path ""
    foreach launch [get_clocks system_clk] {
        foreach capture [get_clocks system_clk] {
            foreach launch_edge {rise fall} {
                foreach capture_edge {rise fall} {
                    set paths [get_timing_paths -quiet -setup -${launch_edge}_from $launch -${capture_edge}_to $capture -max_paths 1]
                    if {[llength $paths] == 0} {continue}
                    set path [lindex $paths 0]
                    set requirement [get_property REQUIREMENT $path]
                    set slack [get_property SLACK $path]
                    if {$requirement <= 0} {error "Nonpositive setup requirement; cannot estimate frequency"}
                    set needed [expr {$system_period * ($requirement - $slack) / $requirement}]
                    puts $csv "$launch,$launch_edge,$capture,$capture_edge,$requirement,$slack,$needed"
                    if {$needed > $limiting_period} {
                        set limiting_period $needed
                        set limiting_path "$launch/$launch_edge -> $capture/$capture_edge: [get_property STARTPOINT_PIN $path] -> [get_property ENDPOINT_PIN $path]"
                    }
                }
            }
        }
    }
    close $csv
    if {$limiting_period <= 0} {error "No timed register paths found"}
    set setup_slack [get_property SLACK [get_timing_paths -quiet -setup -max_paths 1]]
    set hold_slack [get_property SLACK [get_timing_paths -quiet -hold -max_paths 1]]
    if {$hierarchy eq "soc"} {
        set clock_description "shared CPU/system/RAM"
        set period_description "system/RAM"
        set timing_note "CPU estimate includes rising/falling-edge paths and 0.200 ns uncertainty; CPU/RAM share one clock. Peripheral clock is fixed 100 MHz and checked separately."
        set io_note "Debug I/O constraints use zero external delay; board timing requires real budgets."
    } else {
        set clock_description $hierarchy
        set period_description $hierarchy
        set timing_note "Estimate includes rising/falling-edge paths and 0.200 ns uncertainty for the selected $hierarchy boundary. Memory responses are supplied externally."
        set io_note "Boundary I/O constraints use zero external delay; integration timing requires real budgets."
    }
    set summary [open [file join $output summary.txt] w]
    set lines [list \
        "SYNTHESIS-ONLY ESTIMATE (unplaced/unrouted; not a verified maximum frequency)" \
        "Part: $part" \
        "Hierarchy: $description" \
        "Requested $clock_description clock: $cpu_mhz MHz" \
        [format "Estimated limiting %s period: %.3f ns" $period_description $limiting_period] \
        [format "Estimated %s frequency: %.2f MHz" $period_description [expr {1000.0/$limiting_period}]] \
        [format "Estimated CPU frequency: %.2f MHz" [expr {1000.0/$limiting_period}]] \
        [format "Worst setup slack at requested clocks: %.3f ns" $setup_slack] \
        [format "Worst hold slack: %.3f ns (slowing the clock does not resolve same-edge hold failures)" $hold_slack] \
        "Limiting register path: $limiting_path" \
        $timing_note \
        "Excludes external I/O timing and asynchronous reset from the frequency estimate." \
        $io_note \
        "No physical clock-buffer location is supplied; clock delay/skew estimates are provisional." \
        "Placement, routing, hold/pulse-width closure and board clock/reset design are still required." \
        "Outputs: $output"]
    foreach line $lines {puts $summary $line; puts $line}
    close $summary
}
