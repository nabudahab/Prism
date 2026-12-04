# Constrain each MMIO clock crossing after SoC or system synthesis.
# Exempt the first-stage toggle captures. The handshake holds each request and
# response bundle stable for its datapath-only max delay. Other paths between
# the same clocks remain timed.

# Shortest period, in ns, of the clocks reaching these registers' clock pins.
proc mmio_cdc_period {cells label} {
    set clocks [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $cells -filter {IS_CLOCK}]]
    if {![llength $clocks]} {error "Unclocked bundled-data registers: $label"}
    set periods {}
    foreach clock $clocks {
        lappend periods [get_property PERIOD $clock]
    }
    return [tcl::mathfunc::min {*}$periods]
}

proc constrain_mmio_cdc {} {
    set bridges [get_cells -quiet -hier -filter {ORIG_REF_NAME =~ *mmio_cdc || REF_NAME =~ *mmio_cdc}]
    foreach bridge $bridges {
        set path [get_property NAME $bridge]
        foreach {source receiver} {request_toggle request_meta acknowledge_toggle acknowledge_meta} {
            set launch [get_cells -hier -filter "NAME == ${path}/${source}_reg"]
            set capture [get_cells -hier -filter "NAME == ${path}/${receiver}_reg"]
            if {[llength $launch] != 1 || [llength $capture] != 1} {error "Missing handshake synchronizer: $path/$receiver"}
            set_false_path -from $launch -to $capture
        }
        foreach {source receiver} {request_payload destination_request response_payload source_response} {
            # Optimization can name a LUT after the register it feeds
            # (<name>_reg[3]_i_1); only flip-flops are valid path endpoints.
            set launch [get_cells -hier -filter "NAME =~ ${path}/${source}_reg* && IS_SEQUENTIAL"]
            set capture [get_cells -hier -filter "NAME =~ ${path}/${receiver}_reg* && IS_SEQUENTIAL"]
            if {![llength $launch] || ![llength $capture]} {error "Missing bundled-data registers: $path/$source"}
            # The receiver captures the payload at least two of its own clock
            # edges after the toggle, so a bound no longer than either clock
            # period leaves margin past one receiver period.
            set bound [expr {min([mmio_cdc_period $launch $path/$source], [mmio_cdc_period $capture $path/$receiver])}]
            set_max_delay [format %.3f $bound] -datapath_only -from $launch -to $capture
            set_false_path -hold -from $launch -to $capture
            puts [format "MMIO_CDC: %s -> %s max delay %.3f ns" $path/$source $receiver $bound]
        }
    }
    puts "MMIO_CDC: constrained [llength $bridges] bridge(s)"
}
