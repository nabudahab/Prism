`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"

// int_unit in two trials, one DUT each: BYPASS 0 and 1.
// Stimulus, drawn on the falling edge: ALU operations (every aluop_t,
// operand A from rs1, pc or zero, B from rs2 or imm), conditional branches of
// every condition, JAL and JALR at random pcs, compressed or not, with no,
// correct or wrong taken predictions. Each source operand is either ready at
// push or waits on a producer tag that a bus carries 1-4 cycles after the
// push: the load bus (load_result and buses[FU_MEM_INDEX], one delivery per
// cycle) or another unit's bus. The bench pushes while the operand queue has room
// and flushes in one cycle of 40.
// Properties: each operation drives result in exactly its expected cycle,
// max(push + 1, previous firing + 1, each waiting operand's usable cycle),
// where an operand is usable in its delivery cycle on the load bus with
// BYPASS and in the cycle after its delivery otherwise, with its tag and
// value (the ALU result, or the link address pc + 2 or pc + 4 for JAL and
// JALR), and outcome gives the next pc, taken (next pc differs from the
// sequential pc) and gem5's tryToBranch reason; a flush drops every
// operation whose result cycle is after the flush cycle. Each trial must
// check at least 1500 results, 300 of them with a bus-captured operand, and
// with BYPASS 100 that fired in their load operand's delivery cycle.
// Run: make sim source/core_tiles/minor/core.toml BENCH=int_unit_tb
module int_unit_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int TRIALS = 2;
    localparam bit BYPASSES [TRIALS] = '{1'b0, 1'b1};
    localparam int CYCLES = 8000;
    localparam int DEPTH = INT_OP_LAT; // operand queue entries

    typedef struct packed {
        tag_t tag;
        logic check_value; // branches drive an unused value
        word_t value;
        branch_outcome_t outcome;
        logic waited; // an operand came from a bus
        logic bypassed; // fired in its load operand's delivery cycle
        int push_cycle;
        int fire_cycle;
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

    // The address after an instruction of the given size.
    function automatic word_t after(input word_t pc, input logic compressed);
        return pc + (compressed ? 32'd2 : 32'd4);
    endfunction

    function automatic word_t reference_alu(input aluop_t operation, input word_t a, input word_t b);
        case (operation)
            ALU_SLL: begin
                return a << b[4:0];
            end

            ALU_SRL: begin
                return a >> b[4:0];
            end

            ALU_SRA: begin
                return word_t'($signed(a) >>> b[4:0]);
            end

            ALU_SUB: begin
                return a - b;
            end

            ALU_AND: begin
                return a & b;
            end

            ALU_OR: begin
                return a | b;
            end

            ALU_XOR: begin
                return a ^ b;
            end

            ALU_SLT: begin
                return {31'b0, $signed(a) < $signed(b)};
            end

            ALU_SLTU: begin
                return {31'b0, a < b};
            end

            default: begin
                return a + b;
            end
        endcase
    endfunction

    function automatic logic reference_condition(input branch_condition_t condition, input word_t a, input word_t b);
        case (condition)
            CONDITION_EQ: begin
                return a == b;
            end

            CONDITION_NE: begin
                return a != b;
            end

            CONDITION_LT: begin
                return $signed(a) < $signed(b);
            end

            CONDITION_GE: begin
                return $signed(a) >= $signed(b);
            end

            CONDITION_LTU: begin
                return a < b;
            end

            default: begin
                return a >= b;
            end
        endcase
    endfunction

    function automatic word_t interesting_word();
        case ($urandom_range(5))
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
                return word_t'($urandom_range(40));
            end

            default: begin
                return $urandom();
            end
        endcase
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam bit BYPASS = BYPASSES[trial];

        logic flush = 1'b0;
        logic push = 1'b0;
        int_operation_t push_operation = '0;
        operand_t [1:0] push_operands = '0;
        result_t [BUS_COUNT-1:0] buses = '0;
        result_t load_result = '0;
        result_t result;
        branch_outcome_t outcome;

        int_unit #(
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
            .bypass_cache_valid(1'b0),
            .bypass_cache_live(1'b0),
            .bypass_cache_tag('0),
            .bypass_cache_value('0),
            .bypass_owed_value('0),
            .bypass_owed_valid(1'b0),
            .bypass_owed_tag('0),
            .result(result),
            .outcome(outcome),
            .outcome_has_branch(),
            .outcome_changes()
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
                        if (pending[index].fire_cycle > cycle) begin
                            pending.delete(index);
                            dropped[trial]++;
                        end
                    end
                    last_fire = cycle;
                end
                if (push) begin
                    int_operation_t operation;
                    word_t values [2];
                    word_t next_pc;
                    int usable;
                    int load_cycle [2]; // delivery cycle of a load-bus operand, else -1
                    expected_t expected;
                    operation = '0;
                    operation.tag = next_tag;
                    operation.pc = {31'($urandom()), 1'b0};
                    operation.compressed = 1'($urandom_range(1));
                    operation.imm = word_t'($signed(12'($urandom())));
                    operation.alu_op = aluop_t'(0);
                    values[0] = interesting_word();
                    values[1] = $urandom_range(3) == 0 ? values[0] : interesting_word();
                    case ($urandom_range(7))
                        0, 1, 2, 3: begin
                            aluop_t operations [10];
                            operations = '{ALU_SLL, ALU_SRL, ALU_SRA, ALU_ADD, ALU_SUB, ALU_AND, ALU_OR, ALU_XOR, ALU_SLT,
                                ALU_SLTU};
                            operation.kind = KIND_ALU;
                            operation.alu_op = operations[$urandom_range(9)];
                            operation.alu_a = alu_a_select_t'($urandom_range(2));
                            operation.alu_b_imm = 1'($urandom_range(1));
                        end

                        4, 5: begin
                            operation.kind = KIND_BRANCH;
                            operation.condition = branch_condition_t'($urandom_range(1) == 0 ? $urandom_range(1) :
                                $urandom_range(7, 4));
                            operation.imm = {operation.imm[31:1], 1'b0};
                        end

                        6: begin
                            operation.kind = KIND_JAL;
                            operation.imm = {operation.imm[31:1], 1'b0};
                        end

                        default: begin
                            operation.kind = KIND_JALR;
                            // JALR always adds rs1 and the immediate, regardless of ALU controls.
                            operation.alu_op = ALU_SUB;
                            operation.alu_a = A_PC;
                        end
                    endcase
                    case (operation.kind)
                        KIND_BRANCH: begin
                            next_pc = reference_condition(operation.condition, values[0], values[1]) ?
                                operation.pc + operation.imm : after(operation.pc, operation.compressed);
                        end

                        KIND_JAL: begin
                            next_pc = operation.pc + operation.imm;
                        end

                        KIND_JALR: begin
                            next_pc = (values[0] + operation.imm) & ~32'd1;
                        end

                        default: begin
                            next_pc = after(operation.pc, operation.compressed);
                        end
                    endcase
                    operation.predicted_taken = 1'($urandom_range(1));
                    operation.predicted_target = $urandom_range(1) == 0 ? next_pc : $urandom();
                    expected = '0;
                    expected.tag = operation.tag;
                    expected.check_value = operation.kind != KIND_BRANCH;
                    if (operation.kind == KIND_JAL || operation.kind == KIND_JALR) begin
                        expected.value = after(operation.pc, operation.compressed);
                    end
                    else begin
                        expected.value = reference_alu(operation.alu_op,
                            operation.alu_a == A_PC ? operation.pc : operation.alu_a == A_ZERO ? '0 : values[0],
                            operation.alu_b_imm ? operation.imm : values[1]);
                    end
                    expected.outcome.next_pc = next_pc;
                    expected.outcome.taken = next_pc != after(operation.pc, operation.compressed);
                    if (operation.predicted_taken) begin
                        expected.outcome.reason = !expected.outcome.taken ? BRANCH_BAD_PREDICTION :
                            operation.predicted_target == next_pc ? BRANCH_CORRECT : BRANCH_BAD_TARGET;
                    end
                    else begin
                        expected.outcome.reason = expected.outcome.taken ? BRANCH_UNPREDICTED : BRANCH_NONE;
                    end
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
                    if (pending[index].fire_cycle == cycle) begin
                        found = 1'b1;
                        if (result.valid !== 1'b1 || result.tag !== pending[index].tag ||
                                (pending[index].check_value && result.value !== pending[index].value) ||
                                outcome !== pending[index].outcome) begin
                            $error("int_unit_tb: trial %0d cycle %0d: result %0d tag %0d/%0d value %h/%h next_pc %h/%h taken %0d/%0d reason %0d/%0d",
                                trial, cycle, result.valid, result.tag, pending[index].tag, result.value, pending[index].value,
                                outcome.next_pc, pending[index].outcome.next_pc, outcome.taken,
                                pending[index].outcome.taken, outcome.reason, pending[index].outcome.reason);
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
                    else if (pending[index].fire_cycle < cycle) begin
                        $error("int_unit_tb: trial %0d cycle %0d: tag %0d never produced its result", trial, cycle,
                            pending[index].tag);
                        errors++;
                        pending.delete(index);
                    end
                end
                if (result.valid !== 1'b0 && !found) begin
                    $error("int_unit_tb: trial %0d cycle %0d: unexpected result for tag %0d", trial, cycle, result.tag);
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
            $display("int_unit_tb: trial %0d: %0d results checked, %0d with a bus operand, %0d bypassed, %0d dropped by flush",
                trial, checked[trial], checked_waited[trial], checked_bypassed[trial], dropped[trial]);
            if (checked[trial] < 1500 || checked_waited[trial] < 300 ||
                    (BYPASSES[trial] && checked_bypassed[trial] < 100)) begin
                $error("int_unit_tb: trial %0d: coverage too low", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "int_unit_tb: %0d errors", errors);
        end
        $display("int_unit_tb: PASS");
        $finish;
    end
endmodule
