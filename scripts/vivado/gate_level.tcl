# Gate-level simulation support for scripts/gate_level.py.
#
# vivado -mode batch -source gate_level.tcl -tclargs constrain INPUT_DCP OUTPUT_DCP PROFILE PERIPHERAL_PORTS
#   Re-times the boundary of a synthesized simulation wrapper so place/route
#   matches how the gate-level bench drives and samples it, then writes
#   OUTPUT_DCP and OUTPUT_DCP's directory/gate_level_boundary.xdc.
#   PROFILE is registered or same_cycle; PERIPHERAL_PORTS is a Tcl list of
#   ports in the peripheral_clk domain.
#
# vivado -mode batch -source gate_level.tcl -tclargs netlist DCP OUTPUT_DIR TOP MODE
#   Writes OUTPUT_DIR/netlist.v with top module TOP. MODE "timing" writes a
#   timesim netlist and OUTPUT_DIR/netlist.sdf (slow corner) and embeds an
#   $sdf_annotate of that file; MODE "functional" writes a funcsim netlist.
#   Every module below TOP gets the name prefix netlist_.
#
# Errors exit with status 1 and the Tcl error trace on stderr.

# A bus's port name without the bit index that Vivado gives each of its port objects.
proc port_base {port} {
    return [regsub {\[[0-9]+\]$} [get_property NAME $port] {}]
}

proc gate_level_constrain {input output profile peripheral_ports} {
    if {$profile ni {registered same_cycle}} {
        error "Boundary profile must be registered or same_cycle"
    }
    open_checkpoint $input
    set period [get_property PERIOD [get_clocks system_clk]]
    # Clock and reset ports, and peripheral-domain inputs the bench holds
    # constant, keep their synthesis constraints.
    set held [concat {clk peripheral_clk n_rst peripheral_n_rst} $peripheral_ports]
    set inputs {}
    foreach port [get_ports -filter {DIRECTION == IN}] {
        if {[port_base $port] ni $held} {
            lappend inputs $port
        }
    }
    set outputs {}
    foreach port [get_ports -filter {DIRECTION == OUT}] {
        if {[port_base $port] ni $held} {
            lappend outputs $port
        }
    }
    if {$profile eq "registered"} {
        # Bench responses are flops on the rising edge, applied a quarter
        # period later; outputs are sampled at the next edge.
        set input_max [expr {$period / 4.0}]
        set input_min $input_max
        set output_max 0.0
    } else {
        # Bench RTL answers the outputs combinationally, an eighth of a period
        # after they change: outputs get 3/8 of the period and inputs arrive
        # between 1/8 and 1/2. scripts/gate_level.py does not simulate this
        # boundary with timing; the budget only guides place/route.
        set input_max [expr {$period / 2.0}]
        set input_min [expr {$period / 8.0}]
        set output_max [expr {$period * 5.0 / 8.0}]
    }
    set xdc [file join [file dirname $output] gate_level_boundary.xdc]
    set file [open $xdc w]
    puts $file "# Boundary profile $profile for a $period ns system_clk period."
    if {[llength $inputs]} {
        set names [lmap port $inputs {get_property NAME $port}]
        puts $file "set_input_delay -clock system_clk -max $input_max \[get_ports {$names}\]"
        puts $file "set_input_delay -clock system_clk -min $input_min \[get_ports {$names}\]"
    }
    if {[llength $outputs]} {
        set names [lmap port $outputs {get_property NAME $port}]
        puts $file "set_output_delay -clock system_clk -max $output_max \[get_ports {$names}\]"
        puts $file "set_output_delay -clock system_clk -min 0.0 \[get_ports {$names}\]"
    }
    # Peripheral-domain outputs settle within one peripheral_clk period.
    set peripheral_outputs {}
    foreach port [get_ports -filter {DIRECTION == OUT}] {
        if {[port_base $port] in $peripheral_ports} {
            lappend peripheral_outputs [get_property NAME $port]
        }
    }
    if {[llength $peripheral_outputs]} {
        puts $file "set_output_delay -clock peripheral_clk -max 0.0 \[get_ports {$peripheral_outputs}\]"
        puts $file "set_output_delay -clock peripheral_clk -min 0.0 \[get_ports {$peripheral_outputs}\]"
    }
    close $file
    read_xdc $xdc
    write_checkpoint -force $output
}

proc gate_level_netlist {checkpoint output top mode} {
    if {$mode ni {timing functional}} {
        error "Netlist mode must be timing or functional"
    }
    file mkdir $output
    set netlist [file join $output netlist.v]
    set sdf [file join $output netlist.sdf]
    file delete -force $netlist $sdf
    open_checkpoint $checkpoint
    # A bench can compile RTL modules beside the netlist, and both sides can
    # instantiate a module of the same name.
    rename_ref -prefix_all netlist_
    if {$mode eq "timing"} {
        write_sdf -mode timesim -process_corner slow -force $sdf
        write_verilog -mode timesim -sdf_anno true -sdf_file $sdf -rename_top $top -force $netlist
    } else {
        write_verilog -mode funcsim -rename_top $top -force $netlist
    }
}

proc gate_level_main {arguments} {
    set command [lindex $arguments 0]
    set values [lrange $arguments 1 end]
    if {$command eq "constrain" && [llength $values] == 4} {
        lassign $values input output profile peripheral_ports
        gate_level_constrain [file normalize $input] [file normalize $output] $profile $peripheral_ports
    } elseif {$command eq "netlist" && [llength $values] == 4} {
        lassign $values checkpoint output top mode
        gate_level_netlist [file normalize $checkpoint] [file normalize $output] $top $mode
    } else {
        error "Expected: constrain INPUT_DCP OUTPUT_DCP PROFILE PERIPHERAL_PORTS | netlist DCP OUTPUT_DIR TOP MODE"
    }
}

if {[catch {gate_level_main $argv} message options]} {
    puts stderr "Gate-level step failed: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
