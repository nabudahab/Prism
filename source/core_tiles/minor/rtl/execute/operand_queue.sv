`ifndef OPERAND_QUEUE_SV
`define OPERAND_QUEUE_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// In-order queue of issued micro-ops waiting in front of a functional unit
// for their source operands (spec H4, H5): a ring of DEPTH entries, read at
// its oldest one. An entry stays in its place, so its payload lives in a
// distributed RAM; the operands are flip-flops.
//
// Each operand that is not ready holds its writer's tag and unit and captures
// the value at the end of the cycle in which that unit's result bus carries
// the tag. Entry readiness reflects captured registers, so a value seen on a
// bus this cycle lets its entry fire from the next cycle and no unit result
// chains into another unit in one cycle. The one exception is bypass, used
// with BYPASS: a head operand still waiting takes bypass's value in the cycle
// bypass carries its tag, and head_ready and head_values include it.
//
// With ADD_OFFSET operand 0 is held as value + push_offset. The sum forms in
// front of the operand's register, in the push or capture cycle, so
// head_values[0] comes from flip-flops. It has no bypass: BYPASS must be 0.
//
// push takes the place after the youngest entry, which pop may be freeing in
// the same cycle; the caller keeps the queue within DEPTH (the unit's token
// pipeline holds at most DEPTH micro-ops). push only enables the writes:
// push_payload, push_operands and push_offset reach the entries without it. A
// pushed operand that is not ready captures from the cycle after the push,
// so the caller resolves a bus that carries its tag in the push cycle. flush
// empties the queue, including a same-cycle push. head_payload is meaningful
// only with head_valid, head_values only with head_ready.
// clk rising edge; n_rst asynchronous, active low.
module operand_queue #(
    parameter int DEPTH = 1,
    parameter type payload_t = logic,
    parameter bit BYPASS = 1'b0,
    parameter bit ADD_OFFSET = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input payload_t push_payload,
    input execute_pkg::operand_t [1:0] push_operands,
    input riscv_pkg::word_t push_offset, // read only with ADD_OFFSET
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t bypass, // read only with BYPASS
    input logic pop, // the head fires this cycle
    output logic head_valid,
    output logic head_ready, // both head operands are captured or on bypass
    output payload_t head_payload,
    output riscv_pkg::word_t [1:0] head_values
);
    import riscv_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int COUNT_W = $clog2(DEPTH + 1);
    localparam int INDEX_W = DEPTH > 1 ? $clog2(DEPTH) : 1;
    // Four payload rows at least: Placebo builds a smaller RAM from flip-flops.
    localparam int ROW_W = INDEX_W > 2 ? INDEX_W : 2;

    if (BYPASS && ADD_OFFSET) begin : illegal_bypass
        $fatal(1, "operand_queue: ADD_OFFSET holds sums, which bypass does not carry");
    end

    typedef logic [INDEX_W-1:0] index_t;

    index_t head; // the oldest entry
    index_t tail; // the entry the next push takes
    logic [COUNT_W-1:0] count;
    logic [COUNT_W-1:0] kept; // entries that stay

    function automatic index_t following(input index_t index);
        return index == index_t'(DEPTH - 1) ? '0 : index + 1'b1;
    endfunction

    // push arrives last, so it selects between two counts.
    assign kept = pop ? count - 1'b1 : count;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            head <= '0;
            tail <= '0;
            count <= '0;
        end
        else if (flush) begin
            head <= '0;
            tail <= '0;
            count <= '0;
        end
        else begin
            if (pop) begin
                head <= following(head);
            end
            if (push) begin
                tail <= following(tail);
            end
            count <= push ? kept + 1'b1 : kept;
        end
    end

    if (DEPTH == 1) begin : one_payload
        payload_t payload;

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                payload <= '0;
            end
            else if (push) begin
                payload <= push_payload;
            end
        end

        assign head_payload = payload;
    end
    else begin : payload_ring
        (* ram_style = "distributed" *) payload_t payloads [1 << ROW_W];

        always_ff @(posedge clk) begin
            if (push) begin
                payloads[ROW_W'(tail)] <= push_payload;
            end
        end

        assign head_payload = payloads[ROW_W'(head)];
    end

    logic [DEPTH-1:0][1:0] entry_waiting; // the operand is not captured yet
    tag_t [DEPTH-1:0][1:0] entry_tag;
    word_t [DEPTH-1:0][1:0] entry_value;

    for (genvar entry = 0; entry < DEPTH; entry++) begin : entries
        logic pushed;
        logic popped;

        assign pushed = push && tail == index_t'(entry);
        assign popped = pop && head == index_t'(entry);

        for (genvar source = 0; source < 2; source++) begin : operands
            logic waits; // low in an entry that holds nothing
            tag_t tag;
            fu_index_t unit;
            word_t value;
            logic delivered; // the bus the operand waits for carries its value
            word_t bus_word; // that bus's value
            logic capturing;
            word_t next_value;

            assign delivered = bus_delivers(buses, unit, tag);
            assign bus_word = bus_value(buses, unit);
            // A head that leaves through bypass is still waiting; its place
            // may take a push at the same edge.
            assign capturing = waits && !(BYPASS && popped);

            if (ADD_OFFSET && source == 0) begin : sum
                word_t offset;

                always_ff @(posedge clk or negedge n_rst) begin
                    if (!n_rst) begin
                        offset <= '0;
                    end
                    else if (pushed) begin
                        offset <= push_offset;
                    end
                end

                assign next_value = (capturing ? bus_word : push_operands[source].value) +
                    (capturing ? offset : push_offset);
            end
            else begin : plain
                assign next_value = capturing ? bus_word : push_operands[source].value;
            end

            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    waits <= 1'b0;
                end
                else if (flush) begin
                    waits <= 1'b0;
                end
                else if (pushed) begin
                    waits <= !push_operands[source].ready;
                end
                else if (popped || delivered) begin
                    waits <= 1'b0;
                end
            end

            // While an operand waits, value follows its bus; the cycle that
            // ends the wait leaves the writer's result in it.
            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    tag <= '0;
                    unit <= '0;
                    value <= '0;
                end
                else begin
                    if (pushed) begin
                        tag <= push_operands[source].tag;
                        unit <= push_operands[source].unit;
                    end
                    if (pushed || waits) begin
                        value <= next_value;
                    end
                end
            end

            assign entry_waiting[entry][source] = waits;
            assign entry_tag[entry][source] = tag;
            assign entry_value[entry][source] = value;
        end
    end

    logic [1:0] head_waiting;
    word_t [1:0] held; // the head's captured operands

    assign head_waiting = entry_waiting[head];
    assign held = entry_value[head];
    assign head_valid = count != '0;

    if (BYPASS) begin : bypassed
        logic [1:0] arrives; // a waiting head operand is on bypass
        tag_t [1:0] wanted;

        assign wanted = entry_tag[head];

        always_comb begin
            for (int source = 0; source < 2; source++) begin
                arrives[source] = head_waiting[source] && bypass.valid && bypass.tag == wanted[source];
                head_values[source] = head_waiting[source] ? bypass.value : held[source];
            end
        end

        assign head_ready = head_valid && (head_waiting & ~arrives) == '0;
    end
    else begin : registered
        assign head_ready = head_valid && head_waiting == '0;
        assign head_values = held;
    end

`ifndef SYNTHESIS
    always @(posedge clk or negedge n_rst) begin
        if (n_rst && !flush && push && !pop && count == COUNT_W'(DEPTH)) begin
            $fatal(1, "operand_queue: push into a full queue of %0d entries", DEPTH);
        end
        if (n_rst && pop && !head_ready) begin
            $fatal(1, "operand_queue: pop without a ready head");
        end
    end
`endif
endmodule
`endif // OPERAND_QUEUE_SV
