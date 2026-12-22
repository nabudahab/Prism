# Exempt asynchronous assertion inputs only at the local reset synchronizers and
# at each reset leaf's witnesses, whose clear can release on another clock: only
# the sequencer's synchronizers read them. The last synchronizer stage's Q to
# block reset-pin recovery/removal paths remain timed.
# Board-domain reset witnesses and application restart requests and holds
# cross as levels. Exempt their receiving first-stage data pins.
proc constrain_soc_reset {} {
    set reset_pins 0
    set data_pins 0
    foreach cell [get_cells -quiet -hier -filter {IS_SEQUENTIAL}] {
        set name [get_property NAME $cell]
        if {[regexp {(^|/)release_sync_reg\[[0-2]\]$} $name] ||
            [regexp {(^|/)[^/]*_reset/(observed|released)_reg$} $name]} {
            set pins [get_pins -quiet -of_objects $cell -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
            if {[llength $pins]} {
                set_false_path -to $pins
                incr reset_pins [llength $pins]
            }
        }
        if {[regexp {(^|/)(observed_meta|released_meta)_reg\[[0-9]+\]$} $name] ||
            [regexp {(^|/)[^/]*_reset/observed_reg$} $name] ||
            [regexp {(^|/)watchdog_application_restart\.(request|hold)_sync_reg\[0\]$} $name]} {
            set pins [get_pins -quiet -of_objects $cell -filter {REF_PIN_NAME == D}]
            if {[llength $pins] != 1} {error "Expected one reset witness data pin: $name"}
            set_false_path -to $pins
            incr data_pins
        }
    }
    puts "SOC_RESET: constrained $reset_pins synchronizer and witness assertion pins and $data_pins first-stage data pins"
}
