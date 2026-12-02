`ifndef ICACHE
`define ICACHE

`include "riscv_pkg.vh"
`include "icache_uarch_pkg.vh"
`include "memory_bus_pkg.vh"
`include "cache_fabric_if.vh"
`include "icache_if.vh"

// Direct-mapped instruction cache with 2**IIDX_W eight-byte lines and one outstanding refill.
// Each hit supplies one 32-bit word. The core assembles instructions that cross a word boundary.
// Requests complete on rising clk edges. Asynchronous active-low n_rst invalidates lines and cancels the refill.
// Invalidation drains an outstanding refill before acknowledging a clean view.
module icache (
    input logic clk,
    input logic n_rst,
    icache_if.cache fetch,
    cache_fabric_if.icache cache_bus
);
    import riscv_pkg::*;
    import icache_uarch_pkg::*;
    import memory_bus_pkg::*;

    if (IIDX_W < 1 || IIDX_W > 28) begin : invalid_geometry
        $error("I-cache IIDX_W must be 1..28");
    end

    typedef struct packed {
        logic [ITAG_W-1:0] tag;
        word_t [1:0] data;
    } line_record_t;
    // Validity masks uninitialized records; keeping reset off their write port
    // permits asynchronous distributed-RAM reads without a fetch-stage delay.
    (* ram_style = "distributed" *) line_record_t records[(1 << IIDX_W)-1:0];
    logic [(1 << IIDX_W)-1:0] line_valid;
    (* DONT_TOUCH = "true" *) icache_request_t memory_request_r;
    icache_state_t state;
    word_t fill_address; // Saved refill address; fetch.address may redirect while this beat waits.
    logic [IIDX_W-1:0] index;
    logic hit;
    logic fault_valid; // A failed refill is retained until another enabled line lookup or invalidation.
    logic [31:3] fault_address; // Aligned 8-byte line associated with the retained fault.
    logic fault_matches; // The current fetch selects the retained failed line.
    assign fault_matches = fault_valid && fault_address == fetch.address[31:3];

    // Hold a failed refill response until its requester can consume it. A
    // redirected fetch at another line must never inherit a stale error.
    assign fetch.access_fault = state == ICACHE_READY && !fetch.invalidate && fetch.read_enable && fault_matches;

    // The request bit also encodes busy state. Read only the current PC's
    // word; a pending refill keeps its saved address across a fetch redirect.
    assign state = icache_state_t'(memory_request_r.read);
    assign index = fetch.address[IBYT_W +: IIDX_W];
    assign hit = line_valid[index] && records[index].tag == fetch.address[31:IBYT_W+IIDX_W];
    assign fetch.hit = state == ICACHE_READY && !fetch.invalidate && fetch.read_enable && hit && !fault_matches;

    // A hit is combinational from the indexed tag/valid bit; address[2]
    // selects one of the line's two words. The datapath consumes this data only
    // with hit; prediction may inspect the unqualified bank output in parallel.
    assign fetch.read_data = fetch.address[2] ? records[index].data[1] : records[index].data[0];
    assign fill_address = {memory_request_r.address, 3'b0};
    assign cache_bus.instruction_read = memory_request_r.read;
    assign cache_bus.instruction_address = fill_address;

    always_ff @(posedge clk) begin : refill_storage
        if (state == ICACHE_FILL && !cache_bus.instruction_wait && !cache_bus.instruction_error) begin
            records[fill_address[IBYT_W +: IIDX_W]] <= '{
                tag: fill_address[31:IBYT_W+IIDX_W], data: cache_bus.instruction_data};
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin : cache_registers
        if (!n_rst) begin
            line_valid <= '0;
            memory_request_r <= '0;
            fault_valid <= 1'b0;
            fault_address <= '0;
            fetch.invalidate_done <= 1'b0;
        end
        else begin
            if (!fetch.invalidate) begin
                fetch.invalidate_done <= 1'b0;
            end
            case (state)
                // Serve a resident hit, invalidate all lines for fence.i, or
                // capture one aligned miss into the stable fabric request bank.
                ICACHE_READY: begin
                    // Leaving the failed request releases its response, even
                    // when the new address hits. A later retry must refill.
                    if (fetch.invalidate) begin
                        // Acknowledge only after clearing all valid/fault state;
                        // keep acknowledgement high until invalidate is released.
                        line_valid <= '0;
                        fault_valid <= 1'b0;
                        fetch.invalidate_done <= 1'b1;
                    end
                    else if (fetch.read_enable && !fault_matches) begin
                        fault_valid <= 1'b0;
                    end
                    if (!fetch.invalidate && fetch.read_enable && !hit && !fault_matches) begin
                        memory_request_r.address <= fetch.address[31:3];
                        memory_request_r.read <= 1'b1;
                    end
                end

                // Finish the saved beat even after a fetch redirect. Pending
                // invalidation is handled on the next READY edge, so no older
                // refill can revalidate a line after invalidate_done.
                ICACHE_FILL: begin
                    if (!cache_bus.instruction_wait) begin
                        if (cache_bus.instruction_error) begin
                            // Failed refills must never become valid cache lines.
                            fault_valid <= 1'b1;
                            fault_address <= memory_request_r.address;
                        end
                        else begin
                            line_valid[fill_address[IBYT_W +: IIDX_W]] <= 1'b1;
                            fault_valid <= 1'b0;
                        end
                        memory_request_r.read <= 1'b0;
                    end
                end
            endcase
        end
    end
`ifndef SYNTHESIS
    // Tile benches inspect installed lines through this simulation-only view.
    iline_t icache[(1 << IIDX_W)-1:0];
    for (genvar line = 0; line < (1 << IIDX_W); line++) begin : inspection_lines
        assign icache[line] = '{valid: line_valid[line],
            tag: records[line].tag, data: records[line].data};
    end
`endif
endmodule
`endif
