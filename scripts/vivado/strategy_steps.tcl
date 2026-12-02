# One implementation attempt's commands and its machine-readable timing
# result. scripts/build/implementation.py writes a strategy file that sets
# prism_place_steps and prism_route_steps from scripts/vivado/strategies.toml;
# implement_checkpoint.tcl and the generated board implementation script
# source both files and run the steps on an opened checkpoint.

# Run each command of a strategy stage, such as {opt_design -directive Explore}.
proc run_strategy_steps {steps} {
    foreach command $steps {
        puts "Strategy step: $command"
        {*}$command
    }
}

# Worst slack of the first path, or null when there is none.
proc worst_slack {paths} {
    if {[llength $paths] == 0} {
        return null
    }
    return [get_property SLACK [lindex $paths 0]]
}

# Write timing.json: worst setup and hold slack over every constrained path
# (setup, hold) and over register-to-register paths (internal_setup,
# internal_hold), in ns. The build uses it to choose between attempts.
proc write_timing_result {output strategy} {
    set sequential [get_cells -quiet -hier -filter {IS_SEQUENTIAL == 1}]
    set values [list \
        setup [worst_slack [get_timing_paths -quiet -setup -max_paths 1]] \
        hold [worst_slack [get_timing_paths -quiet -hold -max_paths 1]] \
        internal_setup [worst_slack [get_timing_paths -quiet -setup -from $sequential -to $sequential -max_paths 1]] \
        internal_hold [worst_slack [get_timing_paths -quiet -hold -from $sequential -to $sequential -max_paths 1]]]
    set fields [list "\"strategy\": \"$strategy\""]
    foreach {name value} $values {
        lappend fields "\"$name\": $value"
    }
    set file [open [file join $output timing.json] w]
    puts $file "{[join $fields {, }]}"
    close $file
}
