# Out-of-context Quartus Prime Pro synthesis of a SoC hierarchy.
# Arguments: part family cpu_mhz threads output_directory hierarchy(soc|cpu|tile|core) [opt_mode]
# Expects sources.tcl in output_directory defining quartus_top, quartus_include_dirs,
# and quartus_sources (written by scripts/build/toolchains/quartus.py).
package require ::quartus::project
package require ::quartus::flow

proc run_synthesis {arguments} {
    if {[llength $arguments] < 6} {
        error "Expected: part family cpu_mhz threads output_directory hierarchy(soc|cpu|tile|core) \[opt_mode\]"
    }
    lassign $arguments part family cpu_mhz threads output hierarchy opt_mode
    if {$opt_mode eq ""} {
        set opt_mode "HIGH_PERFORMANCE_EFFORT"
    }
    set opt_mode [string map {_ " "} $opt_mode]
    if {![string is double -strict $cpu_mhz] || $cpu_mhz <= 0} {
        error "CPU_MHZ must be positive"
    }
    if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
        error "THREADS must be an integer from 1 to 8"
    }
    if {$hierarchy ni {soc cpu tile core}} {
        error "Synthesis hierarchy must be soc, cpu, tile, or core"
    }
    set output [file normalize $output]
    file mkdir $output
    foreach artifact {prism_synth.syn.rpt summary.txt synthesis.sdc} {
        file delete -force [file join $output $artifact]
    }
    set prism_root [file dirname [file dirname [file dirname [file normalize [info script]]]]]
    source [file join $output sources.tcl]
    set top $quartus_top
    set system_period [format %.6f [expr {1000.0 / $cpu_mhz}]]

    cd $output
    project_new -overwrite prism_synth
    set_global_assignment -name FAMILY $family
    set_global_assignment -name DEVICE $part
    set_global_assignment -name TOP_LEVEL_ENTITY $top
    set_global_assignment -name NUM_PARALLEL_PROCESSORS $threads
    set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2012
    set_global_assignment -name VERILOG_CU_MODE MFCU
    set_global_assignment -name VERILOG_MACRO "SYNTHESIS=1"
    set_global_assignment -name OPTIMIZATION_MODE $opt_mode
    set_global_assignment -name PROJECT_OUTPUT_DIRECTORY .
    foreach directory $quartus_include_dirs {
        set_global_assignment -name SEARCH_PATH $directory
    }
    foreach source $quartus_sources {
        if {[file extension $source] eq ".v"} {
            set_global_assignment -name VERILOG_FILE $source
        } else {
            set_global_assignment -name SYSTEMVERILOG_FILE $source
        }
    }

    # Mark non-clock top ports virtual so out-of-context synthesis does not
    # fail on package pin limits.
    set_instance_assignment -name VIRTUAL_PIN ON -to *
    set_instance_assignment -name VIRTUAL_PIN OFF -to clk
    if {$hierarchy eq "soc"} {
        set_instance_assignment -name VIRTUAL_PIN OFF -to peripheral_clk
    }

    set sdc [file join $output synthesis.sdc]
    set handle [open $sdc w]
    puts $handle "create_clock -name system_clk -period $system_period \[get_ports {clk}\]"
    puts $handle {set_clock_uncertainty 0.200 [get_clocks *]}
    if {$hierarchy eq "soc"} {
        puts $handle {create_clock -name peripheral_clk -period 10.000 [get_ports {peripheral_clk}]}
        puts $handle {set_false_path -from [get_ports {n_rst peripheral_n_rst}]}
    } else {
        puts $handle {set_false_path -from [get_ports {n_rst}]}
    }
    close $handle
    set_global_assignment -name SDC_FILE $sdc

    puts "Quartus synthesis target: $part ($family); hierarchy $hierarchy; top $top; system clock $cpu_mhz MHz; mode $opt_mode"
    export_assignments
    execute_module -tool syn
    project_close

    set report [file join $output prism_synth.syn.rpt]
    if {![file isfile $report]} {
        error "Quartus synthesis did not produce $report"
    }
    set summary [open [file join $output summary.txt] w]
    puts $summary "Target: $part ($family)"
    puts $summary "Hierarchy: $hierarchy (top: $top)"
    puts $summary "System clock: $cpu_mhz MHz (period $system_period ns)"
    puts $summary "Optimization mode: $opt_mode"
    close $summary
}

if {[catch {run_synthesis $argv} message options]} {
    puts stderr "Synthesis failed: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
