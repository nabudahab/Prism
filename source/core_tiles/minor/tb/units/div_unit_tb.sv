`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// div_unit in 34 trials, one DUT each. Trials 0-31 take BITS = 1 to 32
// quotient bits per cycle, so the firing cycle and the last iteration find
// every number of bits a legal set can leave them, with the shortest legal
// OP_LAT (ITERATIONS + 1 + max(SRC_LAT, 1), ITERATIONS = ceil(32 / BITS));
// SRC_LAT runs over 0 to 4 and BYPASS alternates. Trial 4 is the default set
// (5, 9, 0, 1). Trials 32 and 33 are BITS 5 with OP_LAT 18 and 34, whose
// results come as early as with 9. ISSUE_LAT equals OP_LAT.
// Stimulus, drawn on the falling edge: DIV, DIVU, REM and REMU on random words
// of every width and either sign and on corner operands (0, -1, 0x80000000,
// 0x7FFFFFFF, small, equal pairs), so division by zero and the signed overflow
// case occur. One pair in 12 is a signed division by -(2**FIRST - 1) or
// -(2**FIRST): the last negative divisor that fits in the FIRST dividend bits
// the firing cycle consumes, and the first that does not. Another one in 12
// has a quotient of 12 or more ones, so that consecutive iterations find their
// largest digits. Each source operand is either ready at push or waits on a
// producer tag that a bus carries 1-4, or one time in four up to ITERATIONS +
// 4, cycles after the push: the load bus (load_result and
// buses[FU_MEM_INDEX], one delivery per cycle) or another unit's bus. The
// bench pushes while the one-entry operand queue has room, so a division can
// wait behind a running one, and flushes in one cycle of 40.
// Properties: each division fires in max(push + 1, previous result + 1,
// each waiting operand's usable cycle), where an operand is usable in its
// delivery cycle on the load bus with BYPASS and in the cycle after its
// delivery otherwise, and drives result ITERATIONS cycles later with its tag
// and the RISC-V quotient or remainder (all ones and the dividend for
// division by zero, the dividend and zero for overflow); a flush drops every
// division whose result cycle is after the flush cycle. Each trial must
// check at least CYCLES / (ITERATIONS + 8) / 2 results, a fifth of them with
// a bus-captured operand, and with BYPASS 10 that fired in their load
// operand's delivery cycle. Each trial must also check 10 divisions by zero,
// 5 signed overflows, 10 divisions that fired in the cycle after their push,
// 10 in the cycle after the previous result and 10 that fired when an operand
// had kept the idle divider waiting; 5 by each of the two negative divisors,
// 10 with a quotient of ones by a divisor above 1; and 3 flushes in a firing
// cycle and 3 in a result cycle.
// Run: make sim source/core_tiles/minor/core.toml BENCH=div_unit_tb
module div_unit_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int WIDTH_TRIALS = 32; // one for each BITS
    localparam int TRIALS = WIDTH_TRIALS + 2;
    localparam int CYCLES = 24000;

    function automatic int trial_bits(input int trial);
        return trial < WIDTH_TRIALS ? trial + 1 : 5;
    endfunction

    function automatic int trial_iterations(input int trial);
        return (32 + trial_bits(trial) - 1) / trial_bits(trial);
    endfunction

    // Dividend bits the firing cycle consumes: what the full iterations leave,
    // at most four.
    function automatic int trial_first(input int trial);
        int left;
        left = 32 - (trial_iterations(trial) - 1) * trial_bits(trial);
        return left < 4 ? left : 4;
    endfunction

    function automatic int trial_src_lat(input int trial);
        return trial < WIDTH_TRIALS ? (trial + 1) % 5 : 0;
    endfunction

    function automatic int trial_op_lat(input int trial);
        if (trial == WIDTH_TRIALS) begin
            return 18;
        end
        else if (trial > WIDTH_TRIALS) begin
            return 34;
        end
        return trial_iterations(trial) + 1 + (trial_src_lat(trial) > 1 ? trial_src_lat(trial) : 1);
    endfunction

    function automatic bit trial_bypass(input int trial);
        return trial % 2 == 0 || trial >= WIDTH_TRIALS;
    endfunction

    typedef struct packed {
        tag_t tag;
        word_t value;
        logic waited; // an operand came from a bus
        logic bypassed; // fired in its load operand's delivery cycle
        logic by_zero;
        logic overflow; // signed, the most negative number by -1
        logic fits; // signed, by -(2**FIRST - 1)
        logic exceeds; // signed, by -(2**FIRST)
        logic ones; // the quotient's magnitude is 2**n - 1, n >= 12
        logic prompt; // fired in the cycle after its push
        logic queued; // fired in the cycle after the previous result
        logic starved; // an operand came after the divider was idle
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
    int checked_by_zero [TRIALS];
    int checked_overflow [TRIALS];
    int checked_fits [TRIALS];
    int checked_exceeds [TRIALS];
    int checked_ones [TRIALS];
    int checked_prompt [TRIALS];
    int checked_queued [TRIALS];
    int checked_starved [TRIALS];
    int dropped [TRIALS];
    int dropped_firing [TRIALS]; // by a flush in their firing cycle
    int flushed_result [TRIALS]; // results in a flush cycle

    always #5 clk = !clk;

    always @(posedge clk) begin
        cycle <= cycle + 1;
    end

    function automatic word_t reference_divide(input divop_t operation, input word_t a, input word_t b);
        logic is_signed;
        is_signed = operation == DIV_SIGNED || operation == REM_SIGNED;
        if (b == 0) begin
            return (operation == DIV_SIGNED || operation == DIV_UNSIGNED) ? '1 : a;
        end
        if (is_signed && a == 32'h8000_0000 && b == '1) begin
            return operation == DIV_SIGNED ? a : '0;
        end
        case (operation)
            DIV_SIGNED: begin
                return word_t'($signed(a) / $signed(b));
            end

            DIV_UNSIGNED: begin
                return a / b;
            end

            REM_SIGNED: begin
                return word_t'($signed(a) % $signed(b));
            end

            default: begin
                return a % b;
            end
        endcase
    endfunction

    function automatic word_t interesting_word();
        word_t word;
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

            5: begin
                return $urandom();
            end

            default: begin
                word = $urandom() >> $urandom_range(31);
                return $urandom_range(1) == 0 ? word : -word;
            end
        endcase
    endfunction

    function automatic word_t magnitude(input word_t value, input logic is_signed);
        return is_signed && value[31] ? -value : value;
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int BITS = trial_bits(trial);
        localparam int OP_LAT = trial_op_lat(trial);
        localparam int SRC_LAT = trial_src_lat(trial);
        localparam bit BYPASS = trial_bypass(trial);
        localparam int DEPTH = 1; // operand queue entries
        localparam int RESULT_DELAY = trial_iterations(trial); // cycles from firing to result
        localparam int FIRST = trial_first(trial);

        logic flush = 1'b0;
        logic push = 1'b0;
        div_operation_t push_operation = '0;
        operand_t [1:0] push_operands = '0;
        result_t [BUS_COUNT-1:0] buses = '0;
        result_t load_result = '0;
        result_t result;

        div_unit #(
            .BITS(BITS),
            .OP_LAT(OP_LAT),
            .SRC_LAT(SRC_LAT),
            .ISSUE_LAT(OP_LAT),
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
        int last_result = 0;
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
                        flushed_result[trial] += int'(pending[index].result_cycle == cycle);
                        if (pending[index].result_cycle > cycle) begin
                            dropped_firing[trial] += int'(pending[index].fire_cycle == cycle);
                            pending.delete(index);
                            dropped[trial]++;
                        end
                    end
                    last_result = cycle;
                end
                if (push) begin
                    div_operation_t operation;
                    word_t values [2];
                    logic is_signed;
                    word_t quotient; // magnitude
                    int width; // of the divisor of a quotient of ones
                    int usable;
                    int load_cycle [2]; // delivery cycle of a load-bus operand, else -1
                    expected_t expected;
                    values[0] = interesting_word();
                    values[1] = $urandom_range(5) == 0 ? values[0] : interesting_word();
                    operation.tag = next_tag;
                    operation.op = divop_t'($urandom_range(3));
                    case ($urandom_range(11))
                        0: begin
                            values[0] = 32'h8000_0000;
                            values[1] = '1;
                        end

                        1: begin
                            operation.op = $urandom_range(1) == 0 ? DIV_SIGNED : REM_SIGNED;
                            values[0] = $urandom();
                            values[1] = -((word_t'(1) << FIRST) - word_t'($urandom_range(1)));
                        end

                        2: begin
                            width = $urandom_range(20, 2);
                            values[1] = (word_t'(1) << (width - 1)) | ($urandom() >> (33 - width));
                            values[0] = values[1] * (32'hFFFF_FFFF >> $urandom_range(20, width)) + $urandom() % values[1];
                        end

                        default: begin
                        end
                    endcase
                    expected.value = reference_divide(operation.op, values[0], values[1]);
                    expected.tag = operation.tag;
                    expected.waited = 1'b0;
                    usable = cycle + 1;
                    for (int source = 0; source < 2; source++) begin
                        delivery_t delivery;
                        logic waits;
                        delivery.cycle = cycle + $urandom_range($urandom_range(3) == 0 ? RESULT_DELAY + 4 : 4, 1);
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
                    expected.fire_cycle = usable > last_result + 1 ? usable : last_result + 1;
                    expected.result_cycle = expected.fire_cycle + RESULT_DELAY;
                    expected.bypassed = load_cycle[0] == expected.fire_cycle || load_cycle[1] == expected.fire_cycle;
                    expected.by_zero = values[1] == '0;
                    is_signed = operation.op == DIV_SIGNED || operation.op == REM_SIGNED;
                    expected.overflow = is_signed && values[0] == 32'h8000_0000 && values[1] == '1;
                    expected.fits = is_signed && values[1] == -((word_t'(1) << FIRST) - 32'd1);
                    expected.exceeds = is_signed && values[1] == -(word_t'(1) << FIRST);
                    quotient = values[1] == '0 ? '0 :
                        magnitude(values[0], is_signed) / magnitude(values[1], is_signed);
                    expected.ones = magnitude(values[1], is_signed) > 32'd1 && quotient >= 32'hFFF &&
                        (quotient & (quotient + 32'd1)) == '0;
                    expected.prompt = expected.fire_cycle == cycle + 1;
                    expected.queued = !expected.prompt && expected.fire_cycle == last_result + 1;
                    expected.starved = expected.fire_cycle > cycle + 1 && expected.fire_cycle > last_result + 1;
                    push_operation = operation;
                    if (!flush) begin
                        pending.push_back(expected);
                        last_result = expected.result_cycle;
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
                            $error("div_unit_tb: trial %0d cycle %0d: result %0d tag %0d/%0d value %h/%h", trial, cycle,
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
                        checked_by_zero[trial] += int'(pending[index].by_zero);
                        checked_overflow[trial] += int'(pending[index].overflow);
                        checked_fits[trial] += int'(pending[index].fits);
                        checked_exceeds[trial] += int'(pending[index].exceeds);
                        checked_ones[trial] += int'(pending[index].ones);
                        checked_prompt[trial] += int'(pending[index].prompt);
                        checked_queued[trial] += int'(pending[index].queued);
                        checked_starved[trial] += int'(pending[index].starved);
                        pending.delete(index);
                    end
                    else if (pending[index].result_cycle < cycle) begin
                        $error("div_unit_tb: trial %0d cycle %0d: tag %0d never produced its result", trial, cycle,
                            pending[index].tag);
                        errors++;
                        pending.delete(index);
                    end
                end
                if (result.valid !== 1'b0 && !found) begin
                    $error("div_unit_tb: trial %0d cycle %0d: unexpected result for tag %0d", trial, cycle, result.tag);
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
            $display("div_unit_tb: BITS %0d OP_LAT %0d: %0d results checked, %0d with a bus operand, %0d bypassed, %0d dropped by flush",
                trial_bits(trial), trial_op_lat(trial), checked[trial], checked_waited[trial], checked_bypassed[trial],
                dropped[trial]);
            $display("div_unit_tb:     %0d by zero, %0d overflows, %0d fired after their push, %0d after a result, %0d starved",
                checked_by_zero[trial], checked_overflow[trial], checked_prompt[trial], checked_queued[trial],
                checked_starved[trial]);
            $display("div_unit_tb:     %0d by -(2**FIRST - 1), %0d by -(2**FIRST), %0d quotients of ones, %0d flushed as they fired, %0d results beside a flush",
                checked_fits[trial], checked_exceeds[trial], checked_ones[trial], dropped_firing[trial], flushed_result[trial]);
            if (checked[trial] < CYCLES / (trial_iterations(trial) + 8) / 2 || 5 * checked_waited[trial] < checked[trial] ||
                    (trial_bypass(trial) && checked_bypassed[trial] < 10) || checked_by_zero[trial] < 10 ||
                    checked_overflow[trial] < 5 || checked_prompt[trial] < 10 || checked_queued[trial] < 10 ||
                    checked_starved[trial] < 10 || checked_fits[trial] < 5 || checked_exceeds[trial] < 5 ||
                    checked_ones[trial] < 10 || dropped_firing[trial] < 3 || flushed_result[trial] < 3) begin
                $error("div_unit_tb: trial %0d: coverage too low", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "div_unit_tb: %0d errors", errors);
        end
        $display("div_unit_tb: PASS");
        $finish;
    end
endmodule
