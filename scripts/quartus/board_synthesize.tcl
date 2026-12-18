# Board-level Quartus Prime Pro synthesis of prism_system_fpga.
# Arguments: output_directory threads
# Expects board_config.tcl in output_directory (written by scripts/build/toolchains/quartus.py).
# Generates Agilex Reset Release and IOPLL IP when requested, creates project prism_system,
# sources board.qsf and board.sdc, and runs quartus_syn.
package require ::quartus::project
package require ::quartus::flow

proc find_qsys_tool {name} {
    set quartus_bin [file dirname [file normalize [info nameofexecutable]]]
    set candidate [file join [file dirname [file dirname $quartus_bin]] qsys bin $name]
    if {[file executable $candidate]} {
        return $candidate
    }
    return $name
}

proc generate_ip {ip_deploy qsys_generate ip_dir name component family part params} {
    set cmd [list $ip_deploy \
        --component-name=$component \
        --output-name=$name \
        --family=$family \
        --part=$part \
        --output-directory=$ip_dir]
    foreach {key value} $params {
        lappend cmd --component-parameter=${key}=${value}
    }
    exec {*}$cmd >@ stdout 2>@ stderr
    set ip_file [file join $ip_dir ${name}.ip]
    if {![file isfile $ip_file]} {
        error "ip-deploy did not produce $ip_file"
    }
    exec $qsys_generate $ip_file --synthesis=VERILOG --family=$family --part=$part >@ stdout 2>@ stderr
    set qip_file [file join $ip_dir $name ${name}.qip]
    if {![file isfile $qip_file]} {
        error "qsys-generate did not produce $qip_file"
    }
    return $qip_file
}

proc run_board_synthesis {arguments} {
    if {[llength $arguments] != 2} {
        error "Expected: output_directory threads"
    }
    lassign $arguments output threads
    if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
        error "THREADS must be an integer from 1 to 8"
    }
    set script_dir [file dirname [file normalize [info script]]]
    set output [file normalize $output]
    file mkdir $output
    foreach artifact {prism_system.syn.rpt summary.txt} {
        file delete -force [file join $output $artifact]
    }
    source [file join $script_dir project.tcl]
    source [file join $output board_config.tcl]

    set ip_dir [file join $output ip]
    file delete -force $ip_dir
    set qip_files {}
    if {$quartus_reset_release ne "" || [llength $quartus_output_mhz] > 0} {
        file mkdir $ip_dir
        set ip_deploy [find_qsys_tool ip-deploy]
        set qsys_generate [find_qsys_tool qsys-generate]
        if {$quartus_reset_release ne ""} {
            lappend qip_files [generate_ip $ip_deploy $qsys_generate $ip_dir \
                prism_reset_release $quartus_reset_release $quartus_family $quartus_part {}]
        }
        if {[llength $quartus_output_mhz] > 0} {
            set params [list \
                gui_reference_clock_frequency $quartus_input_mhz \
                gui_number_of_clocks [llength $quartus_output_mhz] \
                gui_use_locked true]
            set index 0
            foreach mhz $quartus_output_mhz {
                lappend params gui_output_clock_frequency${index} $mhz
                incr index
            }
            lappend qip_files [generate_ip $ip_deploy $qsys_generate $ip_dir \
                prism_iopll $quartus_clock_primitive $quartus_family $quartus_part $params]
        }
    }

    cd $output
    create_quartus_project prism_system $quartus_family $quartus_part $quartus_top \
        $threads $quartus_opt_mode $quartus_include_dirs $quartus_sources
    source $quartus_qsf
    # Declare board_clk before IP QIP files so altera_iopll's entity SDC derives
    # generated clocks from it, then read board.sdc after IP clocks exist.
    set input_period [format %.6f [expr {1000.0 / $quartus_input_mhz}]]
    set clock_sdc [file join $output board_clock.sdc]
    set handle [open $clock_sdc w]
    puts $handle "create_clock -name board_clk -period $input_period \[get_ports {$quartus_input_port}\]"
    close $handle
    set_global_assignment -name SDC_FILE board_clock.sdc
    foreach qip $qip_files {
        set_global_assignment -name QIP_FILE $qip
    }
    set_global_assignment -name SDC_FILE $quartus_sdc
    set_global_assignment -name SDC_FILE $quartus_timing_sdc

    puts "Quartus board synthesis target: $quartus_part ($quartus_family); top $quartus_top; mode $quartus_opt_mode"
    export_assignments
    execute_module -tool syn
    project_close

    set report [file join $output prism_system.syn.rpt]
    if {![file isfile $report]} {
        error "Quartus board synthesis did not produce $report"
    }
    set summary [open [file join $output summary.txt] w]
    puts $summary "Target: $quartus_part ($quartus_family)"
    puts $summary "Top: $quartus_top"
    puts $summary "Optimization mode: $quartus_opt_mode"
    close $summary
}

if {![info exists ::prism_tcl_probe]} {
    if {[catch {run_board_synthesis $argv} message options]} {
        puts stderr "Board synthesis failed: $message"
        puts stderr [dict get $options -errorinfo]
        exit 1
    }
    exit 0
}
