`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "soc_config_pkg.vh"
`include "memory_port_if.vh"

// Synchronous BOOT_ROM_BYTES-byte ROM target (memory_port_if.vh), addressed
// locally in bytes. Reads complete on the third clk edge after presentation;
// malformed commands complete on the second. Read address and enable registers
// use clk without asynchronous reset. Asynchronous active-low n_rst clears
// response state and preserves the initialized image.
module boot_rom #(parameter string INIT_FILE = "") (
    input logic clk,
    input logic n_rst,
    memory_port_if.target ramif
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    import soc_config_pkg::*;

    // The router checks installed capacity before passing a local address.
    localparam int ROM_BEATS = BOOT_ROM_BYTES / 8;
    localparam int BEAT_ADDR_W = ROM_BEATS > 1 ? $clog2(ROM_BEATS) : 1;
    localparam word_t NOP = 32'h0000_0013; // addi x0, x0, 0
    localparam word_t PARK = 32'h0000_006f; // jal x0, 0
    beat_t rom_data;
    typedef enum logic [1:0] {IDLE, READ_WAIT, RESPOND, REJECT} rom_state_t;
    rom_state_t state;
    logic read_pending;
    word_t read_address;
    logic rom_read;
    assign rom_read = ramif.valid && ramif.address[2:0] == 0 &&
        (ramif.operation inside {MEMORY_READ, MEMORY_FETCH});

    // INIT_FILE holds 32-bit words, low word first in each 64-bit beat. NOPs
    // fill the rest of a short image, and an empty image parks in a self-loop at
    // word zero.
    block_rom #(
        .WIDTH(64),
        .WORDS(ROM_BEATS),
        .INIT_FILE(INIT_FILE),
        .INIT_WIDTH(32),
        .FILL({NOP, NOP}),
        .FIRST_WORD({NOP, PARK})
    ) memory (
        .clk(clk),
        .read_enable(read_pending),
        .read_address(BEAT_ADDR_W'(read_address >> 3)),
        .read_data(rom_data)
    );

    // Register the read address and enable, so an upstream asynchronous reset
    // changes them only at a clock edge of the memory.
    always_ff @(posedge clk) begin
        read_pending <= state == IDLE && rom_read;
        read_address <= ramif.address;
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            state <= IDLE;
        end
        else if (state inside {RESPOND, REJECT}) begin
            state <= IDLE;
        end
        else if (state == READ_WAIT) begin
            state <= RESPOND;
        end
        else if (ramif.valid) begin
            state <= rom_read ? READ_WAIT : REJECT;
        end
    end

    assign ramif.read_data = rom_data;
    assign ramif.complete = state inside {RESPOND, REJECT};
    assign ramif.error = state == REJECT;
endmodule
