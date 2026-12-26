`include "dcache_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_bus_pkg.vh"

// Non-allocating data transport (dcache_if.vh/cache_fabric_if.vh). An idle channel
// forwards the held core access directly; a wait saves the beat at rising clk.
// Completion consumes it once, including consecutive accesses to the same beat.
// Clean and halt acknowledge after the pending beat drains. Asynchronous
// active-low n_rst cancels pending work; issue resumes after the first rising
// clk after release.
// The coherence sideband carries the hart's line lock and answers every snoop
// as a miss. This transport still takes part in snooping on a coherent fabric:
// the fabric snoops peer caches for each of its beats inside cacheable RAM
// before the memory access (coherent_bus_if.vh), and each SNOOP_READ or
// SNOOP_INVALIDATE it receives reaches the hart as snooped, one edge later,
// so the hart clears a matching LR reservation.
//
// DIRECT = 1 connects the channel without storage or byte shifters. It serves a
// hart that sends no request during reset and before the first rising clk after
// release, ignores snoop reports and never raises lock. Such a hart departs from
// dcache_if.vh in where it places a byte or halfword: write_data and read_data
// hold it in its byte lanes of the word at address & ~3.
module uncached_data #(
    parameter bit DIRECT = 1'b0
)(
    input logic clk,
    input logic n_rst,
    dcache_if.cache data,
    cache_fabric_if.dcache cache_bus,
    coherent_bus_if.cache coherence
);
    assign coherence.request = coherence_pkg::COHERENT_NONE;
    assign coherence.snoop_response = coherence_pkg::SNOOP_MISS;
    assign coherence.snoop_line = '0;
    import riscv_pkg::*;
    import core_memory_pkg::*;
    import memory_bus_pkg::*;

    byte_mask_t mask;

    assign data.deferred = 1'b0;
    assign data.completion = 1'b0;
    assign data.completion_id = 1'b0;
    assign data.completion_fault = 1'b0;
    assign data.completion_data = '0;
    assign data.next_hit = 1'b0;
    assign data.next_deferred = 1'b0;
    assign data.next_read_data = '0;
    assign data.writeback_failed = 1'b0;
    assign data.writeback_failed_line = '0;

    always_comb begin
        case (data.size)
            ACCESS_BYTE: begin
                mask = 8'h01 << data.address[2:0];
            end

            ACCESS_HALF: begin
                mask = 8'h03 << data.address[2:0];
            end

            default: begin
                mask = 8'h0f << data.address[2:0];
            end
        endcase
    end

    if (DIRECT) begin : direct
        logic active;

        assign active = data.read_enable || data.write_enable;
        assign cache_bus.data_read = data.read_enable;
        assign cache_bus.data_write = data.write_enable;
        assign cache_bus.data_address = {data.address[31:3], 3'b0};
        assign cache_bus.data_write_data = {2{data.write_data}};
        assign cache_bus.data_mask = mask;
        assign data.read_data = data.address[2] ? cache_bus.data_read_data[63:32] : cache_bus.data_read_data[31:0];
        assign data.hit = active && !cache_bus.data_wait && !cache_bus.data_error;
        assign data.access_fault = active && !cache_bus.data_wait && cache_bus.data_error;
        assign data.clean_done = data.clean;
        assign data.flushed = data.halt;
        assign coherence.lock = 1'b0;
        assign coherence.lock_address = '0;
        assign data.lock_wait = 1'b1;
        assign data.snooped = 1'b0;
        assign data.snooped_address = '0;
    end
    else begin : buffered
        // Line lock and snoop report (dcache_if.vh, coherent_bus_if.vh). This
        // cache queues no stores, so lock_wait rises on the edge after the
        // locked write completes, and the lock ends with it or when the hart
        // drops lock. A lock starts only after a cycle with none in progress.
        logic lock_active; // coherence.lock
        logic lock_granted; // The bus holds the line for this lock.
        logic locked_written; // This lock's write has completed to the hart.
        logic lock_ending; // The lock ends on this edge.
        word_t lock_address_r;
        logic snooped_r;
        word_t snooped_address_r;
        assign lock_ending = lock_active && (!data.lock || locked_written);

        always_ff @(posedge clk or negedge n_rst) begin : line_lock
            if (!n_rst) begin
                lock_active <= 1'b0;
                lock_granted <= 1'b0;
                locked_written <= 1'b0;
                lock_address_r <= '0;
                snooped_r <= 1'b0;
                snooped_address_r <= '0;
            end
            else begin
                if (!lock_active) begin
                    if (data.lock) begin
                        lock_active <= 1'b1;
                        lock_address_r <= data.address;
                    end
                end
                else if (lock_ending) begin
                    lock_active <= 1'b0;
                end
                lock_granted <= lock_active && !lock_ending && !coherence.lock_wait;
                locked_written <= lock_active && !lock_ending &&
                    (locked_written || (data.lock && data.write_enable && data.hit));
                snooped_r <= coherence.snoop_command == coherence_pkg::SNOOP_READ ||
                    coherence.snoop_command == coherence_pkg::SNOOP_INVALIDATE;
                snooped_address_r <= coherence.snoop_address;
            end
        end
        assign coherence.lock = lock_active;
        assign coherence.lock_address = lock_address_r;
        assign data.lock_wait = !lock_granted || locked_written;
        assign data.snooped = snooped_r;
        assign data.snooped_address = snooped_address_r;
        typedef struct packed {
            logic read;
            logic write;
            cache_beat_address_t address;
            beat_t write_data;
            byte_mask_t mask;
        } data_request_t;
        (* DONT_TOUCH = "true" *) data_request_t memory_request_r;
        logic pending;
        logic active;
        logic maintenance;
        logic live_request;
        logic running; // permits live issue after the reset-release edge
        logic request_active;
        beat_t shifted_read;

        assign pending = memory_request_r.read || memory_request_r.write;
        assign active = data.read_enable || data.write_enable;
        assign maintenance = data.halt || data.clean;
        assign live_request = running && active && !maintenance;
        assign cache_bus.data_read = pending ? memory_request_r.read : live_request && data.read_enable;
        assign cache_bus.data_write = pending ? memory_request_r.write : live_request && data.write_enable;
        assign cache_bus.data_address = pending ? {memory_request_r.address, 3'b0} : {data.address[31:3], 3'b0};
        assign cache_bus.data_write_data = pending ? memory_request_r.write_data : {32'b0, data.write_data} << (8 * data.address[2:0]);
        assign cache_bus.data_mask = pending ? memory_request_r.mask : mask;
        assign request_active = cache_bus.data_read || cache_bus.data_write;
        assign data.hit = active && !maintenance && request_active && !cache_bus.data_wait && !cache_bus.data_error;
        assign data.access_fault = active && !maintenance && request_active && !cache_bus.data_wait && cache_bus.data_error;
        assign data.flushed = running && data.halt && !pending;
        assign data.clean_done = running && data.clean && !data.halt && !pending;
        assign shifted_read = cache_bus.data_read_data >> (8 * data.address[2:0]);

        always_comb begin
            case (data.size)
                ACCESS_BYTE: begin
                    data.read_data = {24'b0, shifted_read[7:0]};
                end

                ACCESS_HALF: begin
                    data.read_data = {16'b0, shifted_read[15:0]};
                end

                default: begin
                    data.read_data = shifted_read[31:0];
                end
            endcase
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                running <= 1'b0;
            end
            else begin
                running <= 1'b1;
            end
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                memory_request_r <= '0;
            end
            else if (pending) begin
                if (!cache_bus.data_wait) begin
                    memory_request_r.read <= 1'b0;
                    memory_request_r.write <= 1'b0;
                end
            end
            else if (live_request && cache_bus.data_wait) begin
                memory_request_r.read <= data.read_enable;
                memory_request_r.write <= data.write_enable;
                memory_request_r.address <= data.address[31:3];
                memory_request_r.write_data <= {32'b0, data.write_data} << (8 * data.address[2:0]);
                memory_request_r.mask <= mask;
            end
        end
    end
endmodule
