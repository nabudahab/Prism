`include "icache_if.vh"
`include "cache_fabric_if.vh"
`include "memory_bus_pkg.vh"

// Fetch transport with a combinational path to an idle fabric channel. A waiting
// beat is saved at the rising edge and drains before a redirected lookup issues.
// Failed fetches remain associated with their line until another line is looked
// up or invalidation completes (icache_if.vh). Asynchronous active-low n_rst
// cancels pending work; issue resumes after the first rising clk after release.
//
// DIRECT = 1 connects the channel without storage. It serves a hart that holds a
// lookup and its address until the lookup completes, sends none during reset, before
// the first rising clk after release or with invalidate, and takes a second fetch
// of a failed line as a new one.
module uncached_instruction #(
    parameter bit DIRECT = 1'b0
)(
    input logic clk,
    input logic n_rst,
    icache_if.cache fetch,
    cache_fabric_if.icache cache_bus
);
    import memory_bus_pkg::*;

    assign fetch.read_data = fetch.address[2] ? cache_bus.instruction_data[63:32] :
        cache_bus.instruction_data[31:0];
    assign fetch.read_beat = cache_bus.instruction_data;
    assign fetch.deferred = 1'b0;
    assign fetch.completion = 1'b0;
    assign fetch.completion_fault = 1'b0;
    assign fetch.completion_beat = '0;

    if (DIRECT) begin : direct
        assign cache_bus.instruction_read = fetch.read_enable;
        assign cache_bus.instruction_address = {fetch.address[31:3], 3'b0};
        assign fetch.hit = fetch.read_enable && !cache_bus.instruction_wait && !cache_bus.instruction_error;
        assign fetch.access_fault = fetch.read_enable && !cache_bus.instruction_wait && cache_bus.instruction_error;
        assign fetch.invalidate_done = fetch.invalidate;
    end
    else begin : buffered
        (* DONT_TOUCH = "true" *) icache_request_t memory_request_r;
        logic fault_valid;
        logic [31:3] fault_address;
        logic fault_matches;
        logic response_matches;
        logic completed;
        logic live_request;
        logic running; // permits live issue after the reset-release edge

        assign completed = cache_bus.instruction_read && !cache_bus.instruction_wait;
        assign response_matches = cache_bus.instruction_address[31:3] == fetch.address[31:3];
        assign fault_matches = fault_valid && fault_address == fetch.address[31:3];
        assign live_request = running && fetch.read_enable && !fetch.invalidate && !fault_matches;
        assign cache_bus.instruction_read = memory_request_r.read || live_request;
        assign cache_bus.instruction_address = memory_request_r.read
            ? {memory_request_r.address, 3'b0} : {fetch.address[31:3], 3'b0};
        assign fetch.hit = fetch.read_enable && !fetch.invalidate && !fault_matches && completed &&
            response_matches && !cache_bus.instruction_error;
        assign fetch.access_fault = running && fetch.read_enable && !fetch.invalidate &&
            (fault_matches || (completed && response_matches && cache_bus.instruction_error));

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                running <= 1'b0;
                memory_request_r <= '0;
                fault_valid <= 1'b0;
                fault_address <= '0;
                fetch.invalidate_done <= 1'b0;
            end
            else begin
                running <= 1'b1;
                if (!fetch.invalidate) begin
                    fetch.invalidate_done <= 1'b0;
                end
                if (fetch.read_enable && !fault_matches) begin
                    fault_valid <= 1'b0;
                end

                // An older beat drains even while invalidation suppresses fetches.
                if (memory_request_r.read) begin
                    if (completed) begin
                        memory_request_r.read <= 1'b0;
                    end
                end
                else if (fetch.invalidate) begin
                    fault_valid <= 1'b0;
                    fetch.invalidate_done <= 1'b1;
                end
                else if (live_request && cache_bus.instruction_wait) begin
                    memory_request_r.read <= 1'b1;
                    memory_request_r.address <= fetch.address[31:3];
                end

                // Save errors from both direct completions and held beats. A redirect
                // hides an older line's fault without presenting its response as a hit.
                if (completed && cache_bus.instruction_error) begin
                    fault_valid <= 1'b1;
                    fault_address <= cache_bus.instruction_address[31:3];
                end
            end
        end
    end
endmodule
