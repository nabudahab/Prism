`timescale 1ns/1ps
`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"

// address_decode alone; the bench applies addresses and samples 1 ns later.
// Expected values come from memory_map_pkg and soc_config_pkg, generated from
// the selected SoC's memory map.
// Checks target, cacheable, mmio, ram_selected and rom_selected at each region
// edge, both GPIO reservations, UART/SPI/I2C and their next fifteen 4-KiB
// slots, and at each byte within 16 of installed RAM and ROM capacity. The
// reserved window, not the installed size, selects the RAM or ROM target, so an
// installed size may equal its reservation.
// CASE="" runs the map and capacity checks.
// Run: make sim configs/base.toml BENCH=address_decode_tb.sv
module address_decode_tb #(parameter string CASE = "");
    import memory_map_pkg::*;
    import soc_config_pkg::*;
    logic [31:0] address;
    memory_target_t target;
    logic cacheable;
    logic mmio;
    logic ram_selected;
    logic rom_selected;
    address_decode DUT(.*);

    function automatic logic contains_slot(input logic [31:0] a,
        input logic [31:0] base);
        return a >= base && a - base < PERIPHERAL_STRIDE;
    endfunction

    function automatic bit contains_storage(input logic [31:0] a,
        input logic [31:0] base, input int unsigned bytes);
        return a >= base && a - base < bytes;
    endfunction

    // Full-byte range comparisons provide an oracle for the RTL's slot decode.
    function automatic memory_target_t peripheral_expected(input logic [31:0] a);
        if (contains_slot(a, SYSCTRL_BASE)) begin
            return TARGET_SYSCTRL;
        end

        if (contains_slot(a, TIMER_BASE)) begin
            return TARGET_TIMER;
        end

        if (contains_slot(a, IRQ_BASE)) begin
            return TARGET_IRQ;
        end

        if (contains_slot(a, GPIO_A_BASE)) begin
            return TARGET_GPIO;
        end

`ifdef PRISM_GPIO_B_BASE
        if (contains_slot(a, `PRISM_GPIO_B_BASE)) begin
            return TARGET_GPIO;
        end
`endif

        if (contains_slot(a, UART_BASE)) begin
            return TARGET_UART;
        end

        if (contains_slot(a, SPI_BASE)) begin
            return TARGET_SPI;
        end

        if (contains_slot(a, I2C_BASE)) begin
            return TARGET_I2C;
        end

        return TARGET_RESERVED;
    endfunction

    // An address below a base wraps to an offset beyond the window.
    function automatic memory_target_t expected_target(input logic [31:0] a);
        if (a - RAM_BASE <= RAM_LAST - RAM_BASE) begin
            return TARGET_RAM;
        end

        if (a - BOOT_ROM_BASE <= BOOT_ROM_LAST - BOOT_ROM_BASE) begin
            return TARGET_BOOT_ROM;
        end

        return peripheral_expected(a);
    endfunction

    task automatic check(input logic [31:0] a,
        input memory_target_t expected_target);
        address = a;
        #1;
        assert (target == expected_target)
            else $fatal(1, "Target at %08x", a);
        assert (cacheable == (a >= RAM_BASE && a <= RAM_LAST))
            else $fatal(1, "Cache policy at %08x", a);
        assert (ram_selected == contains_storage(a, RAM_BASE, RAM_BYTES))
        else begin
            $fatal(1, "RAM alias at %08x", a);
        end
        assert (rom_selected == contains_storage(a, BOOT_ROM_BASE, BOOT_ROM_BYTES))
        else begin
            $fatal(1, "ROM alias at %08x", a);
        end
        assert (mmio == (a >= MMIO_BASE && a <= MMIO_LAST))
            else $fatal(1, "MMIO policy at %08x", a);
    endtask

    initial begin
        assert (CASE == "")
        else begin
            $fatal(1, "Unknown address_decode CASE %s", CASE);
        end
        check(RAM_BASE, TARGET_RAM);
        check(RAM_BASE + RAM_BYTES - 1, TARGET_RAM);
        check(RAM_BASE + RAM_BYTES, expected_target(RAM_BASE + RAM_BYTES));
        check(RAM_LAST, TARGET_RAM);
        check(RAM_BASE - 1, TARGET_RESERVED);
        check(RAM_LAST + 1, TARGET_RESERVED);
        check(BOOT_ROM_BASE, TARGET_BOOT_ROM);
        check(BOOT_ROM_BASE + BOOT_ROM_BYTES - 1, TARGET_BOOT_ROM);
        check(BOOT_ROM_BASE + BOOT_ROM_BYTES, expected_target(BOOT_ROM_BASE + BOOT_ROM_BYTES));
        check(BOOT_ROM_LAST, TARGET_BOOT_ROM);
        check(BOOT_ROM_LAST + 1, TARGET_RESERVED);
        check(MMIO_BASE - 1, TARGET_RESERVED);
        check(SYSCTRL_BASE, TARGET_SYSCTRL);
        check(SYSCTRL_BASE + PERIPHERAL_STRIDE - 1, TARGET_SYSCTRL);
        check(TIMER_BASE, TARGET_TIMER);
        check(TIMER_BASE + PERIPHERAL_STRIDE - 1, TARGET_TIMER);
        check(IRQ_BASE, TARGET_IRQ);
        check(IRQ_BASE + PERIPHERAL_STRIDE - 1, TARGET_IRQ);
        check(IRQ_BASE + PERIPHERAL_STRIDE, TARGET_RESERVED);
        check(GPIO_A_BASE - 1, TARGET_RESERVED);
        check(GPIO_A_BASE, TARGET_GPIO);
        check(GPIO_A_BASE + `PRISM_GPIO_A_BYTES - 1, TARGET_GPIO);
`ifdef PRISM_GPIO_B_BASE
        check(`PRISM_GPIO_B_BASE, TARGET_GPIO);
        check(`PRISM_GPIO_B_BASE + `PRISM_GPIO_B_BYTES - 1, TARGET_GPIO);
        check(`PRISM_GPIO_B_BASE + `PRISM_GPIO_B_BYTES, TARGET_RESERVED);
`endif
        for (int slot = 0; slot < 16; slot++) begin
            check(UART_BASE + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(UART_BASE + 32'(slot)*PERIPHERAL_STRIDE));
            check(UART_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(UART_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE));
            check(SPI_BASE + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(SPI_BASE + 32'(slot)*PERIPHERAL_STRIDE));
            check(SPI_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(SPI_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE));
            check(I2C_BASE + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(I2C_BASE + 32'(slot)*PERIPHERAL_STRIDE));
            check(I2C_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE,
                peripheral_expected(I2C_BASE + PERIPHERAL_STRIDE - 1 + 32'(slot)*PERIPHERAL_STRIDE));
        end
        check(I2C_BASE + 16*PERIPHERAL_STRIDE,
            peripheral_expected(I2C_BASE + 16*PERIPHERAL_STRIDE));
        check(MMIO_LAST, TARGET_RESERVED);
        check(MMIO_LAST + 1, TARGET_RESERVED);
        check(32'hffff_ffff, TARGET_RESERVED);
        // Sweep both physical-capacity edges, including individual bytes.
        for (int delta = -16; delta <= 16; delta++) begin
            check(RAM_BASE + RAM_BYTES + 32'(delta), expected_target(RAM_BASE + RAM_BYTES + 32'(delta)));
            check(BOOT_ROM_BASE + BOOT_ROM_BYTES + 32'(delta),
                expected_target(BOOT_ROM_BASE + BOOT_ROM_BYTES + 32'(delta)));
        end
        $display("PASS: memory reservations, physical bounds, peripheral slots and cache policy");
        $finish;
    end
endmodule
