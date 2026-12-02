# Constrain each MMIO clock crossing after SoC or system synthesis.
# Exempt the first-stage toggle captures. The handshake holds each request and
# response bundle stable for its datapath-only max delay. Other paths between
# the same clocks remain timed.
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
            # 8 ns is no longer than either clock period while both clocks run
            # at 125 MHz or less. The Nexys Video grid tops out at 125 MHz
            # (1000-MHz VCO / 8), and SoC synthesis times peripheral_clk at
            # 100 MHz. A faster platform clock or target_clock_mhz needs a
            # smaller bound here.
            # The receiver captures the payload at least two of its own clock
            # edges after the toggle, which leaves margin past one period.
            set_max_delay 8.000 -datapath_only -from $launch -to $capture
            set_false_path -hold -from $launch -to $capture
        }
    }
    puts "MMIO_CDC: constrained [llength $bridges] bridge(s)"
}
