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
    (* rom_style = "block" *) beat_t memory [0:ROM_BEATS-1];
    beat_t rom_data;
    typedef enum logic [1:0] {IDLE, READ_WAIT, RESPOND, REJECT} rom_state_t;
    rom_state_t state;
    logic read_pending;
    word_t read_address;
    logic rom_read;
    assign rom_read = ramif.valid && ramif.address[2:0] == 0 &&
        (ramif.operation inside {MEMORY_READ, MEMORY_FETCH});

    initial begin : initialize_boot_rom
        // INIT_FILE is read with $readmemh as 32-bit words, low word first in each
        // 64-bit beat. NOP-fill permits short images; an empty image starts in a
        // self-loop at word zero. Initialization runs once, including in synthesis.
        word_t image [0:BOOT_ROM_BYTES/4-1];
        for (int i = 0; i < BOOT_ROM_BYTES/4; i++) begin
            image[i] = 32'h0000_0013; // addi x0, x0, 0 (nop)
        end

        // Fallback entry instruction: park here. INIT_FILE can overwrite word
        // zero along with the rest of its image.
        image[0] = 32'h0000_006f; // jal x0, 0
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, image);
        end

        for (int i = 0; i < ROM_BEATS; i++) begin
            memory[i] = {image[2*i+1], image[2*i]};
        end
    end

    // Register both controls before BRAM so an upstream asynchronous reset
    // changes its read address and enable only at a RAM clock edge.
    always_ff @(posedge clk) begin
        read_pending <= state == IDLE && rom_read;
        read_address <= ramif.address;
        if (read_pending) begin
            rom_data <= memory[read_address >> 3];
        end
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
