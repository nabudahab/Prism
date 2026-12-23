# Clock-domain crossing and reset-synchronizer SDC exceptions for Quartus SoC builds.
# Mirrors scripts/vivado/{mmio_cdc,interrupt_cdc,soc_reset}.tcl.
# Expects prism_cdc_bound (ns) and prism_mmio_crossing, which is 0 for a system
# whose SoCs run their peripherals on the CPU clock and so have no mmio_cdc.

proc prism_false_path_pair {src_pat dst_pat required} {
    set src [get_registers -nowarn $src_pat]
    set dst [get_registers -nowarn $dst_pat]
    set src_n [get_collection_size $src]
    set dst_n [get_collection_size $dst]
    if {$src_n > 0 && $dst_n > 0} {
        set_false_path -from $src -to $dst
        post_message -type info "PRISM_CDC: false_path $src_pat ($src_n) -> $dst_pat ($dst_n)"
    } elseif {$required} {
        post_message -type critical_warning "PRISM_CDC: empty match for false_path $src_pat -> $dst_pat"
    }
}

proc prism_bundle_delay {bound src_pat dst_pat required} {
    set src [get_registers -nowarn $src_pat]
    set dst [get_registers -nowarn $dst_pat]
    set src_n [get_collection_size $src]
    set dst_n [get_collection_size $dst]
    if {$src_n > 0 && $dst_n > 0} {
        set_max_delay $bound -from $src -to $dst
        set_false_path -hold -from $src -to $dst
        post_message -type info "PRISM_CDC: max_delay ${bound}ns $src_pat ($src_n) -> $dst_pat ($dst_n)"
    } elseif {$required} {
        post_message -type critical_warning "PRISM_CDC: empty match for bundle $src_pat -> $dst_pat"
    }
}

proc prism_false_path_pins {pin_pat required} {
    set pins [get_pins -compatibility_mode -nowarn $pin_pat]
    set count [get_collection_size $pins]
    if {$count > 0} {
        set_false_path -to $pins
        post_message -type info "PRISM_CDC: false_path pins $pin_pat ($count)"
    } elseif {$required} {
        post_message -type critical_warning "PRISM_CDC: empty match for pins $pin_pat"
    } else {
        post_message -type info "PRISM_CDC: 0 pins matched optional $pin_pat"
    }
}

# MMIO CDC handshake toggles and bundled payloads.
prism_false_path_pair {*mmio_cdc*|request_toggle} {*mmio_cdc*|request_meta} $prism_mmio_crossing
prism_false_path_pair {*mmio_cdc*|acknowledge_toggle} {*mmio_cdc*|acknowledge_meta} $prism_mmio_crossing
prism_bundle_delay $prism_cdc_bound {*mmio_cdc*|request_payload*} {*mmio_cdc*|destination_request*} $prism_mmio_crossing
prism_bundle_delay $prism_cdc_bound {*mmio_cdc*|response_payload*} {*mmio_cdc*|source_response*} $prism_mmio_crossing

# First-stage IRQ synchronizer data pins; reset recovery and stage-to-stage paths stay timed.
prism_false_path_pins {*interrupt_crossing*timer_sync[0]|d} 0
prism_false_path_pins {*interrupt_crossing*external_sync[0]|d} 0
prism_false_path_pins {*interrupt_crossing*software_meta*|d} 0
prism_false_path_pins {*hart_links[*]*soft_irq_sync[0]|d} 0
prism_false_path_pins {*hart_links[*]*timer_irq_sync[0]|d} 0
prism_false_path_pins {*hart_links[*]*external_irq_sync[0]|d} 0
prism_false_path_pins {*hart_links[*]*halt_sync[0]|d} 0

# Local reset-synchronizer asynchronous clear pins and reset witness first-stage data pins.
prism_false_path_pins {*release_sync[*]|clrn} 1
prism_false_path_pins {*_reset|observed|clrn} 0
prism_false_path_pins {*_reset|released|clrn} 0
prism_false_path_pins {*observed_meta*|d} 0
prism_false_path_pins {*released_meta*|d} 0
prism_false_path_pins {*_reset|observed|d} 0
prism_false_path_pins {*watchdog_application_restart*sync[0]|d} 0
