# Out-of-context synthesis for the Nexys Video part; fails unless nexys_video_adc
# keeps exactly one hard XADC and no unresolved black boxes. argv lists the
# adapter entry point's compilation units. No Make target runs it. From an empty
# directory, with Vivado's settings64.sh sourced and REPO set to the repository root:
#   vivado -mode batch -source $REPO/source/platform/nexys_video/adc/tb/synth.tcl -tclargs $REPO/source/platform/nexys_video/adc/rtl/nexys_video_adc.sv
foreach source $argv {
    read_verilog -sv $source
}
synth_design -top nexys_video_adc -part xc7a200tsbg484-1 -mode out_of_context
set converters [get_cells -hierarchical -filter {REF_NAME == XADC}]
if {[llength $converters] != 1} {
    error "Expected exactly one hard XADC, found [llength $converters]"
}
set blackboxes [get_cells -hierarchical -filter {IS_BLACKBOX == 1}]
if {[llength $blackboxes] != 0} {
    error "Unresolved black boxes: $blackboxes"
}
report_utilization -file utilization.rpt
write_checkpoint -force nexys_video_adc.dcp
puts "PASS: synthesis exactly one XADC, zero unresolved black boxes"
