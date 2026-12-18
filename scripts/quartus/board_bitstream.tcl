# Board-level Quartus Prime Pro bitstream (.sof) generation via quartus_asm.
# Arguments: attempt_directory threads output_sof
package require ::quartus::project
package require ::quartus::flow

proc run_bitstream {arguments} {
    if {[llength $arguments] != 3} {
        error "Expected: attempt_directory threads output_sof"
    }
    lassign $arguments attempt_dir threads output_sof
    if {![string is integer -strict $threads] || $threads < 1 || $threads > 8} {
        error "THREADS must be an integer from 1 to 8"
    }
    set attempt_dir [file normalize $attempt_dir]
    set output_sof [file normalize $output_sof]
    file delete -force $output_sof
    if {![file isfile [file join $attempt_dir prism_system.qpf]] ||
        ![file isdirectory [file join $attempt_dir qdb]]} {
        error "Missing routed Quartus project or qdb/ in $attempt_dir"
    }

    cd $attempt_dir
    project_open prism_system
    set_global_assignment -name NUM_PARALLEL_PROCESSORS $threads
    export_assignments
    execute_module -tool asm
    project_close

    set assembled [file join $attempt_dir prism_system.sof]
    if {![file isfile $assembled]} {
        error "Quartus Assembler did not produce $assembled"
    }
    file mkdir [file dirname $output_sof]
    file copy -force $assembled $output_sof
}

if {![info exists ::prism_tcl_probe]} {
    if {[catch {run_bitstream $argv} message options]} {
        puts stderr "Bitstream generation failed: $message"
        puts stderr [dict get $options -errorinfo]
        exit 1
    }
    exit 0
}
