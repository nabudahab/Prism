# Check the assigned package pins, I/O standards and input clock.
# Generated system builds call assert_board_constraints after reading the
# platform XDC. The checkpoint audit calls it after reopening that checkpoint.
proc assert_board_constraints {clock_port} {
    foreach port [get_ports] {
        if {[get_property PACKAGE_PIN $port] eq "" || [get_property IOSTANDARD $port] eq "DEFAULT"} {
            error "Unconstrained physical port: $port"
        }
    }
    set primary [get_clocks -quiet -of_objects [get_ports $clock_port]]
    if {[llength $primary] != 1} {error "Expected primary clock on $clock_port"}
    puts "PHYSICAL_IO: constrained [llength [get_ports]] ports; primary clock $primary"
}
