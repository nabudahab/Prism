# Per-domain clock diagnostics for generated system builds. The synthesis and
# implementation scripts that scripts/build/system_platform.py generates source
# this file and call report_system_clocks after synthesis and after routing,
# then assert_system_timing.
# report_system_clocks writes clock_timing_<stage>.csv and .txt and returns the text.
#   domains   list of {domain clocks requested_mhz owners fixed peripheral merged}:
#             clock objects, declared rate, CPU SoCs, whether a device or the
#             memory controller fixes the rate, whether the domain drives
#             SoC peripherals, and the [clocks] names of the same rate that
#             scripts/build/system.py merged into it
#   vco_mhz, min_divider, max_divider  MMCM output grid for retry suggestions
# Frequency estimates normalize each launch/capture edge pair, including
# half-cycle paths, to its clock period. Inter-domain paths and hold remain
# separate timing checks.
# Domains on one implemented clock share their same-clock paths, so the text
# prints them as one line; the CSV keeps one row per domain. The text places a
# failing worst setup path by its launch and capture clocks and its endpoints.
# It suggests a CPU clock retry only when one implemented clock that carries
# CPU domains launches and captures that path and neither end is a port.
proc report_system_clocks {output stage domains vco_mhz min_divider max_divider} {
    set csv [open [file join $output clock_timing_${stage}.csv] w]
    puts $csv "domain,requested_mhz,configured_mhz,setup_estimate_mhz,setup_slack_ns,hold_slack_ns,retry_mhz"
    set worst_paths [get_timing_paths -quiet -setup -max_paths 1]
    set worst_setup ""
    if {[llength $worst_paths]} {
        set worst_setup [get_property SLACK [lindex $worst_paths 0]]
    }
    # entries keeps output order: {line <text>} for an unused domain, or
    # {clock <name>} at the first domain on that clock.
    set entries {}
    set clock_names {}
    foreach record $domains {
        lassign $record domain clocks requested owners fixed peripheral merged
        if {[llength $clocks] == 0 && $owners eq "" && !$fixed && !$peripheral} {
            # Unused external domains are legal system declarations. Vivado
            # may remove their buffers; that is not an implementation failure.
            lappend entries [list line "$domain: requested $requested MHz; configured frequency unavailable (unused domain optimized away)"]
            puts $csv "$domain,$requested,,,,,"
            continue
        }
        if {[llength $clocks] != 1} {error "$domain: expected exactly one implemented clock; found $clocks"}
        set clock [lindex $clocks 0]
        if {$clock ni $clock_names} {
            lappend clock_names $clock
            lappend entries [list clock $clock]
            set period [get_property PERIOD $clock]
            set limiting 0.0
            set setup ""
            foreach launch_edge {rise fall} {
                foreach capture_edge {rise fall} {
                    set paths [get_timing_paths -quiet -setup -${launch_edge}_from $clock -${capture_edge}_to $clock -max_paths 1]
                    if {[llength $paths] == 0} {continue}
                    set path [lindex $paths 0]
                    set requirement [get_property REQUIREMENT $path]
                    set slack [get_property SLACK $path]
                    if {$setup eq "" || $slack < $setup} {set setup $slack}
                    if {$requirement > 0} {
                        set needed [expr {$period * ($requirement - $slack) / $requirement}]
                        if {$needed > $limiting} {set limiting $needed}
                    }
                }
            }
            set hold_paths [get_timing_paths -quiet -hold -from $clock -to $clock -max_paths 1]
            set hold ""
            if {[llength $hold_paths]} {set hold [get_property SLACK [lindex $hold_paths 0]]}
            set estimate ""
            if {$limiting > 0} {set estimate [expr {1000.0 / $limiting}]}
            # Same-clock results of this clock, shared by every domain on it.
            set clock_configured($clock) [expr {1000.0 / $period}]
            set clock_requested($clock) $requested
            set clock_setup($clock) $setup
            set clock_hold($clock) $hold
            set clock_estimate($clock) $estimate
            set clock_domains($clock) {}
            set clock_owners($clock) {}
            set clock_fixed($clock) 0
            set clock_retries($clock) {}
        }
        set setup $clock_setup($clock)
        set estimate $clock_estimate($clock)
        lappend clock_domains($clock) $domain
        if {$owners ne ""} {lappend clock_owners($clock) {*}$owners}
        if {$fixed} {set clock_fixed($clock) 1}
        set retry ""
        if {$setup ne "" && $setup < 0 && $estimate ne "" && $owners ne "" && !$fixed} {
            # Suggest the fastest grid frequency below both the request and the estimate.
            for {set divider $min_divider} {$divider <= $max_divider} {incr divider} {
                set candidate [expr {double($vco_mhz) / $divider}]
                if {$candidate < $requested && $candidate < $estimate} {
                    set retry [format %.15g $candidate]
                    break
                }
            }
            lappend clock_retries($clock) [list $domain $retry $peripheral $merged]
        }
        puts $csv "$domain,$requested,$clock_configured($clock),$estimate,$setup,$clock_hold($clock),$retry"
    }
    close $csv

    # worst_clock is the implemented clock that launches and captures a failing
    # worst setup path with neither end at a port; otherwise worst_place says
    # where that path lies.
    set worst_clock ""
    set worst_place ""
    set launch ""
    set capture ""
    if {$worst_setup ne "" && $worst_setup < 0} {
        set worst_path [lindex $worst_paths 0]
        set launch [get_property STARTPOINT_CLOCK $worst_path]
        set capture [get_property ENDPOINT_CLOCK $worst_path]
        set at_port 0
        foreach end [list [get_property STARTPOINT_PIN $worst_path] [get_property ENDPOINT_PIN $worst_path]] {
            if {$end ne "" && [get_property CLASS $end] eq "port"} {set at_port 1}
        }
        if {$at_port} {
            set worst_place "starts or ends at a port"
        } elseif {$launch eq "" || $capture eq ""} {
            set worst_place "lacks a launch or capture clock, so no same-clock estimate covers it"
        } elseif {$launch ne $capture} {
            set worst_place "crosses from clock $launch to clock $capture, so no same-clock estimate covers it"
        } elseif {$launch ni $clock_names} {
            set worst_place "stays on clock $launch, which no system clock domain uses"
        } else {
            set worst_clock $launch
        }
    }

    set lines [list "Clock diagnostics ($stage):"]
    foreach entry $entries {
        lassign $entry kind value
        if {$kind eq "line"} {
            lappend lines $value
            continue
        }
        set clock $value
        set names $clock_domains($clock)
        set shared [expr {[llength $names] > 1}]
        if {$shared} {
            set clock_label($clock) "[join [lrange $names 0 end-1] {, }] and [lindex $names end]"
            set label "$clock_label($clock) share one clock"
        } else {
            set clock_label($clock) [lindex $names 0]
            set label $clock_label($clock)
        }
        set text [format "%s (CPU SoCs: %s): requested %.12g MHz; configured %.12g MHz" $label \
                      [join $clock_owners($clock) { }] $clock_requested($clock) $clock_configured($clock)]
        if {$clock_estimate($clock) ne ""} {
            append text [format "; same-clock setup estimate %.3f MHz" $clock_estimate($clock)]
        } else {
            append text "; setup estimate unavailable (no usable same-clock setup paths)"
        }
        append text "; setup slack $clock_setup($clock) ns; hold slack $clock_hold($clock) ns"
        # A retry moves only that domain's clock; a path on a shared clock can
        # belong to another domain, and a domain that also clocks peripherals
        # moves their rate too. A name merged into the domain keeps its own
        # rate, so it leaves the domain unless it gets the new rate as well.
        if {$clock eq $worst_clock} {
            foreach suggestion $clock_retries($clock) {
                lassign $suggestion domain retry peripheral merged
                if {$retry eq ""} {
                    append text "; no lower supported clock lies below this estimate"
                    continue
                }
                set advice "retry with $domain = $retry in \[clocks\]"
                if {[llength $merged]} {
                    append advice ", and with the same rate for [join $merged {, }] to keep one clock without a crossing"
                } elseif {$peripheral} {
                    append advice " to change the CPU and peripheral rate together, within the installed devices' clock limits"
                }
                if {$shared} {
                    append text "; if the worst setup path is a $domain-domain path, $advice (rebuild required)"
                } else {
                    append text "; $advice (rebuild required)"
                }
            }
        }
        if {$clock_fixed($clock)} {append text "; fixed-rate domain"}
        lappend lines $text
    }
    if {$worst_setup ne "" && $worst_setup < 0} {
        set worst "The worst setup path (setup $worst_setup ns)"
        if {$worst_clock eq ""} {
            lappend lines "$worst $worst_place; check its clocks and constraint before changing a clock rate."
        } elseif {[llength $clock_owners($worst_clock)] == 0} {
            lappend lines "$worst stays on the $clock_label($worst_clock) clock, which no CPU SoC uses; a CPU clock change does not repair it."
        } else {
            lappend lines "$worst stays on the $clock_label($worst_clock) clock."
        }
        # Equal slack on a clock that does not both launch and capture the
        # worst path belongs to another failing path.
        foreach clock $clock_names {
            set own [expr {$clock eq $launch && $clock eq $capture}]
            if {!$own && $clock_setup($clock) ne "" && $clock_setup($clock) == $worst_setup} {
                lappend lines "The $clock_label($clock) clock also has a same-clock setup path at $worst_setup ns."
            }
        }
    }
    lappend lines "Setup estimates cover same-clock paths only, with rising/falling edges normalized; they are not verified maximum frequencies."
    if {$stage eq "post_synth"} {lappend lines "Synthesis estimates are unplaced/unrouted; implementation is required to check timing."}
    lappend lines "Slower clocks require a new build and full timing checks. Cross-domain failures need separate analysis; reducing frequency does not repair same-edge hold failures."
    set summary [join $lines \n]
    set report [open [file join $output clock_timing_${stage}.txt] w]
    puts $report $summary
    close $report
    puts $summary
    return $summary
}

# Fails with the clock summary when worst setup or hold slack is negative,
# after writing the same message to timing_miss.txt in OUTPUT. Only this
# confirmed miss writes that file; scripts/build/implementation.py treats
# every other failure of the attempt as a tool failure.
proc assert_system_timing {output summary} {
    set setup [get_timing_paths -quiet -setup -max_paths 1]
    set hold [get_timing_paths -quiet -hold -max_paths 1]
    if {[llength $setup] == 0 || [llength $hold] == 0} {
        error "System timing could not be checked: missing setup/hold paths.\n$summary"
    }
    set setup_slack [get_property SLACK $setup]
    set hold_slack [get_property SLACK $hold]
    if {$setup_slack < 0 || $hold_slack < 0} {
        set message "System setup/hold timing did not close at its declared clocks (setup $setup_slack ns; hold $hold_slack ns).\nWorst setup path: [get_property STARTPOINT_PIN $setup] -> [get_property ENDPOINT_PIN $setup]\nWorst hold path: [get_property STARTPOINT_PIN $hold] -> [get_property ENDPOINT_PIN $hold]\n$summary"
        set file [open [file join $output timing_miss.txt] w]
        puts $file $message
        close $file
        error $message
    }
}
