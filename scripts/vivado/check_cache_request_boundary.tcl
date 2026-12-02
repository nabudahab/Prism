# Standalone cache-boundary audit (cache_request_boundary.tcl) of a saved
# post-synthesis checkpoint, run by hand. The optional arguments are
# check_cache_request_boundary's tile_count, stateless, data_request_bits and
# response_capture_registers, in that order. Their defaults, 1 0 0 {}, audit
# one tile with a stateful or stateless memory controller, a 95-, 103- or
# 106-bit D-cache request bank and no response-capture registers.
# synthesize.tcl runs the audit with the values that
# python3 scripts/build/layout.py --config <SoC manifest> --format tcl prints as
# layout_num_tiles, layout_fabric_combinational, layout_data_request_bits and
# layout_response_capture_registers; pass those to repeat it exactly.
# Usage: vivado -mode batch -source scripts/vivado/check_cache_request_boundary.tcl \
#        -tclargs path/to/post_synth.dcp path/to/audit_directory \
#        [tile_count [stateless [data_request_bits [response_capture_registers]]]]
source [file join [file dirname [info script]] cache_request_boundary.tcl]
if {[llength $argv] < 2 || [llength $argv] > 6} {
    error "Expected checkpoint, output_directory and up to four audit arguments: tile_count stateless data_request_bits response_capture_registers"
}
set audit_arguments [lrange $argv 2 end]
set default_arguments [list 1 0 0 {}]
set audit_arguments [concat $audit_arguments [lrange $default_arguments [llength $audit_arguments] end]]
open_checkpoint [lindex $argv 0]
check_cache_request_boundary [file normalize [lindex $argv 1]] {*}$audit_arguments
exit
