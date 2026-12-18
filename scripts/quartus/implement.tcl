# Quartus Prime Pro place, route and timing analysis of a synthesized SoC or board project.
# Arguments: project synth_directory output_directory threads strategy_json [extra_sdc]
# Copies the synthesized Quartus project and qdb/ snapshot into output_directory,
# applies QSF name/value pairs from strategy_json and optional extra_sdc, runs
# quartus_fit, then runs timing_report.tcl via quartus_sta.
package require ::quartus::project
package require ::quartus::flow

proc read_strategy {path} {
    set handle [open $path r]
    set text [read $handle]
    close $handle
    set name "default"
    regexp {"strategy"\s*:\s*"([^"]+)"} $text -> name
    set options {}
    if {[regexp {"options"\s*:\s*\[([^\]]*)\]} $text -> body]} {
        foreach {full item} [regexp -all -inline {"([^"]+)"} $body] {
            lappend options $item
        }
    }
    return [list $name $options]
}

proc copy_project {synth_dir output_dir project} {
    foreach name [list ${project}.qpf ${project}.qsf synthesis.sdc board_clock.sdc board_config.tcl sources.tcl] {
        set src [file join $synth_dir $name]
        if {[file isfile $src]} {
            file copy -force $src [file join $output_dir $name]
        }
    }
    set qdb_src [file join $synth_dir qdb]
    set qdb_dst [file join $output_dir qdb]
    if {![file isdirectory $qdb_src]} {
        error "Missing Quartus synthesis database: $qdb_src"
    }
    file delete -force $qdb_dst
    file copy -force $qdb_src $qdb_dst
}

proc run_implement {arguments} {
    if {[llength $arguments] < 5 || [llength $arguments] > 6} {
        error "Expected: project synth_directory output_directory threads strategy_json \[extra_sdc\]"
    }
    lassign $arguments project synth_dir output threads strategy_json extra_sdc
    if {$project ni {prism_synth prism_system}} {
        error "Quartus project must be prism_synth or prism_system: $project"
    }
    if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
        error "THREADS must be an integer from 1 to 8"
    }
    set script_dir [file dirname [file normalize [info script]]]
    set synth_dir [file normalize $synth_dir]
    set output [file normalize $output]
    set strategy_json [file normalize $strategy_json]
    if {$extra_sdc ne ""} {
        set extra_sdc [file normalize $extra_sdc]
    }
    lassign [read_strategy $strategy_json] strategy_name strategy_options
    if {[llength $strategy_options] % 2 != 0} {
        error "Quartus strategy options must be QSF name/value pairs: $strategy_options"
    }
    file mkdir $output
    foreach artifact [list ${project}.fit.rpt timing.json summary.txt timing_summary.rpt timing_miss.txt] {
        file delete -force [file join $output $artifact]
    }
    copy_project $synth_dir $output $project

    cd $output
    project_open $project
    set_global_assignment -name NUM_PARALLEL_PROCESSORS $threads
    if {$extra_sdc ne ""} {
        set_global_assignment -name SDC_FILE $extra_sdc
    }
    foreach {qsf_name qsf_value} $strategy_options {
        set_global_assignment -name $qsf_name $qsf_value
    }
    export_assignments
    puts "Quartus Fitter strategy: $strategy_name ($strategy_options)"
    execute_module -tool fit
    project_close

    set fit_report [file join $output ${project}.fit.rpt]
    if {![file isfile $fit_report]} {
        error "Quartus Fitter did not produce $fit_report"
    }

    set timing_script [file join $script_dir timing_report.tcl]
    set quartus_bin [file dirname [file normalize [info nameofexecutable]]]
    set quartus_sta [file join $quartus_bin quartus_sta]
    if {![file executable $quartus_sta]} {
        set quartus_sta quartus_sta
    }
    exec $quartus_sta -t $timing_script $project $output $strategy_name >@ stdout 2>@ stderr

    if {![file isfile [file join $output timing.json]]} {
        error "Quartus Timing Analyzer did not produce timing.json"
    }
}

if {![info exists ::prism_tcl_probe]} {
    if {[catch {run_implement $argv} message options]} {
        puts stderr "Implementation failed: $message"
        puts stderr [dict get $options -errorinfo]
        exit 1
    }
    exit 0
}
