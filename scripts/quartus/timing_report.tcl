# Multicorner Quartus Timing Analyzer report for scripts/quartus/implement.tcl.
# Arguments: project_name output_directory strategy_name
# Writes timing.json, summary.txt and timing_summary.rpt into output_directory.
package require ::quartus::project
package require ::quartus::sta

proc min_slack {current candidate} {
    if {$candidate eq "null"} {
        return $current
    }
    if {$current eq "null" || $candidate < $current} {
        return $candidate
    }
    return $current
}

proc worst_path {args} {
    set paths [get_timing_paths {*}$args -npaths 1]
    if {[get_collection_size $paths] == 0} {
        return [list "null" "" ""]
    }
    foreach_in_collection path $paths {
        return [list [format %.3f [get_path_info $path -slack]] \
                     [get_node_info -name [get_path_info $path -from]] \
                     [get_node_info -name [get_path_info $path -to]]]
    }
    return [list "null" "" ""]
}

proc run_timing {arguments} {
    if {[llength $arguments] != 3} {
        error "Expected: project_name output_directory strategy_name"
    }
    lassign $arguments project output strategy
    set output [file normalize $output]
    cd $output
    project_open $project
    create_timing_netlist
    read_sdc
    update_timing_netlist

    if {$project eq "prism_system" && [file isfile [file join $output board_config.tcl]]} {
        set quartus_spi_count 0
        source [file join $output board_config.tcl]
        for {set i 0} {$i < $quartus_spi_count} {incr i} {
            if {[get_collection_size [get_clocks -nowarn board_spi_${i}]] == 0} {
                error "Missing required SPI generated clock board_spi_${i}"
            }
        }
    }

    set setup "null"
    set hold "null"
    set internal_setup "null"
    set internal_hold "null"
    set worst_from ""
    set worst_to ""
    set worst_check "setup"
    set worst_corner ""
    set worst_setup_corner ""
    set worst_hold_corner ""

    set corners [get_available_operating_conditions]
    set corner_list {}
    if {[get_collection_size $corners] == 0} {
        lappend corner_list ""
    } else {
        foreach_in_collection corner $corners {
            lappend corner_list $corner
        }
    }
    foreach corner $corner_list {
        if {$corner ne ""} {
            set_operating_conditions $corner
            update_timing_netlist
        }
        foreach check {-setup -recovery} {
            lassign [worst_path $check] c_setup c_from c_to
            if {$c_setup ne "null" && ($setup eq "null" || $c_setup < $setup)} {
                set setup $c_setup
                set worst_from $c_from
                set worst_to $c_to
                set worst_check [string trimleft $check "-"]
                if {$corner ne ""} {
                    set worst_setup_corner $corner
                    set worst_corner [get_operating_conditions_info $corner -display_name]
                }
            }
            lassign [worst_path $check -from [all_registers] -to [all_registers]] c_isetup _ _
            set internal_setup [min_slack $internal_setup $c_isetup]
        }
        foreach check {-hold -removal} {
            lassign [worst_path $check] c_hold _ _
            if {$c_hold ne "null" && ($hold eq "null" || $c_hold < $hold)} {
                set hold $c_hold
                if {$corner ne ""} {
                    set worst_hold_corner $corner
                }
            }
            lassign [worst_path $check -from [all_registers] -to [all_registers]] c_ihold _ _
            set internal_hold [min_slack $internal_hold $c_ihold]
        }
    }

    set rpt [file join $output timing_summary.rpt]
    file delete -force $rpt
    if {$worst_setup_corner ne ""} {
        set_operating_conditions $worst_setup_corner
        update_timing_netlist
    }
    report_clock_fmax_summary -file $rpt
    report_timing -setup -npaths 20 -detail full_path -append -file $rpt
    report_timing -recovery -npaths 20 -detail full_path -append -file $rpt
    if {$worst_hold_corner ne ""} {
        set_operating_conditions $worst_hold_corner
        update_timing_netlist
    }
    report_timing -hold -npaths 20 -detail full_path -append -file $rpt
    report_timing -removal -npaths 20 -detail full_path -append -file $rpt

    set period "unknown"
    set clocks [get_clocks -nowarn system_clk]
    if {[get_collection_size $clocks] > 0} {
        foreach_in_collection clk $clocks {
            set period [get_clock_info -period $clk]
            break
        }
    }

    set json_handle [open [file join $output timing.json] w]
    puts $json_handle "{\"strategy\": \"$strategy\", \"setup\": $setup, \"hold\": $hold, \"internal_setup\": $internal_setup, \"internal_hold\": $internal_hold}"
    close $json_handle

    set summary [open [file join $output summary.txt] w]
    if {$project eq "prism_system"} {
        puts $summary "PLACED AND ROUTED BOARD DESIGN (QUARTUS)"
    } else {
        puts $summary "OUT-OF-CONTEXT PLACED AND ROUTED INTERNAL DESIGN (QUARTUS)"
        puts $summary "Target period: $period ns"
    }
    puts $summary "Implementation strategy: $strategy"
    puts $summary "Worst setup slack: $setup ns (includes recovery)"
    puts $summary "Worst hold slack: $hold ns (includes removal)"
    puts $summary "Register-to-register setup slack: $internal_setup ns (includes recovery)"
    puts $summary "Register-to-register hold slack: $internal_hold ns (includes removal)"
    if {$worst_from ne ""} {
        puts $summary "Worst $worst_check path ($worst_corner): $worst_from -> $worst_to"
    }
    close $summary

    delete_timing_netlist
    project_close
}

if {![info exists ::prism_tcl_probe]} {
    if {[catch {run_timing $argv} message options]} {
        puts stderr "Timing analysis failed: $message"
        puts stderr [dict get $options -errorinfo]
        exit 1
    }
    exit 0
}
