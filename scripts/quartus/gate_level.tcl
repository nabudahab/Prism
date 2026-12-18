# Gate-level netlist export for Quartus Prime Pro via quartus_eda.
# Arguments: project_directory output_directory snapshot(synthesized|final)
# Writes output_directory/netlist.v using quartus_eda --simulation --tool=questa_oem --format=verilog.

proc run_netlist {arguments} {
    if {[llength $arguments] != 3} {
        error "Expected: project_directory output_directory snapshot(synthesized|final)"
    }
    lassign $arguments project_dir output snapshot
    if {$snapshot ni {synthesized final}} {
        error "Snapshot must be synthesized or final"
    }
    set project_dir [file normalize $project_dir]
    set output [file normalize $output]
    file mkdir $output
    set netlist [file join $output netlist.v]
    file delete -force $netlist [file join $output prism_synth.vo]

    set quartus_bin [file dirname [file normalize [info nameofexecutable]]]
    set quartus_eda [file join $quartus_bin quartus_eda]
    if {![file executable $quartus_eda]} {
        set quartus_eda quartus_eda
    }
    cd $project_dir
    exec $quartus_eda prism_synth --simulation --tool=questa_oem --format=verilog --snapshot=$snapshot --output_directory=$output >@ stdout 2>@ stderr

    set exported [file join $output prism_synth.vo]
    if {![file isfile $exported]} {
        error "quartus_eda did not produce $exported"
    }
    file rename -force $exported $netlist
}

if {[catch {run_netlist $argv} message options]} {
    puts stderr "Gate-level netlist export failed: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
