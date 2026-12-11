# Constrain each tile clock crossing (tile_fabric_cdc.sv) after system
# synthesis. Exempt the first-stage toggle captures and the asynchronous
# assertion of the tile-reset witness that cpu.sv feeds the fabric half. Each
# handshake holds its payload bundle stable for the datapath-only max delay
# set here. Other paths between the same clocks remain timed.

# Shortest period, in ns, of the clocks reaching these registers' clock pins.
proc tile_cdc_period {cells label} {
    set clocks [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $cells -filter {IS_CLOCK}]]
    if {![llength $clocks]} {error "Unclocked bundled-data registers: $label"}
    set periods {}
    foreach clock $clocks {
        lappend periods [get_property PERIOD $clock]
    }
    return [tcl::mathfunc::min {*}$periods]
}

# Limit launch -> capture (registers or a clock) to capture_period or the
# launch period, whichever is shorter, datapath only. The receiver uses a
# bundle at least two of its own clock edges after the toggle that announces
# it, so the bound leaves margin past one period.
proc tile_cdc_bundle {path launch capture capture_period label} {
    set bound [expr {min([tile_cdc_period $launch $path/$label], $capture_period)}]
    set_max_delay [format %.3f $bound] -datapath_only -from $launch -to $capture
    set_false_path -hold -from $launch -to $capture
    puts [format "TILE_CDC: %s max delay %.3f ns" $path/$label $bound]
}

# Sequential cells under bridge path whose remaining name matches pattern.
# Generate names carry brackets (hart_links[0]), so match names as strings
# instead of building glob filters from the path.
proc tile_cdc_cells {cells path pattern} {
    set result {}
    set prefix "$path/"
    foreach cell $cells {
        set name [get_property NAME $cell]
        if {[string equal -length [string length $prefix] $prefix $name] &&
            [regexp "^${pattern}\$" [string range $name [string length $prefix] end]]} {
            lappend result $cell
        }
    }
    return $result
}

proc constrain_tile_cdc {} {
    set bridges [get_cells -quiet -hier -filter {ORIG_REF_NAME =~ *tile_fabric_cdc || REF_NAME =~ *tile_fabric_cdc}]
    set sequential [get_cells -quiet -hier -filter {IS_SEQUENTIAL}]
    # Synthesis splits a packed register into <name>_reg[bit]... cells.
    set bits {(\[[0-9]+\])*}
    foreach bridge $bridges {
        set path [get_property NAME $bridge]
        foreach {source receiver} {fetch_request_toggle fetch_request_meta fetch_response_toggle fetch_response_meta
                                   data_tx_toggle data_tx_meta data_tx_ack_toggle data_tx_ack_meta
                                   data_rx_toggle data_rx_meta data_rx_ack_toggle data_rx_ack_meta} {
            set launch [tile_cdc_cells $sequential $path ${source}_reg]
            set capture [tile_cdc_cells $sequential $path ${receiver}_reg]
            if {[llength $launch] != 1 || [llength $capture] != 1} {error "Missing handshake synchronizer: $path/$receiver"}
            set_false_path -from $launch -to $capture
        }
        foreach {source receiver} {fetch_request_payload fetch_address fetch_response_payload fetch_response
                                   data_rx_payload rx_head} {
            set launch [tile_cdc_cells $sequential $path "${source}_reg$bits"]
            set capture [tile_cdc_cells $sequential $path "${receiver}_reg$bits"]
            if {![llength $launch] || ![llength $capture]} {error "Missing bundled-data registers: $path/$source"}
            tile_cdc_bundle $path $launch $capture [tile_cdc_period $capture $path/$receiver] "$source -> $receiver"
        }
        # The fabric half decodes the tile's message bundle directly into its
        # request, lock and answer registers: bound every path from the
        # bundle into the fabric clock that samples its toggle.
        set launch [tile_cdc_cells $sequential $path "data_tx_payload_reg$bits"]
        set sampler [tile_cdc_cells $sequential $path data_tx_meta_reg]
        if {![llength $launch] || [llength $sampler] != 1} {error "Missing bundled-data registers: $path/data_tx_payload"}
        set fabric [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $sampler -filter {IS_CLOCK}]]
        if {[llength $fabric] != 1} {error "Expected one fabric clock at $path/data_tx_meta"}
        tile_cdc_bundle $path $launch $fabric [get_property PERIOD $fabric] "data_tx_payload -> fabric half"
    }
    # cpu.sv sets each tile-reset witness asynchronously from the tile reset
    # and clears it on clk; its preset pins have no clk relationship.
    set witnesses {}
    foreach cell $sequential {
        if {[regexp {(^|/)hart_links\[[0-9]+\]\.crossing\.tile_reset_sync_reg\[[01]\]$} [get_property NAME $cell]]} {
            lappend witnesses $cell
        }
    }
    if {[llength $witnesses] != 2 * [llength $bridges]} {
        error "Expected a two-stage tile-reset witness per tile crossing; found [llength $witnesses] stage(s)"
    }
    foreach witness $witnesses {
        set pins [get_pins -quiet -of_objects $witness -filter {REF_PIN_NAME == PRE || REF_PIN_NAME == CLR}]
        if {[llength $pins] != 1} {error "Expected one asynchronous pin on tile-reset witness: [get_property NAME $witness]"}
        set_false_path -to $pins
    }
    puts "TILE_CDC: constrained [llength $bridges] bridge(s)"
}
