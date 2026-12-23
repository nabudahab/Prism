# Configure the connected FPGA over JTAG with a built bitstream. The
# configuration is volatile: it lasts until power-off or the next programming.
# Called by scripts/workflow.py for make program (HW_TARGET, HW_SERVER).
# Usage: vivado -mode batch -source program_board.tcl -tclargs <bitstream> <target> <server> <part>
#   target: substring of the JTAG target name (for example the cable serial),
#           or * for any.
#   server: hardware server URL; localhost:3121 starts a local server if needed.
#   part: FPGA part of the board, such as xc7a200tsbg484-1. The hardware server
#         reports a device without its package and speed grade.
set bitstream [file normalize [lindex $argv 0]]
set target_filter [lindex $argv 1]
set server [lindex $argv 2]
set part [lindex $argv 3]
if {![file isfile $bitstream]} {
    error "Bitstream not found: $bitstream"
}

open_hw_manager
connect_hw_server -url $server
# The hardware server can list one cable under more than one name, and a
# listed name may fail to open. Candidates are the matching targets that open
# and hold exactly one FPGA, of the board's part; exactly one candidate must remain.
set targets [get_hw_targets -quiet "*${target_filter}*"]
if {[llength $targets] == 0} {
    error "No JTAG target matches '$target_filter' on $server; check the PROG/JTAG cable and power"
}
set candidates {}
foreach target $targets {
    if {[catch {open_hw_target $target} message]} {
        puts "Skipping $target: $message"
        # A failed open still leaves the target open, which blocks the next one.
        catch {close_hw_target $target}
        continue
    }
    set devices [get_hw_devices -quiet -filter {PART =~ xc*}]
    if {[llength $devices] == 1} {
        set found [get_property PART [lindex $devices 0]]
        if {[string match "${found}*" $part]} {
            lappend candidates $target
        } else {
            puts "Skipping $target: it holds $found, not $part"
        }
    }
    close_hw_target $target
}
if {[llength $candidates] != 1} {
    error "Expected one JTAG target with one $part matching '$target_filter', found: '$candidates' among $targets; select one with HW_TARGET"
}
set target [lindex $candidates 0]
open_hw_target $target
# Vivado rejects a bitstream built for a different part when it programs it.
set devices [get_hw_devices -quiet -filter {PART =~ xc*}]
set device [lindex $devices 0]
current_hw_device $device
set_property PROGRAM.FILE $bitstream $device
program_hw_devices $device
refresh_hw_device $device
if {[get_property REGISTER.CONFIG_STATUS.BIT14_DONE_PIN $device] != 1} {
    error "Programming finished but DONE is low on $device"
}
puts "PROGRAMMED: $device ([get_property PART $device]) on $target with $bitstream"
close_hw_target
disconnect_hw_server
close_hw_manager
