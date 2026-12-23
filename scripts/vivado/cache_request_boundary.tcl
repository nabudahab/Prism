# Post-synthesis audit that memory timing paths between the hart side (*/CPU/*)
# and the system/RAM side pass through a cache register. Outbound paths may
# leave only from each cache's registered request bank (memory_request_r_reg*, at
# any depth in the cache);
# inbound paths may end only in cache array/control registers or in the listed
# response-capture registers. The audit reads timing paths and creates no
# timing exceptions. Sourced by synthesize.tcl (SoC hierarchy, when the tile
# manifest enables cache_boundary) and by check_cache_request_boundary.tcl.
#   output                      report directory: summary.txt, dcache/, icache/
#   tile_count                  tiles in the netlist; bank sizes scale by it
#   stateless                   1 requires */controller/* and */CPU/fabric/* to have no registers
#   data_request_bits           D-cache request-bank bits per tile; 0 accepts 95, 103 or 106
#   response_capture_registers  cell-name patterns; each must match tile_count cells
# The data_cache/instruction_cache hierarchy names are fixed. Raises a Tcl error
# on an empty selection or an incomplete request bank. A failing path category
# raises "Structural audit failed: " followed by each category and its report.
# Each path check stops at the first path, so summary.txt reports none or found.
proc path_presence {paths} {
    return [expr {[llength $paths] ? "found" : "none"}]
}

proc check_cache_request_boundary {output {tile_count 1} {stateless 1} {data_request_bits 0} {response_capture_registers {}}} {
    file mkdir $output
    # A tile clock crossing puts its own registers between each cache and the
    # fabric, so the request banks are no longer the outbound boundary.
    if {[llength [get_cells -quiet -hier -filter {ORIG_REF_NAME =~ *tile_fabric_cdc || REF_NAME =~ *tile_fabric_cdc}]]} {
        error "Cache request boundary audit applies to tiles on the fabric clock; this netlist has tile clock crossings"
    }
    # Select by hierarchy, not clock: CPU and RAM share system_clk. The scalar
    # CPU/fabric owns memory arbitration state and belongs to the memory side.
    set fabric_cells [get_cells -quiet -hier -filter {IS_SEQUENTIAL == 1 && NAME =~ */CPU/fabric/*}]
    set system_cells [concat [get_cells -hier -filter {IS_SEQUENTIAL == 1 && NAME !~ */CPU/*}] $fabric_cells]
    set system_inputs [get_pins -of_objects $system_cells -filter {DIRECTION == IN && IS_CLOCK == 0}]
    # IRQ synchronizers and reset-release chains are control sources. Their
    # paths stay timed; memory responses enter through cache registers.
    set memory_sources {}
    set irq_sources {}
    set reset_sources {}
    foreach cell $system_cells {
        set name [get_property NAME $cell]
        if {[regexp {(^|/)interrupt_crossing\.((timer|external)_sync_reg\[[01]\]|software_(meta|sync)_reg(\[[0-9]+\])?)$} $name] &&
            [string is true -strict [get_property ASYNC_REG $cell]]} {
            lappend irq_sources $cell
        } elseif {[regexp {(^|/)[^/]*_reset/release_sync_reg\[[0-2]\]$} $name] &&
                  [string is true -strict [get_property ASYNC_REG $cell]] &&
                  [string is true -strict [get_property DONT_TOUCH $cell]]} {
            lappend reset_sources $cell
        } else {
            lappend memory_sources $cell
        }
    }
    set system_q [get_pins -of_objects $memory_sources -filter {DIRECTION == OUT}]
    set reset_q [get_pins -quiet -of_objects $reset_sources -filter {DIRECTION == OUT}]
    set external_memory_sources {}
    foreach cell $memory_sources {
        if {$cell ni $fabric_cells} {lappend external_memory_sources $cell}
    }
    if {[llength $external_memory_sources] == 0 || [llength $system_q] == 0 || [llength $system_inputs] == 0} {
        error "Missing system/RAM endpoints; refusing a vacuous boundary check"
    }
    set controller_registers [concat [get_cells -quiet -hier -filter {IS_SEQUENTIAL == 1 && NAME =~ */controller/*}] $fabric_cells]
    if {$stateless && [llength $controller_registers]} {
        error "Memory controller must be fully combinational: $controller_registers"
    }
    set failures {}
    set all_request_q {}
    set all_cache_inputs {}
    # 30 = I-cache request bank: read + address[31:3].
    foreach {label hierarchy request_bits} [list dcache data_cache $data_request_bits icache instruction_cache 30] {
        set directory [file join $output $label]
        file mkdir $directory
        foreach report {request_boundary.txt outbound_bypass_paths.rpt inbound_bypass_paths.rpt} {
            file delete -force [file join $directory $report]
        }
        set cache_cells [get_cells -hier -filter "IS_SEQUENTIAL == 1 && NAME =~ */$hierarchy/*"]
        set cache_q [get_pins -of_objects $cache_cells -filter {DIRECTION == OUT}]
        set cache_inputs [get_pins -of_objects $cache_cells -filter {DIRECTION == IN && IS_CLOCK == 0}]
        set request_cells [get_cells -quiet -hier -filter "IS_SEQUENTIAL == 1 && NAME =~ */$hierarchy/*memory_request_r_reg*"]
        set request_q [get_pins -quiet -of_objects $request_cells -filter {DIRECTION == OUT && REF_PIN_NAME =~ Q*}]
        if {[llength $cache_q] == 0 || [llength $cache_inputs] == 0} {
            error "Missing $label endpoints; refusing a vacuous boundary check"
        }
        # data_request_bits 0 (the standalone checker) accepts a 95-, 103- or 106-bit
        # D-cache bank; synthesize.tcl passes the manifest's exact width.
        # 103 = read + write + address[31:3] + 64-bit data + 8-bit byte mask.
        # 106 adds the coherent cache's 3-bit qualifier to the data channel.
        if {$label eq "dcache" && $request_bits == 0} {
            set accepted_counts [list [expr {95 * $tile_count}] [expr {103 * $tile_count}] [expr {106 * $tile_count}]]
        } else {set accepted_counts [list [expr {$request_bits * $tile_count}]]}
        if {[llength $request_q] ni $accepted_counts} {
            error "Incomplete $label local request bank: [llength $request_q]"
        }
        # Request-bank Q -> memory controller -> RAM is the intended
        # path; every other cache register must stop at its own request-bank D.
        set internal_q {}
        foreach pin $cache_q {
            if {[lsearch -exact $request_q $pin] < 0} {lappend internal_q $pin}
        }
        # Incoming memory data and completion are captured directly by cache
        # array/control registers, so every cache register input is a valid
        # inbound endpoint for the hart-side check below.
        set all_request_q [concat $all_request_q $request_q]
        set all_cache_inputs [concat $all_cache_inputs $cache_inputs]
        set outbound [get_timing_paths -quiet -from $internal_q -to $system_inputs -max_paths 1]
        set report [open [file join $directory request_boundary.txt] w]
        puts $report "All $label sequential output pins checked (including BRAM): [llength $cache_q]"
        puts $report "All $label non-clock register inputs checked (including CE): [llength $cache_inputs]"
        puts $report "System/RAM register output pins checked (including BRAM): [llength $system_q]"
        puts $report "Memory-controller registers: [llength $controller_registers]"
        puts $report "Local $label request-bank Q pins: [llength $request_q]"
        puts $report "Cache internal -> system/RAM bypass paths: [path_presence $outbound]"
        close $report
        if {[llength $outbound]} {
            lappend failures "$label registers outside the request bank reach system/RAM inputs ($label/outbound_bypass_paths.rpt)"
            report_timing -from $internal_q -to $system_inputs -max_paths 10 \
                -path_type full_clock_expanded -file [file join $directory outbound_bypass_paths.rpt]
        }
        report_timing -from $request_q -to $system_inputs -max_paths 10 \
            -path_type full_clock_expanded -file [file join $directory request_bank_to_ram.rpt]
        report_timing -from $system_q -to $cache_inputs -max_paths 10 \
            -path_type full_clock_expanded -file [file join $directory ram_to_cache_registers.rpt]
    }
    # Check hart registers outside the caches too: a fetch/store signal wired
    # through a cache port to RAM must fail even though its launch register is
    # outside the cache hierarchy.
    set cpu_cells [get_cells -hier -filter {IS_SEQUENTIAL == 1 && NAME =~ */CPU/* && NAME !~ */controller/* && NAME !~ */CPU/fabric/*}]
    set cpu_q [get_pins -of_objects $cpu_cells -filter {DIRECTION == OUT}]
    set cpu_inputs [get_pins -of_objects $cpu_cells -filter {DIRECTION == IN && IS_CLOCK == 0}]
    # Reset recovery/removal belongs to reset distribution. A reset-release Q
    # reaching a data, enable or synchronous set/reset pin is a data-path defect.
    set cpu_data_inputs [get_pins -of_objects $cpu_cells -filter {DIRECTION == IN && IS_CLOCK == 0 && REF_PIN_NAME != CLR && REF_PIN_NAME != PRE}]
    set reset_data {}
    if {[llength $reset_q]} {
        set reset_data [get_timing_paths -quiet -from $reset_q -to $cpu_data_inputs -max_paths 1]
    }
    # Explicitly registered adapter response captures are valid inbound endpoints.
    foreach pattern $response_capture_registers {
        set cells [get_cells -quiet -hier -filter "IS_SEQUENTIAL == 1 && NAME =~ $pattern"]
        if {[llength $cells] != $tile_count} {error "Missing or ambiguous response capture: $pattern"}
        set all_cache_inputs [concat $all_cache_inputs [get_pins -of_objects $cells -filter {DIRECTION == IN && IS_CLOCK == 0}]]
    }
    set internal_cpu_q {}
    set internal_cpu_inputs {}
    foreach pin $cpu_q {
        if {[lsearch -exact $all_request_q $pin] < 0} {lappend internal_cpu_q $pin}
    }
    foreach pin $cpu_inputs {
        if {[lsearch -exact $all_cache_inputs $pin] < 0} {lappend internal_cpu_inputs $pin}
    }
    set outbound [get_timing_paths -quiet -from $internal_cpu_q -to $system_inputs -max_paths 1]
    set inbound [get_timing_paths -quiet -from $system_q -to $internal_cpu_inputs -max_paths 1]
    set report [open [file join $output summary.txt] w]
    puts $report "Memory-controller registers: [llength $controller_registers]"
    puts $report "IRQ sideband synchronizer registers: [llength $irq_sources]"
    puts $report "Local reset-release registers: [llength $reset_sources]"
    puts $report "System/RAM source pins checked: [llength $system_q]"
    puts $report "CPU Q pins checked outside request banks: [llength $internal_cpu_q]"
    puts $report "CPU non-clock inputs checked outside cache capture registers: [llength $internal_cpu_inputs]"
    puts $report "CPU -> system/RAM bypass paths: [path_presence $outbound]"
    puts $report "System/RAM -> core bypass paths: [path_presence $inbound]"
    puts $report "Reset-release -> CPU data paths: [path_presence $reset_data]"
    close $report
    if {[llength $outbound]} {
        lappend failures "CPU registers outside the request banks reach system/RAM inputs (hart_outbound_bypass_paths.rpt)"
        report_timing -from $internal_cpu_q -to $system_inputs -max_paths 10 \
            -path_type full_clock_expanded -file [file join $output hart_outbound_bypass_paths.rpt]
    }
    if {[llength $inbound]} {
        lappend failures "system/RAM registers reach CPU inputs outside cache capture registers (hart_inbound_bypass_paths.rpt)"
        report_timing -from $system_q -to $internal_cpu_inputs -max_paths 10 \
            -path_type full_clock_expanded -file [file join $output hart_inbound_bypass_paths.rpt]
    }
    if {[llength $reset_data]} {
        lappend failures "reset release reaches CPU data, enable or synchronous set/reset inputs (reset_data_paths.rpt)"
        report_timing -from $reset_q -to $cpu_data_inputs -max_paths 10 \
            -path_type full_clock_expanded -file [file join $output reset_data_paths.rpt]
    }
    if {[llength $failures]} {error "Structural audit failed: [join $failures {; }]"}
    puts "PASS: $tile_count tile(s); registered cache requests and direct cache-array capture have zero bypass paths (controller registers: [llength $controller_registers])"
}
