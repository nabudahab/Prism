`timescale 1ns/1ps
`include "memory_map_pkg.vh"

// Registered backing memory for one tile's cache-fabric channels
// (source/contracts/interfaces/cache_fabric_if.vh) in the gate-level benches.
// Every output is a flop; benches apply them through gate_level_delay.
// +IMAGE (required) loads one 32-bit word per line at RAM_BASE; dump(path)
// writes the same format. MIRROR repeats the WORDS-word bank from RAM_BASE.
// +LATENCY (default 2) sets the response delay.
module gate_level_memory #(
    parameter int WORDS = `PRISM_RAM_BYTES / 4,
    parameter bit MIRROR = 0
) (
    input logic clk,
    input logic n_rst,
    input logic instruction_read,
    input logic [31:0] instruction_address,
    output logic instruction_wait,
    output logic instruction_error,
    output logic [63:0] instruction_data,
    input logic data_read,
    input logic data_write,
    input logic [31:0] data_address,
    input logic [63:0] data_write_data,
    input logic [7:0] data_mask,
    output logic data_wait,
    output logic data_error,
    output logic [63:0] data_read_data
);
    typedef struct packed {
        logic read;
        logic write;
        logic [31:0] address;
        logic [63:0] write_data;
        logic [7:0] mask;
    } request_t;

    logic [31:0] memory [0:WORDS-1];
    int latency = 2;
    string image_path;
    request_t instruction_request;
    request_t data_request;
    logic instruction_pending;
    logic data_pending;
    int instruction_age;
    int data_age;

    initial begin
        if (!$value$plusargs("IMAGE=%s", image_path)) begin
            $fatal(1, "Supply +IMAGE");
        end
        void'($value$plusargs("LATENCY=%d", latency));
        if (latency < 1) begin
            $fatal(1, "+LATENCY must be at least 1");
        end
        for (int i = 0; i < WORDS; i++) begin
            memory[i] = '0;
        end
        $readmemh(image_path, memory);
    end

    function automatic int beat_word(input logic [31:0] address);
        logic [31:0] offset;
        offset = address - memory_map_pkg::RAM_BASE;
        if (address[2:0] != 0 || (!MIRROR && offset >= WORDS * 4)) begin
            $fatal(1, "Invalid beat address %08x", address);
        end
        return (offset >> 2) % WORDS;
    endfunction

    function automatic logic [63:0] read_beat(input logic [31:0] address);
        int word;
        word = beat_word(address);
        return {memory[word + 1], memory[word]};
    endfunction

    task automatic write_beat(input request_t request);
        logic [63:0] beat;
        int word;
        word = beat_word(request.address);
        beat = read_beat(request.address);
        for (int lane = 0; lane < 8; lane++) begin
            if (request.mask[lane]) begin
                beat[8*lane +: 8] = request.write_data[8*lane +: 8];
            end
        end
        memory[word] = beat[31:0];
        memory[word + 1] = beat[63:32];
    endtask

    task automatic dump(input string path);
        $writememh(path, memory);
    endtask

    request_t instruction_now;
    request_t data_now;
    assign instruction_now = '{read: instruction_read, write: 1'b0, address: instruction_address,
                               write_data: '0, mask: '0};
    assign data_now = '{read: data_read, write: data_write, address: data_address,
                        write_data: data_write_data, mask: data_mask};

    // Each channel captures an active request on a rising edge and drives
    // wait=0 with its response once LATENCY edges have seen the same request;
    // the next edge completes it, and wait returns to 1. Error outputs stay 0.
    always @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            instruction_wait <= 1'b1;
            instruction_error <= 1'b0;
            instruction_data <= '0;
            instruction_pending <= 1'b0;
            instruction_age = 0;
            data_wait <= 1'b1;
            data_error <= 1'b0;
            data_read_data <= '0;
            data_pending <= 1'b0;
            data_age = 0;
        end
        else begin
            // Data first, so a fetch response registered on the same edge
            // observes the completed write.
            if (!data_wait) begin
                // The requester holds a request stable through its completion edge.
                if (data_now !== data_request) begin
                    $fatal(1, "Data request changed while its response was presented");
                end
                if (data_request.write) begin
                    write_beat(data_request);
                end
                data_wait <= 1'b1;
                data_pending <= 1'b0;
                data_read_data <= '0;
            end
            else if (data_now.read || data_now.write) begin
                if (data_now.read && data_now.write) begin
                    $fatal(1, "Data read and write asserted together");
                end
                // A request that changes before its response appears is recaptured.
                if (!data_pending || data_now !== data_request) begin
                    data_request <= data_now;
                    data_age = 1;
                end
                else begin
                    data_age = data_age + 1;
                end
                data_pending <= 1'b1;
                if (data_age >= latency) begin
                    data_wait <= 1'b0;
                    data_read_data <= data_now.read ? read_beat(data_now.address) : '0;
                end
            end
            else begin
                data_pending <= 1'b0;
            end
            if (!instruction_wait) begin
                if (instruction_now !== instruction_request) begin
                    $fatal(1, "Instruction request changed while its response was presented");
                end
                instruction_wait <= 1'b1;
                instruction_pending <= 1'b0;
                instruction_data <= '0;
            end
            else if (instruction_now.read) begin
                if (!instruction_pending || instruction_now !== instruction_request) begin
                    instruction_request <= instruction_now;
                    instruction_age = 1;
                end
                else begin
                    instruction_age = instruction_age + 1;
                end
                instruction_pending <= 1'b1;
                if (instruction_age >= latency) begin
                    instruction_wait <= 1'b0;
                    instruction_data <= read_beat(instruction_now.address);
                end
            end
            else begin
                instruction_pending <= 1'b0;
            end
        end
    end
endmodule
