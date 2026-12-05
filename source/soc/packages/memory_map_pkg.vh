`ifndef MEMORY_MAP_PKG_VH
`define MEMORY_MAP_PKG_VH
`include "memory_layout.vh"

// Address-map constants for RTL. The `PRISM_* values come from memory_layout.vh,
// which scripts/build/memory.py generates from the selected SoC's memory map.
// decode_target classifies an address by region only. address_decode checks
// installed RAM/ROM capacity; mmio_decode_bus selects installed peripheral
// ranges, and unmatched addresses use the enabled external port or complete
// with error.
package memory_map_pkg;
    localparam logic [31:0] RAM_BASE = `PRISM_RAM_BASE;
    localparam logic [31:0] RAM_LAST = `PRISM_RAM_LAST;
    localparam logic [31:0] BOOT_ROM_BASE = `PRISM_BOOT_ROM_BASE;
    localparam logic [31:0] BOOT_ROM_LAST = `PRISM_BOOT_ROM_LAST;
    localparam logic [31:0] MMIO_BASE = `PRISM_MMIO_BASE;
    localparam logic [31:0] MMIO_LAST = `PRISM_MMIO_LAST;
    localparam logic [31:0] SYSCTRL_BASE = `PRISM_SYSCTRL_BASE;
    localparam logic [31:0] TIMER_BASE = `PRISM_TIMER_BASE;
    localparam logic [31:0] IRQ_BASE = `PRISM_IRQ_BASE;
    localparam logic [31:0] GPIO_A_BASE = `PRISM_GPIO_A_BASE;
    localparam logic [31:0] UART_BASE = `PRISM_UART_BASE;
    localparam logic [31:0] SPI_BASE = `PRISM_SPI_BASE;
    localparam logic [31:0] I2C_BASE = `PRISM_I2C_BASE;
    localparam logic [31:0] PERIPHERAL_STRIDE = `PRISM_PERIPHERAL_STRIDE; // 4 KiB controller slot

    // Region classes returned by decode_target. TARGET_RESERVED covers every
    // address outside the listed regions. MMIO routing uses address ranges
    // (address_decode.mmio, then mmio_decode_bus), not these classes.
    typedef enum logic [3:0] {
        TARGET_RESERVED, TARGET_RAM, TARGET_BOOT_ROM, TARGET_SYSCTRL,
        TARGET_TIMER, TARGET_IRQ, TARGET_GPIO, TARGET_UART, TARGET_SPI, TARGET_I2C
    } memory_target_t;

    // Cacheable addresses are exactly the RAM window [RAM_BASE, RAM_LAST];
    // installed RAM may be smaller. RAM has no uncached alias.
    function automatic logic is_cacheable(input logic [31:0] address);
        return address - RAM_BASE <= RAM_LAST - RAM_BASE;
    endfunction

    // Reservable addresses are exactly installed RAM, the first PRISM_RAM_BYTES
    // of the RAM window. LR, SC and AMOs elsewhere raise an access fault.
    function automatic logic is_reservable(input logic [31:0] address);
        return address - RAM_BASE < `PRISM_RAM_BYTES;
    endfunction

    function automatic memory_target_t decode_target(input logic [31:0] address);
        if (is_cacheable(address)) begin
            return TARGET_RAM;
        end

        if (address - BOOT_ROM_BASE <= BOOT_ROM_LAST - BOOT_ROM_BASE) begin
            return TARGET_BOOT_ROM;
        end

        if (address - GPIO_A_BASE < `PRISM_GPIO_A_BYTES) begin
            return TARGET_GPIO;
        end

`ifdef PRISM_GPIO_B_BASE
        if (address - `PRISM_GPIO_B_BASE < `PRISM_GPIO_B_BYTES) begin
            return TARGET_GPIO;
        end
`endif

        case (address[31:12])
            SYSCTRL_BASE[31:12]: begin
                return TARGET_SYSCTRL;
            end

            TIMER_BASE[31:12]: begin
                return TARGET_TIMER;
            end

            IRQ_BASE[31:12]: begin
                return TARGET_IRQ;
            end

            UART_BASE[31:12]: begin
                return TARGET_UART;
            end

            SPI_BASE[31:12]: begin
                return TARGET_SPI;
            end

            I2C_BASE[31:12]: begin
                return TARGET_I2C;
            end

            default: begin
                return TARGET_RESERVED;
            end
        endcase
    endfunction
endpackage
`endif
