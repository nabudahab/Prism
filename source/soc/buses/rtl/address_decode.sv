`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"

// Combinational address classification. target/cacheable describe reserved
// regions; RAM/ROM selection also checks installed byte capacity.
module address_decode (
    input logic [31:0] address,
    output memory_map_pkg::memory_target_t target,
    output logic cacheable,
    output logic mmio,
    output logic ram_selected,
    output logic rom_selected
);
    import memory_map_pkg::*;
    import soc_config_pkg::*;
    assign target = decode_target(address);
    assign cacheable = is_cacheable(address);

    // MMIO includes holes; the downstream decoder handles missing devices.
    assign mmio = address >= MMIO_BASE && address <= MMIO_LAST;
    assign ram_selected = target == TARGET_RAM && address - RAM_BASE < RAM_BYTES;
    assign rom_selected = target == TARGET_BOOT_ROM && address - BOOT_ROM_BASE < BOOT_ROM_BYTES;
endmodule
