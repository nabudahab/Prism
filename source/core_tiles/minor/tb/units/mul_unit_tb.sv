`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// mul_unit in five trials, one DUT each, over its multiplier stage count
// (STAGES = OP_LAT - max(SRC_LAT, 1), built as min(STAGES, 3) stages) and
// BYPASS. Trial key (OP_LAT, SRC_LAT, BYPASS): (2,0,1) one stage, (3,0,1) two
// stages, (4,0,1) three stages, (6,2,0) four stages built as three, (3,1,0)
// two stages.
// Stimulus, drawn on the falling edge: MUL, MULH, MULHSU and MULHU on random
// and corner operands (0, -1, 0x80000000, 0x7FFFFFFF, small, equal pairs).
// Each source operand is either ready at push or waits on a producer tag
// that a bus carries 1-4 cycles after the push: the load bus (load_result
// and buses[FU_MEM_INDEX], one delivery per cycle) or another unit's bus. The bench
// pushes while the operand queue has room and flushes in one cycle of 40.
// Properties: each operation fires in max(push + 1, previous firing + 1,
// each waiting operand's usable cycle), where an operand is usable in its
// delivery cycle on the load bus with BYPASS and in the cycle after its
// delivery otherwise, and drives result BUILT_STAGES - 1 cycles later with
// its tag and the product word a 66-bit reference selects; a flush drops
// every operation whose result cycle is after the flush cycle. Each trial
// must check at least 1500 results, a fifth of them with a bus-captured
// operand, and with BYPASS 100 that fired in their load operand's delivery
// cycle.
// Run: make sim source/core_tiles/minor/core.toml BENCH=mul_unit_tb
module mul_unit_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int TRIALS = 5;
    localparam int OP_LATS [TRIALS] = '{2, 3, 4, 6, 3};
    localparam int SRC_LATS [TRIALS] = '{0, 0, 0, 2, 1};
    localparam bit BYPASSES [TRIALS] = '{1'b1, 1'b1, 1'b1, 1'b0, 1'b0};
    localparam int CYCLES = 8000;

    typedef struct packed {
        tag_t tag;
        word_t value;
        logic waited; // an operand came from a bus
        logic bypassed; // fired in its load operand's delivery cycle
        int push_cycle;
        int fire_cycle;
        int result_cycle;
    } expected_t;

    typedef struct packed {
        int cycle;
        logic load; // on the load bus
        fu_index_t unit; // the bus
        tag_t tag;
        word_t value;
    } delivery_t;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;
    int errors = 0;
    int checked [TRIALS];
    int checked_waited [TRIALS];
    int checked_bypassed [TRIALS];
    int dropped [TRIALS];

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    function automatic word_t reference_multiply(input mulop_t operation, input word_t a, input word_t b);
        logic signed [65:0] product;
        logic signed [32:0] left;
        logic signed [32:0] right;
        left = {(operation == MUL_HIGH_SS || operation == MUL_HIGH_SU) && a[31], a};
        right = {operation == MUL_HIGH_SS && b[31], b};
        product = 66'(left) * 66'(right);
        return operation == MUL_LOW ? product[31:0] : product[63:32];
    endfunction

    function automatic word_t interesting_word();
        case ($urandom_range(6))
            0: begin
                return '0;
            end

            1: begin
                return '1;
            end

            2: begin
                return 32'h8000_0000;
            end

            3: begin
                return 32'h7FFF_FFFF;
            end

            4: begin
                return word_t'($urandom_range(40));
            end

            default: begin
                return $urandom();
            end
        endcase
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int OP_LAT = OP_LATS[trial];
        localparam int SRC_LAT = SRC_LATS[trial];
        localparam bit BYPASS = BYPASSES[trial];
        localparam int DEPTH = OP_LAT; // operand queue entries
        localparam int STAGES = OP_LAT - (SRC_LAT > 1 ? SRC_LAT : 1);
        localparam int RESULT_DELAY = (STAGES > 3 ? 3 : STAGES) - 1; // cycles from firing to result

        logic flush = 1'b0;
        logic push = 1'b0;
        mul_operation_t push_operation = '0;
        operand_t [1:0] push_operands = '0;
        result_t [BUS_COUNT-1:0] buses = '0;
        result_t load_result = '0;
        result_t result;

        mul_unit #(
            .OP_LAT(OP_LAT),
            .SRC_LAT(SRC_LAT),
            .BYPASS(BYPASS)
        ) dut (
            .clk(clk),
            .n_rst(n_rst),
            .flush(flush),
            .push(push),
            .push_operation(push_operation),
            .push_operands(push_operands),
            .buses(buses),
            .load_result(load_result),
            .result(result)
        );

        expected_t pending [$];
        delivery_t deliveries [$];
        logic load_bus_taken [int]; // present: the load bus carries a delivery in that cycle
        logic [BUS_COUNT-1:0] other_buses_taken [int]; // other buses carrying a delivery, per cycle
        int last_fire = 0;
        tag_t next_tag = '0;
        tag_t next_producer = '0;

        always @(negedge clk) begin
            if (n_rst) begin
                int occupancy;
                flush = $urandom_range(39) == 0;
                buses = '0;
                load_result = '0;
                for (int index = deliveries.size() - 1; index >= 0; index--) begin
                    if (deliveries[index].cycle == cycle) begin
                        if (deliveries[index].load) begin
                            load_result.valid = 1'b1;
                            load_result.tag = deliveries[index].tag;
                            load_result.value = deliveries[index].value;
                        end
                        else begin
                            buses[deliveries[index].unit].valid = 1'b1;
                            buses[deliveries[index].unit].tag = deliveries[index].tag;
                            buses[deliveries[index].unit].value = deliveries[index].value;
                        end
                        deliveries.delete(index);
                    end
                end
                buses[FU_MEM_INDEX] = load_result;
                load_bus_taken.delete(cycle);
                other_buses_taken.delete(cycle);
                occupancy = 0;
                foreach (pending[index]) begin
                    if (pending[index].push_cycle < cycle && pending[index].fire_cycle > cycle) begin
                        occupancy++;
                    end
                end
                push = occupancy < DEPTH && $urandom_range(2) != 0;
                if (flush) begin
                    for (int index = pending.size() - 1; index >= 0; index--) begin
                        if (pending[index].result_cycle > cycle) begin
                            pending.delete(index);
                            dropped[trial]++;
                        end
                    end
                    last_fire = cycle;
                end
                if (push) begin
                    mul_operation_t operation;
                    word_t values [2];
                    int usable;
                    int load_cycle [2]; // delivery cycle of a load-bus operand, else -1
                    expected_t expected;
                    values[0] = interesting_word();
                    values[1] = $urandom_range(5) == 0 ? values[0] : interesting_word();
                    operation.tag = next_tag;
                    operation.op = mulop_t'($urandom_range(3));
                    expected.value = reference_multiply(operation.op, values[0], values[1]);
                    expected.tag = operation.tag;
                    expected.waited = 1'b0;
                    usable = cycle + 1;
                    for (int source = 0; source < 2; source++) begin
                        delivery_t delivery;
                        logic waits;
                        delivery.cycle = cycle + $urandom_range(4, 1);
                        delivery.load = $urandom_range(2) == 0 && load_bus_taken.exists(delivery.cycle) == 0;
                        delivery.unit = delivery.load ? fu_index_t'(FU_MEM_INDEX) :
                            fu_index_t'($urandom_range(FU_MEM_INDEX - 1));
                        waits = $urandom_range(2) == 0 && (delivery.load ||
                            other_buses_taken.exists(delivery.cycle) == 0 ||
                            !other_buses_taken[delivery.cycle][delivery.unit]);
                        push_operands[source] = '0;
                        load_cycle[source] = -1;
                        if (waits) begin
                            int operand_usable;
                            delivery.tag = next_producer;
                            delivery.value = values[source];
                            push_operands[source].tag = next_producer;
                            push_operands[source].unit = delivery.unit;
                            next_producer++;
                            if (!flush) begin
                                deliveries.push_back(delivery);
                                if (delivery.load) begin
                                    load_bus_taken[delivery.cycle] = 1'b1;
                                end
                                else if (other_buses_taken.exists(delivery.cycle) == 0) begin
                                    other_buses_taken[delivery.cycle] = BUS_COUNT'(1) << delivery.unit;
                                end
                                else begin
                                    other_buses_taken[delivery.cycle] |= BUS_COUNT'(1) << delivery.unit;
                                end
                            end
                            operand_usable = delivery.load && BYPASS ? delivery.cycle : delivery.cycle + 1;
                            usable = operand_usable > usable ? operand_usable : usable;
                            if (delivery.load) begin
                                load_cycle[source] = delivery.cycle;
                            end
                            expected.waited = 1'b1;
                        end
                        else begin
                            push_operands[source].ready = 1'b1;
                            push_operands[source].value = values[source];
                        end
                    end
                    expected.push_cycle = cycle;
                    expected.fire_cycle = usable > last_fire + 1 ? usable : last_fire + 1;
                    expected.result_cycle = expected.fire_cycle + RESULT_DELAY;
                    expected.bypassed = load_cycle[0] == expected.fire_cycle || load_cycle[1] == expected.fire_cycle;
                    push_operation = operation;
                    if (!flush) begin
                        pending.push_back(expected);
                        last_fire = expected.fire_cycle;
                        next_tag++;
                    end
                end
            end
            else begin
                flush = 1'b0;
                push = 1'b0;
                buses = '0;
                load_result = '0;
            end
        end

        always @(posedge clk) begin
            if (n_rst) begin
                logic found;
                found = 1'b0;
                for (int index = pending.size() - 1; index >= 0; index--) begin
                    if (pending[index].result_cycle == cycle) begin
                        found = 1'b1;
                        if (result.valid !== 1'b1 || result.tag !== pending[index].tag || result.value !== pending[index].value) begin
                            $error("mul_unit_tb: trial %0d cycle %0d: result %0d tag %0d/%0d value %h/%h", trial, cycle,
                                result.valid, result.tag, pending[index].tag, result.value, pending[index].value);
                            errors++;
                        end
                        checked[trial]++;
                        if (pending[index].waited) begin
                            checked_waited[trial]++;
                        end
                        if (pending[index].bypassed) begin
                            checked_bypassed[trial]++;
                        end
                        pending.delete(index);
                    end
                    else if (pending[index].result_cycle < cycle) begin
                        $error("mul_unit_tb: trial %0d cycle %0d: tag %0d never produced its result", trial, cycle,
                            pending[index].tag);
                        errors++;
                        pending.delete(index);
                    end
                end
                if (result.valid !== 1'b0 && !found) begin
                    $error("mul_unit_tb: trial %0d cycle %0d: unexpected result for tag %0d", trial, cycle, result.tag);
                    errors++;
                end
            end
        end
    end

    initial begin
        repeat (3) @(posedge clk);
        #1;
        n_rst = 1'b1;
        repeat (CYCLES) @(posedge clk);
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("mul_unit_tb: trial %0d: %0d results checked, %0d with a bus operand, %0d bypassed, %0d dropped by flush",
                trial, checked[trial], checked_waited[trial], checked_bypassed[trial], dropped[trial]);
            if (checked[trial] < 1500 || 5 * checked_waited[trial] < checked[trial] ||
                    (BYPASSES[trial] && checked_bypassed[trial] < 100)) begin
                $error("mul_unit_tb: trial %0d: coverage too low", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "mul_unit_tb: %0d errors", errors);
        end
        $display("mul_unit_tb: PASS");
        $finish;
    end
endmodule
