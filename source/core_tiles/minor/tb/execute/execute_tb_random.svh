// random case of execute_tb: RANDOM_LEAST or more straight-line programs of
// RANDOM_LENGTH micro-ops with forward branches and jumps, every record
// checked against the reference model. Micro-ops: ALU register and
// immediate forms, LUI, AUIPC, with M the four multiplies and the four divides,
// loads and stores of every size (mostly through BASE_REGISTER, an address
// inside the bench RAM; some through any register, which faults or aliases),
// branches and JAL with random correct, wrong-target or missing predictions,
// mscratch CSR accesses, FENCE, FENCE.I, ECALL and illegal micro-ops, with
// and without a functional unit. Each program draws its D-cache latency (1-4),
// request_ready drop rate, front-end gap rate and, for every other program, an
// interrupt cycle. Half the programs keep the offsets from BASE_REGISTER below
// 16, so stores and loads of the same word meet often and exercise
// store-to-load forwarding. Up to RANDOM_MOST programs run until together they
// have committed BESIDE_GOAL loads in the cycle memory_result carries another
// load and WITHOUT_GOAL loads whose value it never carries. At least one of each
// must occur, the first kind only with HOLDS_LOADS.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
localparam int RANDOM_LEAST = 32;
localparam int RANDOM_MOST = 160;
localparam int RANDOM_LENGTH = 400;
localparam int BESIDE_GOAL = 20;
localparam int WITHOUT_GOAL = 4;
// A unit can hold a load that has its result until another load's result comes.
// In cycles from that unit's issue, two loads issue at 1 and 2 and enter the
// memory unit MEM_OP_LAT later, and each result comes a cycle after its entry.
// Where no unit takes that long, the meeting depends on how commits queue up.
localparam int LONGEST_OP_LAT = larger(INT_OP_LAT, M_EXTENSION ? larger(MUL_OP_LAT, DIV_OP_LAT) : 1);
localparam bit HOLDS_LOADS = LONGEST_OP_LAT >= MEM_OP_LAT + 3;
int offset_range = 255; // largest load and store offset

function automatic int pick_register();
    return $urandom_range(HANDLER_CAUSE - 1, 1);
endfunction

function automatic uop_t random_uop(input int index, input int length);
    int choice;
    int rd;
    int rs1;
    int rs2;
    word_t offset;
    aluop_t operations [10];
    access_size_t size;
    operations = '{ALU_SLL, ALU_SRL, ALU_SRA, ALU_ADD, ALU_SUB, ALU_AND, ALU_OR, ALU_XOR, ALU_SLT, ALU_SLTU};
    choice = $urandom_range(99);
    rd = pick_register();
    rs1 = $urandom_range(3) == 0 ? 0 : pick_register();
    rs2 = $urandom_range(3) == 0 ? 0 : pick_register();
    if (choice < 25) begin
        return alu_rr(operations[$urandom_range(9)], rd, rs1, rs2);
    end
    else if (choice < 40) begin
        return alu_ri(operations[$urandom_range(9)], rd, rs1, word_t'($signed(12'($urandom()))));
    end
    else if (choice < 43) begin
        return lui(rd, {20'($urandom()), 12'b0});
    end
    else if (choice < 45) begin
        return auipc(rd, {20'($urandom()), 12'b0});
    end
    else if (choice < 52 && M_EXTENSION) begin
        return multiply(mulop_t'($urandom_range(3)), rd, rs1, rs2);
    end
    else if (choice < 56 && M_EXTENSION) begin
        return divide(divop_t'($urandom_range(3)), rd, rs1, rs2);
    end
    else if (choice >= 56 && choice < 76) begin
        size = access_size_t'($urandom_range(2));
        offset = word_t'($urandom_range(offset_range)) & (size == ACCESS_WORD ? ~32'd3 :
            size == ACCESS_HALF ? ~32'd1 : '1);
        if ($urandom_range(19) == 0) begin
            offset = word_t'($urandom_range(offset_range));
        end
        if ($urandom_range(9) != 0) begin
            rs1 = BASE_REGISTER;
        end
        if ($urandom_range(1) == 0) begin
            return load(size, 1'($urandom_range(1)), rd, rs1, offset);
        end
        return store(size, rs2, rs1, offset);
    end
    else if (choice >= 76 && choice < 88 && index + 5 < length) begin
        offset = word_t'(4 * $urandom_range(5, 1));
        if ($urandom_range(3) == 0) begin
            return jal($urandom_range(1) == 0 ? 0 : rd, offset);
        end
        return cond_branch(branch_condition_t'($urandom_range(1) == 0 ? $urandom_range(1) : $urandom_range(7, 4)), rs1,
            rs2, offset);
    end
    else if (choice >= 76 && choice < 93) begin
        return csr(csr_op_t'($urandom_range(2)), $urandom_range(1) == 0 ? 0 : rd, ADDRESS_MSCRATCH, rs1);
    end
    else if (choice >= 93 && choice < 95) begin
        return no_cost($urandom_range(1) == 0 ? KIND_FENCE : KIND_FENCE_I);
    end
    else if (choice == 95) begin
        return no_cost(KIND_ECALL);
    end
    else if (choice == 96) begin
        uop_t op;
        op = illegal($urandom());
        op.no_cost = $urandom_range(1) == 0;
        return op;
    end
    return alu_ri(ALU_ADD, rd, rs1, word_t'($urandom_range(15)));
endfunction

task automatic run_random();
    int beside;
    int without;
    int dropped;
    int dropped_together;
    int program_index;
    beside = 0;
    without = 0;
    dropped = 0;
    dropped_together = 0;
    program_index = 0;
    while (program_index < RANDOM_LEAST ||
            (program_index < RANDOM_MOST && (beside < BESIDE_GOAL || without < WITHOUT_GOAL))) begin
        uop_t op;
        clear_program();
        place_handler();
        offset_range = program_index % 4 < 2 ? 15 : 255;
        place(pc_at(0), lui(BASE_REGISTER, 32'h0000_0400));
        for (int i = 1; i < RANDOM_LENGTH; i++) begin
            op = random_uop(i, RANDOM_LENGTH);
            place(pc_at(i), op);
            if ((op.kind == KIND_BRANCH || op.kind == KIND_JAL) && $urandom_range(9) < 7) begin
                predicted_target[pc_at(i)] = $urandom_range(3) == 0 ? pc_at(i) + 32'd8 : pc_at(i) + op.imm;
            end
        end
        mem_latency = $urandom_range(4, 1);
        ready_drop_percent = $urandom_range(3) == 0 ? 0 : $urandom_range(40);
        gap_percent = $urandom_range(3) == 0 ? 0 : $urandom_range(40);
        start_program();
        if (program_index % 2 == 1) begin
            irq_level_at = cycle + $urandom_range(RANDOM_LENGTH * 3, 20);
        end
        run_until(pc_at(RANDOM_LENGTH), $sformatf("random program %0d", program_index));
        beside += pops_beside_result;
        without += pops_without_result;
        dropped += squashed_drops;
        dropped_together += bulk_drops;
        program_index++;
    end
    $display("execute_tb: random programs: %0d loads committed beside another load's result, %0d without a result, %0d squashed accesses dropped (%0d cycles with two or more), in %0d programs",
        beside, without, dropped, dropped_together, program_index);
    if (beside == 0 && !HOLDS_LOADS) begin
        $display("SKIP execute_tb random, a load committed beside another load's result: needs a unit whose latency is at least MEM_OP_LAT + 3");
    end
    if (without == 0 || (beside == 0 && HOLDS_LOADS) || dropped == 0) begin
        $error("execute_tb: the random programs lack load-result or squash coverage: expected at least one of each");
        errors++;
    end
endtask
