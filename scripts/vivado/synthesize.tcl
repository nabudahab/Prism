# Out-of-context synthesis of the selected SoC at one hierarchy level: writes
# synthesis.xdc, post_synth.dcp, the synthesis_reports.tcl reports and
# configuration.txt into output_directory. At the SoC hierarchy it also applies
# the MMIO and IRQ CDC exceptions and then runs the cache-boundary audit; a
# failed audit exits 1 but leaves post_synth.dcp. implement_checkpoint.tcl
# places and routes the checkpoint. scripts/build/implementation.py runs it for
# make synth, route and gls and reuses an unchanged result. CONFIG selects the
# SoC through scripts/build/layout.py; the core package supplies the ISA.
# Arguments: part cpu_mhz threads output_directory hierarchy(soc|cpu|tile|core)
# architecture [NAME=VALUE | OPTION ...]. architecture is the manifest that
# supplies the memory primitives, or - for a design that uses none. Omitted
# leading arguments after part take the defaults below; part is required. Each NAME=VALUE overrides a
# top-level parameter (synth_design -generic). The SoC gate-level view selects
# the RAM reset entry here. A VALUE that is a Verilog number (decimal or sized literal such
# as 32'h80000000) is passed as a number, any other VALUE as a string. Values
# must not contain whitespace or quotes. Each other word, such as -directive
# AreaOptimized_high, is passed to synth_design in order; the GOAL entry of
# scripts/vivado/strategies.toml supplies them.

proc run_synthesis {root arguments} {
    set part ""
    set cpu_mhz 100
    set threads 4
    set output [file join $root build synth]
    set hierarchy soc
    set architecture -
    set names {part cpu_mhz threads output hierarchy architecture}
    for {set i 0} {$i < [llength $arguments] && $i < 6} {incr i} {
        set [lindex $names $i] [lindex $arguments $i]
    }
    set generics {}
    set synth_options {}
    foreach word [lrange $arguments 6 end] {
        if {[regexp {^([A-Za-z_][A-Za-z0-9_]*)=([^\s"]+)$} $word -> name value]} {
            if {![regexp {^([0-9]+|[0-9]*'[sS]?[bBoOdDhH][0-9a-fA-F_xXzZ]+)$} $value]} {
                set value "\"$value\""
            }
            lappend generics -generic "$name=$value"
        } elseif {[regexp {^-?[A-Za-z][A-Za-z0-9_]*$} $word]} {
            lappend synth_options $word
        } else {
            error "Expected: part cpu_mhz threads output_directory hierarchy(soc|cpu|tile|core) architecture \[NAME=VALUE | OPTION ...\]"
        }
    }
    if {![string is double -strict $cpu_mhz] || $cpu_mhz <= 0} {
        error "CPU_MHZ must be positive"
    }
    if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
        error "SYN_THREADS must be an integer from 1 to 8"
    }
    if {$hierarchy ni {soc cpu tile core}} {
        error "Synthesis hierarchy must be soc, cpu, tile, or core"
    }
    set output [file normalize $output]
    file mkdir $output
    # Clear successful-run artifacts so a failed rerun cannot leave stale results.
    foreach artifact {post_synth.dcp summary.txt timing_summary.rpt critical_paths.rpt
                      utilization.rpt utilization_hierarchical.rpt clock_interaction.rpt
                      check_timing.rpt frequency_estimate.csv clocks.rpt dcache_boundary cache_boundary
                      cache_boundary.txt configuration.txt} {
        file delete -force [file join $output $artifact]
    }
    if {$part eq ""} {error "Synthesis requires an FPGA part"}
    set system_period [expr {1000.0 / $cpu_mhz}]
    create_project -in_memory -part $part
    set_param general.maxThreads $threads
    set memories [expr {$architecture eq "-" ? {} : [list --architecture $architecture]}]
    eval [exec python3 [file join $root scripts build layout.py] --format tcl --hierarchy $hierarchy {*}$memories]
    set_property include_dirs $layout_include_dirs [current_fileset]
    read_verilog -sv $layout_sources
    set top $layout_synthesis_top

    # system_clk on port clk runs at cpu_mhz with the 0.200-ns uncertainty the
    # board XDCs also use; peripheral_clk is the fixed 100-MHz (10 ns) board
    # peripheral clock. Resets are asynchronous, and the zero I/O delays are
    # placeholders that implementation reports treat as provisional.
    set constraints [file join $output synthesis.xdc]
    set file [open $constraints w]
    puts $file "create_clock -name system_clk -period $system_period \[get_ports clk\]"
    puts $file {set_clock_uncertainty 0.200 [get_clocks *]}
    if {$hierarchy eq "soc"} {
        puts $file {create_clock -name peripheral_clk -period 10.000 [get_ports peripheral_clk]}
        puts $file {set_false_path -from [get_ports {n_rst peripheral_n_rst}]}
        puts $file {set_input_delay 0.0 -clock system_clk [get_ports {dbg_addr[*] dbg_write dbg_data_in[*]}]}
        puts $file {set_output_delay 0.0 -clock system_clk [get_ports {dbg_data_out[*] halted}]}
    } else {
        puts $file {set_false_path -from [get_ports n_rst]}
        puts $file {set_input_delay 0.0 -clock system_clk [get_ports -filter {DIRECTION == IN && NAME != clk && NAME != n_rst}]}
        puts $file {set_output_delay 0.0 -clock system_clk [all_outputs]}
    }
    close $file
    read_xdc $constraints

    puts "Synthesis target: $part; hierarchy $hierarchy; system clock $cpu_mhz MHz"
    synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt {*}$synth_options {*}$generics
    if {[llength [get_clocks -quiet system_clk]] != 1} {
        error "Expected one system clock"
    }
    if {$hierarchy eq "soc"} {
        if {[llength [get_clocks -quiet peripheral_clk]] != 1} {
            error "Expected fixed peripheral clock"
        }
        source [file join $root scripts vivado mmio_cdc.tcl]
        constrain_mmio_cdc
        source [file join $root scripts vivado interrupt_cdc.tcl]
        constrain_interrupt_cdc
        source [file join $root scripts vivado soc_reset.tcl]
        constrain_soc_reset
    }
    write_checkpoint -force [file join $output post_synth.dcp]
    source [file join $root scripts vivado synthesis_reports.tcl]
    if {$hierarchy eq "soc"} {
        set description $layout_description
    } elseif {$hierarchy eq "cpu"} {
        set description "$layout_num_tiles tile(s) and memory fabric; external memory target"
    } elseif {$hierarchy eq "core"} {
        set description "one native core; component-private external responses; no tile memory adapter or caches"
    } else {
        set description "one selected core tile; external instruction/data responses"
    }
    write_synthesis_reports $output $part $cpu_mhz $system_period $layout_num_tiles $description $hierarchy
    if {$hierarchy eq "soc"} {
        source [file join $root scripts vivado cache_request_boundary.tcl]
        if {$layout_cache_boundary} {
            check_cache_request_boundary [file join $output cache_boundary] $layout_num_tiles $layout_fabric_combinational $layout_data_request_bits $layout_response_capture_registers
        } else {
            set audit [open [file join $output cache_boundary.txt] w]
            puts $audit "Combined registered-cache audit requires registered boundaries on both tile channels."
            close $audit
        }
    }
    set config [open [file join $output configuration.txt] w]
    puts $config "EXECUTION_LANES=independent"
    puts $config "HIERARCHY=$hierarchy"
    close $config

}

set root [file dirname [file dirname [file dirname [file normalize [info script]]]]]
if {[catch {run_synthesis $root $argv} message options]} {
    puts stderr "Synthesis failed: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
