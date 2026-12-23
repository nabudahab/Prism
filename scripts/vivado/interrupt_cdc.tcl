# Timing exceptions for the IRQ crossing, sourced after synthesis by
# synthesize.tcl (SoC hierarchy) and generated system builds. With
# ASYNC_PERIPHERALS, system.sv samples each peripheral IRQ
# level with two CPU-clocked ASYNC_REG flops (interrupt_crossing.timer_sync,
# external_sync and software_meta/software_sync). Only the first flop's data
# input is an asynchronous capture, so only that pin is false-pathed; its
# reset recovery/removal, the first-to-second stage path, all CPU consumers
# and every other path between
# the CPU and peripheral clocks stay timed. IRQ sources must hold the level
# until the CPU samples it; no pulse stretching happens here.
# Each tile on its own clock (cpu.sv hart_links[h].crossing) samples its IRQ
# levels with soft_irq_sync, timer_irq_sync and external_irq_sync on that
# tile clock, and clk samples the tile's halted && flushed with halt_sync.
# Their first stages take the same exception. The generated peripheral bank
# samples the IRQ level of each device on its own clock with
# <device>_link.irq_sync on the bank clock, and a DMA controller on its own
# clock samples its request levels with <device>_link.request_meta/request_sync.
proc constrain_interrupt_cdc {} {
    set samplers [dict create]
    foreach cell [get_cells -quiet -hier -filter {ASYNC_REG == TRUE}] {
        dict set samplers [get_property NAME $cell] $cell
    }
    set constrained {}
    dict for {name cell} $samplers {
        if {[regexp {(^|/)interrupt_crossing\.(timer|external)_sync_reg\[0\]$} $name]} {
            regsub {\[0\]$} $name {[1]} second_name
        } elseif {[regexp {(^|/)interrupt_crossing\.software_meta_reg(\[[0-9]+\])?$} $name]} {
            regsub {software_meta_reg} $name {software_sync_reg} second_name
        } elseif {[regexp {(^|/)hart_links\[[0-9]+\]\.crossing\.(soft_irq|timer_irq|external_irq|halt)_sync_reg\[0\]$} $name]} {
            regsub {\[0\]$} $name {[1]} second_name
        } elseif {[regexp {(^|/)[A-Za-z_][A-Za-z0-9_$]*_link\.irq_sync_reg\[0\]$} $name]} {
            regsub {\[0\]$} $name {[1]} second_name
        } elseif {[regexp {(^|/)[A-Za-z_][A-Za-z0-9_$]*_link\.request_meta_reg\[[0-9]+\]$} $name]} {
            regsub {request_meta_reg} $name {request_sync_reg} second_name
        } else {
            continue
        }
        if {![dict exists $samplers $second_name]} {
            error "Missing second IRQ synchronizer stage: $second_name"
        }
        set pins [get_pins -quiet -of_objects $cell -filter {REF_PIN_NAME == D}]
        if {[llength $pins] != 1} {error "Expected one first-stage IRQ data pin: $name"}
        set_false_path -to $pins
        lappend constrained {*}$pins
    }
    puts "IRQ_CDC: constrained [llength $constrained] first-stage IRQ data pins"
    return $constrained
}
