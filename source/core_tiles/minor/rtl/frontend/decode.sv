`ifndef DECODE
`define DECODE
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"
`include "uop_decoder.sv"

// gem5 Decode (src/cpu/minor/decode.cc) for an ISA without micro-op
// expansion. The input buffer holds CAPACITY groups of IN_LANES instructions
// from fetch2; fetch2's registered group_in is its tail. Fetch2 reserves a
// slot when it sends a group (fetch2_reserve); can_reserve tells fetch2
// whether a slot is free after this cycle's pops.
//
// While execute_can_reserve is high, decode walks the head group from its
// lane index and continues into the next groups: an empty lane is skipped
// at no cost, an instruction becomes the next micro-op, and a group is popped
// when its last lane is passed. The walk stops after OUT_LANES micro-ops, so
// a group whose remaining lanes are empty stays until the next cycle. The
// micro-ops are registered as group_out; execute counts its own reservation.
// While execute_can_reserve is low the walk pauses at its lane index and
// group_out is empty in the next cycle; an arriving group still enters the
// slot it reserved.
//
// execute_can_reserve arrives late in the cycle. Every next state and
// can_reserve is computed for both of its values from registers and the
// tail group; the bit only selects (and fetch2_reserve, later still, selects
// the occupancy count after it).
//
// The parameters default to the package's DECODE_INPUT_BUFFER, DECODE_WIDTH
// and EXECUTE_INPUT_WIDTH. n_rst is asynchronous and active low; it empties
// the buffer, the reservations and group_out.
module decode #(
    parameter int CAPACITY = core_uarch_pkg::DECODE_INPUT_BUFFER,
    parameter int IN_LANES = core_uarch_pkg::DECODE_WIDTH,
    parameter int OUT_LANES = core_uarch_pkg::EXECUTE_INPUT_WIDTH
) (
    input  logic clk,
    input  logic n_rst,
    input  pipeline_pkg::fetched_instruction_t [IN_LANES-1:0] group_in, // fetch2's registered group
    input  logic fetch2_reserve,
    input  logic execute_can_reserve, // late: execute's input buffer has a free slot after its pops
    output logic can_reserve, // for fetch2: a slot is free after this cycle's pops
    output logic can_reserve_if_exec, // precomputed can_reserve when execute_can_reserve is high
    output logic can_reserve_if_held, // precomputed can_reserve when execute_can_reserve is low
    output pipeline_pkg::uop_t [OUT_LANES-1:0] group_out // registered; a lane is meaningful only with valid
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    localparam int COUNT_W = $clog2(CAPACITY + 1);
    localparam int SLOT_W = CAPACITY > 1 ? $clog2(CAPACITY) : 1;
    localparam int SLOTS = 1 << SLOT_W;
    localparam int INDEX_W = $clog2(IN_LANES + 1);

    if (!in_range(CAPACITY, 1, COUNT_MOST)) begin : invalid_capacity
        $fatal(1, "DECODE_INPUT_BUFFER (%0d) must be from 1 to %0d", CAPACITY, COUNT_MOST);
    end

    // An illegal size generates no lane, so that its range check is the first
    // message and not an error of the logic built from it.
    localparam bit LEGAL = in_range(CAPACITY, 1, COUNT_MOST) && in_range(IN_LANES, 1, 2) && in_range(OUT_LANES, 1, 2);
    localparam int BUILT_IN_LANES = LEGAL ? IN_LANES : 0;
    localparam int BUILT_OUT_LANES = LEGAL ? OUT_LANES : 0;

    // An output taken from lane 1 follows the same group's lane 0 unless it is
    // output 0, so outputs 2n and 2n + 1 share a read port of the lane-1
    // memory, addressed by the group of output 2n.
    if (IN_LANES < 1 || IN_LANES > 2) begin : invalid_lanes
        $fatal(1, "DECODE_WIDTH (%0d) must be 1 or 2", IN_LANES);
    end
    if (OUT_LANES < 1 || OUT_LANES > 2) begin : invalid_outputs
        $fatal(1, "EXECUTE_INPUT_WIDTH (%0d) must be 1 or 2", OUT_LANES);
    end

    typedef logic [COUNT_W-1:0] count_t;
    typedef logic [SLOT_W-1:0] slot_t;

    // The buffer is a ring: buffer_count groups from slot head on. The
    // instructions are in distributed RAM, one lut_ram per lane, written when
    // fetch2's group arrives; a slot is read only between its write and its
    // pop. execute_can_reserve moves only the pointers.
    slot_t head;
    count_t buffer_count;
    logic [SLOTS-1:0][IN_LANES-1:0] slot_valid; // lane valid bits of the stored groups
    logic [INDEX_W-1:0] lane_index; // gem5 inputIndex in the head group
    count_t used; // reserved slots plus buffered groups, the tail included

    // The input list: buffered groups, then the tail. Position n is the slot
    // head + n, or group_in itself at position buffer_count.
    logic [IN_LANES-1:0] in_valid;
    logic arrived;
    slot_t tail;
    count_t list_count;
    logic [CAPACITY-1:0][IN_LANES-1:0] list_valid;

    assign arrived = in_valid != '0;
    assign tail = head + slot_t'(buffer_count);
    assign list_count = buffer_count + count_t'(arrived);

    always_comb begin : input_list
        for (int lane = 0; lane < IN_LANES; lane++) begin
            in_valid[lane] = group_in[lane].valid;
        end
        for (int position = 0; position < CAPACITY; position++) begin
            if (count_t'(position) == buffer_count) begin
                list_valid[position] = in_valid;
            end
            else begin
                list_valid[position] = slot_valid[head + slot_t'(position)] &
                    {IN_LANES{count_t'(position) < buffer_count}};
            end
        end
    end

    // The walk as if execute can reserve. The candidates are the instructions
    // of the list from lane_index of the head group on, in age order; output
    // lane n takes the one with n candidates before it. picks[n] is one-hot,
    // or zero for an empty output lane.
    logic [OUT_LANES-1:0][CAPACITY-1:0][IN_LANES-1:0] picks;
    logic all_taken; // fewer candidates than output lanes: the walk empties the list
    count_t [OUT_LANES-1:0] selected_group; // zero, a written position, for an empty output lane
    logic [OUT_LANES-1:0][INDEX_W-1:0] selected_lane;
    logic [OUT_LANES-1:0] selected_valid;
    count_t run_pops;
    logic [INDEX_W-1:0] run_index;

    always_comb begin : walk
        logic [OUT_LANES-1:0] ahead; // ahead[n]: exactly n candidates precede this position
        logic candidate;

        ahead = '0;
        ahead[0] = 1'b1;
        for (int position = 0; position < CAPACITY; position++) begin
            for (int lane = 0; lane < IN_LANES; lane++) begin
                candidate = list_valid[position][lane] && (position != 0 || INDEX_W'(lane) >= lane_index);
                for (int out = 0; out < OUT_LANES; out++) begin
                    picks[out][position][lane] = candidate && ahead[out];
                end
                if (candidate) begin
                    ahead = ahead << 1;
                end
            end
        end
        all_taken = ahead != '0;
    end

    // The walk ends behind the last output lane's instruction, or at the end
    // of the list. A group whose remaining lanes are empty stays.
    always_comb begin : walk_result
        run_pops = all_taken ? list_count : '0;
        run_index = '0;
        selected_group = '0;
        selected_lane = '0;
        for (int out = 0; out < OUT_LANES; out++) begin
            selected_valid[out] = picks[out] != '0;
        end
        for (int position = 0; position < CAPACITY; position++) begin
            for (int lane = 0; lane < IN_LANES; lane++) begin
                for (int out = 0; out < OUT_LANES; out++) begin
                    selected_group[out] = selected_group[out] |
                        ({COUNT_W{picks[out][position][lane]}} & count_t'(position));
                    selected_lane[out] = selected_lane[out] |
                        ({INDEX_W{picks[out][position][lane]}} & INDEX_W'(lane));
                end
                if (lane == IN_LANES - 1) begin
                    run_pops = run_pops | ({COUNT_W{picks[OUT_LANES-1][position][lane]}} & count_t'(position + 1));
                end
                else begin
                    run_pops = run_pops | ({COUNT_W{picks[OUT_LANES-1][position][lane]}} & count_t'(position));
                    run_index = run_index | ({INDEX_W{picks[OUT_LANES-1][position][lane]}} & INDEX_W'(lane + 1));
                end
            end
        end
    end

    // Decode arriving instructions from fetch2's registered group_in ahead of
    // the buffer RAMs so the read path out of lane_memories goes directly into
    // group_out without traversing uop_decoder.
    uop_t [IN_LANES-1:0] decoded_in;

    for (genvar lane = 0; lane < BUILT_IN_LANES; lane++) begin : decoders
        uop_decoder decoder(.fetched(group_in[lane]), .uop(decoded_in[lane]));
    end

    // Each input lane's decoded micro-op memory as output lane n addresses it.
    uop_t [IN_LANES-1:0][OUT_LANES-1:0] lane_read;

    for (genvar lane = 0; lane < BUILT_IN_LANES; lane++) begin : lane_memories
        localparam int PORTS = lane == 0 ? OUT_LANES : (OUT_LANES + 1) / 2;
        localparam int OUTPUTS_PER_PORT = lane == 0 ? 1 : 2;

        (* max_fanout = 16 *) slot_t [PORTS-1:0] read_slot;
        uop_t [PORTS-1:0] read;

        for (genvar port = 0; port < PORTS; port++) begin : ports
            assign read_slot[port] = head + slot_t'(selected_group[port * OUTPUTS_PER_PORT]);
        end

        lut_ram #(
            .WIDTH($bits(uop_t)),
            .ADDRESS_WIDTH(SLOT_W),
            .READ_PORTS(PORTS)
        ) words (
            .clk(clk),
            .write_enable(arrived),
            .write_address(tail),
            .write_data(decoded_in[lane]),
            .read_address(read_slot),
            .read_data(read)
        );

        for (genvar output_lane = 0; output_lane < OUT_LANES; output_lane++) begin : outputs
            assign lane_read[lane][output_lane] = read[output_lane / OUTPUTS_PER_PORT];
        end
    end

    uop_t [OUT_LANES-1:0] decoded;

    for (genvar output_lane = 0; output_lane < BUILT_OUT_LANES; output_lane++) begin : output_lanes
        if (IN_LANES == 1) begin : one_lane
            assign decoded[output_lane] = selected_group[output_lane] == buffer_count ? decoded_in[0]
                : lane_read[0][output_lane];
        end
        else begin : two_lanes
            always_comb begin : select
                if (selected_group[output_lane] == buffer_count) begin
                    decoded[output_lane] = selected_lane[output_lane] == '0 ? decoded_in[0] : decoded_in[IN_LANES-1];
                end
                else begin
                    decoded[output_lane] = selected_lane[output_lane] == '0 ? lane_read[0][output_lane]
                        : lane_read[IN_LANES-1][output_lane];
                end
            end
        end
    end

    // A select written as AND-OR. Synthesis rewrites a ternary between two
    // sums as one sum of a selected operand, which puts the adder behind a
    // late select bit; this form keeps the sums ahead of it.
    function automatic count_t pick(input logic select, input count_t when_high, input count_t when_low);
        return ({COUNT_W{select}} & when_high) | ({COUNT_W{!select}} & when_low);
    endfunction

    // used after the pops when execute can reserve (run: the walk's pops);
    // when it cannot, nothing is popped.
    count_t run_used;
    logic can_reserve_run;
    logic can_reserve_held;

    assign run_used = used - run_pops;
    assign can_reserve_run = run_used < count_t'(CAPACITY);
    assign can_reserve_held = used < count_t'(CAPACITY);
    assign can_reserve_if_exec = can_reserve_run;
    assign can_reserve_if_held = can_reserve_held;
    assign can_reserve = execute_can_reserve ? can_reserve_run : can_reserve_held;

    always_ff @(posedge clk, negedge n_rst) begin : buffer_state
        if (!n_rst) begin
            head <= '0;
            buffer_count <= '0;
            slot_valid <= '0;
            lane_index <= '0;
            used <= '0;
        end
        else begin
            if (arrived) begin
                slot_valid[tail] <= in_valid;
            end
            buffer_count <= pick(execute_can_reserve, list_count - run_pops, list_count);
            if (execute_can_reserve) begin
                head <= head + slot_t'(run_pops);
                lane_index <= run_index;
            end
            // fetch2_reserve depends on can_reserve, so it selects last.
            used <= pick(fetch2_reserve, pick(execute_can_reserve, run_used + 1'b1, used + 1'b1),
                pick(execute_can_reserve, run_used, used));
        end
    end

    always_ff @(posedge clk, negedge n_rst) begin : output_group
        if (!n_rst) begin
            group_out <= '0;
        end
        else begin
            for (int lane = 0; lane < OUT_LANES; lane++) begin
                group_out[lane] <= decoded[lane];
                group_out[lane].valid <= execute_can_reserve && selected_valid[lane];
            end
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) begin : checks
        if (n_rst) begin
            assert (int'(used) <= CAPACITY && list_count <= used)
            else begin
                $error("decode: input buffer accounting broken (used %0d, groups %0d)", used, list_count);
            end
            assert ((in_valid & (in_valid + 1'b1)) == '0)
            else begin
                $error("decode: group_in lanes %b leave an empty lane below a full one", in_valid);
            end
        end
    end
`endif
endmodule
`endif // DECODE
