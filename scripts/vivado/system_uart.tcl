# Timing exceptions for the UART-bridge synchronizers that scripts/build/system.py
# generates inside prism_system; generated system builds with a bridge source
# this after mmio_cdc.tcl. False-paths the D input of each <soc>_restart_sync[0]
# level sampler and the asynchronous CLR/PRE pins of each <soc>_cpu_release,
# <soc>_peripheral_release, <soc>_tile_<domain>_release and
# <soc>_device_<domain>_release chain. Data paths, later synchronizer stages and all
# MMIO bundled payloads stay timed.
proc constrain_system_uart {} {
    set first_stages 0
    set reset_pins 0
    foreach cell [get_cells -quiet -hier -filter {ASYNC_REG == TRUE}] {
        set name [get_property NAME $cell]
        if {[regexp {_restart_sync_reg\[0\]$} $name]} {
            set_false_path -to [get_pins -of_objects $cell -filter {REF_PIN_NAME == D}]
            incr first_stages
        }
        # These chains are generated inside prism_system; platform-level reset
        # chains keep their own input/reset constraints.
        if {[regexp {/[^/]+_(cpu|peripheral|tile_[A-Za-z0-9_]+|device_[A-Za-z0-9_]+)_release_reg\[[0-9]+\]$} $name]} {
            set pins [get_pins -quiet -of_objects $cell -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
            if {[llength $pins]} {
                set_false_path -to $pins
                incr reset_pins [llength $pins]
            }
        }
    }
    puts "SYSTEM_UART: constrained $first_stages first-stage level samplers and $reset_pins asynchronous reset pins"
}
