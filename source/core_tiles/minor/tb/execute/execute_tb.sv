`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "execute_timing_model.sv"

// execute between bench models of the front end, the memory unit and the
// system unit, with a reference model that checks every commit record. A case
// places micro-ops in program_memory, sets the knobs, and starts and runs
// programs; its file execute_tb_<case>.svh gives the programs and the checks:
//   timelines: worked timelines with the supplied core.toml timing.
//   system: traps, serialize-after, MRET, interrupts, WFI, fences, a full
//     in-flight queue, a CSR write beside a store that commits or traps.
//   tag_reuse: a FENCE and a load that issue as a full in-flight queue's
//     oldest micro-ops retire.
//   access_wait: a store that waits for the youngest of two source writers.
//   tag_wrap: two writers of one register on either side of the tag wrap.
//   window: every issue and commit cycle around a redirect whose wrong path
//     holds units, against execute_timing_model.
//   commit_bus: an ADD and a DIVU that have issued and wait for a load whose
//     value appears only at its commit.
//   random: random micro-op streams with random memory latency, backpressure,
//     front-end gaps, predictions and interrupts.
// The cases run one after the other on one execute, which every program
// resets, and hold for every parameter set execute accepts. One that does not
// apply to a parameter set prints a line beginning SKIP with the reason.
//
// One 10 ns clock between three bench models:
// - Front end: fetches micro-ops from program_memory in groups of
//   EXECUTE_INPUT_WIDTH, sends a group in the cycle after can_reserve, follows
//   bench-set taken predictions, and restarts FRONT_DELAY cycles after a
//   stream-changing branch (so a redirect committed in cycle c delivers its
//   target group in c + 1 + FRONT_DELAY, as gem5's front end does). A pc in
//   arrive_at starts a group that arrives no earlier than the given number
//   of cycles after the program's first group.
// - Memory: the lsq contract with a mem_latency-cycle cache (result in the
//   cycle before the response), accesses started in order, one a cycle, loads
//   held behind older uncommitted stores, stores completing at once,
//   store-buffer forwarding for words stored in the last mem_latency + 1
//   cycles, misaligned and out-of-range faults, optional random request_ready
//   backpressure. memory_result carries one load a cycle, each at most once
//   and no later than its pop: the oldest access first when it completed
//   without its result, then the cache's load, then the oldest forwarded
//   load. A forwarded load popped in the cycle it is placed, through
//   memory_immediate or as a queue head that waited for a store, drives none.
//   memory_immediate answers the access memory_request presents whether or
//   not its valid is high, as the lsq does. A request that
//   memory_request_first places before this cycle's response pop still sees a
//   popped store, and a squashed one behind the first memory_request_drop, and
//   is sent a cycle later; otherwise the pop comes first.
//   memory_idle is always high. Finished wrong-stream accesses ahead of
//   memory_response, at most LSQ_TRANSFERS, are counted on memory_squashed;
//   memory_drop removes them, and a pop is legal only with all of them dropped.
// - System: mscratch, mtvec, mepc, mcause, mtval and mstatus.MIE; CSR access
//   (illegal address traps with cause 2), ECALL and EBREAK (mtval 0), MRET, WFI
//   (suspend, or halt when terminal_wfi), FENCE and FENCE.I done after
//   FENCE_DELAY cycles of a held request, an interrupt level gated by MIE. As
//   the system unit does, the response answers the presented request whether or
//   not system_request.valid is high; valid only commits it.
// A reference model executes the same micro-ops in program order and every
// commit record is compared with it (pc, instruction, pc_after, trap and
// cause, the register write in both directions, memory fields); an
// interrupt record makes the model take the interrupt at the same point.
// retire_count is checked against the records, and retired_before against the
// retirements that commit with a system micro-op's request. can_reserve is low
// in the cycle an interrupt is taken if the input buffer is full, because issue
// takes nothing from it in that cycle. Every micro-op carries a distinct
// instruction word.
// Run: make sim source/core_tiles/minor/core.toml BENCH=execute_tb
module execute_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int WIDTH = EXECUTE_INPUT_WIDTH;
    localparam int RETIRE_W = $clog2(COMMIT_LIMIT + 1);
    localparam int FRONT_DELAY = 4;
    localparam word_t PROGRAM_BASE = 32'h0000_1000;
    localparam word_t HANDLER_BASE = 32'h0000_2000;
    localparam word_t HANDLER_MRET = HANDLER_BASE + 32'd24;
    localparam int RAM_WORDS = 1024;
    localparam word_t FAULT_BASE = 32'h0001_0000; // accesses at or above fault
    localparam int LSQ_CAPACITY = LSQ_REQUESTS + LSQ_TRANSFERS;
    localparam int FORWARD_SLOTS = 8;
    localparam int FENCE_DELAY = 2;
    localparam int BASE_REGISTER = REGISTER_COUNT - 1; // the random programs' data base
    localparam int HANDLER_PC = REGISTER_COUNT - 2; // the trap handler's registers
    localparam int HANDLER_CAUSE = REGISTER_COUNT - 3;
    localparam int RANDOM_SEED = 32'd20261211;
    localparam logic [7:0] INTERRUPT_CAUSE = 8'd11; // machine external interrupt
    localparam string CASES [8] = '{"timelines", "system", "tag_reuse", "access_wait", "tag_wrap", "window",
        "commit_bus", "random"};
    localparam csridx_t ADDRESS_MSTATUS = 12'h300;
    localparam csridx_t ADDRESS_MTVEC = 12'h305;
    localparam csridx_t ADDRESS_MSCRATCH = 12'h340;
    localparam csridx_t ADDRESS_MEPC = 12'h341;
    localparam csridx_t ADDRESS_MCAUSE = 12'h342;
    localparam csridx_t ADDRESS_MTVAL = 12'h343;
    localparam csridx_t ADDRESS_MCYCLE = 12'hB00;
    localparam csridx_t ADDRESS_CYCLE = 12'hC00; // read-only, as is mhartid
    localparam csridx_t ADDRESS_MHARTID = 12'hF14;

    // Widths, buffer, units and latencies are those of the supplied core.toml,
    // for which the cycle numbers of timelines and window were computed.
    localparam bit SUPPLIED_TIMING = M_EXTENSION && EXECUTE_INPUT_WIDTH == 2 &&
        EXECUTE_INPUT_BUFFER == 7 && ISSUE_LIMIT == 2 && MEM_ISSUE_LIMIT == 1 && LSQ_CAPACITY == 3 &&
        INT_UNITS == 2 && INT_OP_LAT == 3 && INT_SRC_LAT == 2 &&
        MUL_UNITS == 1 && MUL_OP_LAT == 3 && MUL_SRC_LAT == 0 &&
        DIV_OP_LAT == 9 && DIV_ISSUE_LAT == 9 && DIV_SRC_LAT == 0 && DIV_CYCLES == 8 &&
        MEM_OP_LAT == 1 && MEM_SRC_LAT == 1 && MEM_EXTRA_ASSUMED_LAT == 2;

    logic clk = 1'b0;
    logic n_rst = 1'b0;
    int cycle = 0;
    int errors = 0;
    string running_case = "";
    int records_checked = 0; // in the running case
    string skip_reason; // why the running case does not apply; empty if it does

    always #5 clk = !clk;

    always_ff @(posedge clk) begin
        cycle <= cycle + 1;
    end

    uop_group_t group_in;
    logic can_reserve;
    branch_t branch;
    stream_t stream;
    memory_fire_t memory_request;
    logic memory_request_first;
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_request_drop;
    logic memory_request_ready;
    memory_response_t memory_response;
    memory_response_t memory_immediate;
    logic memory_commit;
    logic memory_discard;
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_squashed;
    logic [$clog2(LSQ_TRANSFERS+1)-1:0] memory_drop;
    result_t memory_result;
    logic head_valid;
    tag_t head_tag;
    logic memory_idle;
    system_request_t system_request;
    logic [RETIRE_W-1:0] retired_before;
    system_response_t system_response;
    trap_request_t trap;
    word_t trap_target;
    logic interrupt_pending;
    logic [7:0] interrupt_cause;
    logic wake_pending;
    logic [RETIRE_W-1:0] retire_count;
    commit_record_t [COMMIT_LIMIT-1:0] commits;

    execute dut (
        .clk(clk),
        .n_rst(n_rst),
        .group_in(group_in),
        .can_reserve(can_reserve),
        .branch(branch),
        .stream(stream),
        .memory_request(memory_request),
        .memory_request_first(memory_request_first),
        .memory_request_drop(memory_request_drop),
        .memory_request_ready(memory_request_ready),
        .memory_response(memory_response),
        .memory_immediate(memory_immediate),
        .memory_commit(memory_commit),
        .memory_discard(memory_discard),
        .memory_squashed(memory_squashed),
        .memory_drop(memory_drop),
        .memory_response_commit(),
        .memory_response_discard(),
        .memory_result(memory_result),
        .memory_bypass_cache_valid(1'b0),
        .memory_bypass_cache_live(1'b0),
        .memory_bypass_cache_tag('0),
        .memory_bypass_cache_value('0),
        .memory_bypass_owed_value('0),
        .memory_bypass_owed_valid(1'b0),
        .memory_bypass_owed_tag('0),
        .head_valid(head_valid),
        .head_tag(head_tag),
        .memory_idle(memory_idle),
        .system_request(system_request),
        .retired_before(retired_before),
        .system_response(system_response),
        .trap(trap),
        .trap_target(trap_target),
        .interrupt_pending(interrupt_pending),
        .interrupt_cause(interrupt_cause),
        .wake_pending(wake_pending),
        .retire_count(retire_count),
        .commits(commits)
    );

    // Program, predictions and per-test knobs.
    uop_t program_memory [word_t];
    word_t predicted_target [word_t]; // present: the front end predicts taken
    int arrive_at [word_t]; // present: a group starts here, no earlier than this many cycles after the first
    int mem_latency = 2;
    int ready_drop_percent = 0; // cycles with memory_request_ready forced low
    int gap_percent = 0; // cycles in which the front end sends nothing
    logic terminal_wfi = 1'b0;
    logic irq_level; // interrupt level, gated by mstatus.MIE
    logic irq_wake; // wake_pending without interrupt_pending
    int irq_level_at = -1; // cycle that raises irq_level
    int irq_wake_at = -1; // cycle that raises irq_wake

    function automatic word_t pc_at(input int index);
        return PROGRAM_BASE + word_t'(4 * index);
    endfunction

    // Micro-op builders. Every micro-op is 4 bytes. The tests call them from
    // hundreds of places, and no_inline_task saves the build from compiling a
    // copy at each.
    function automatic uop_t base_uop(input uop_kind_t kind, input fu_class_t unit);
        /* verilator no_inline_task */
        uop_t op;
        op = '0;
        op.valid = 1'b1;
        op.kind = kind;
        op.fu_class = unit;
        op.alu_op = ALU_ADD;
        op.alu_a = A_RS1;
        return op;
    endfunction

    function automatic uop_t alu_rr(input aluop_t operation, input int rd, input int rs1, input int rs2);
        /* verilator no_inline_task */
        uop_t op;
        op = base_uop(KIND_ALU, FU_INT);
        op.alu_op = operation;
        op.rd = regidx_t'(rd);
        op.write_rd = rd != 0;
        op.rs1 = regidx_t'(rs1);
        op.read_rs1 = rs1 != 0;
        op.rs2 = regidx_t'(rs2);
        op.read_rs2 = rs2 != 0;
        return op;
    endfunction

    function automatic uop_t alu_ri(input aluop_t operation, input int rd, input int rs1, input word_t imm);
        /* verilator no_inline_task */
        uop_t op;
        op = base_uop(KIND_ALU, FU_INT);
        op.alu_op = operation;
        op.alu_b_imm = 1'b1;
        op.imm = imm;
        op.rd = regidx_t'(rd);
        op.write_rd = rd != 0;
        op.rs1 = regidx_t'(rs1);
        op.read_rs1 = rs1 != 0;
        return op;
    endfunction

    function automatic uop_t lui(input int rd, input word_t imm);
        uop_t op;
        op = alu_ri(ALU_ADD, rd, 0, imm);
        op.alu_a = A_ZERO;
        return op;
    endfunction

    function automatic uop_t auipc(input int rd, input word_t imm);
        uop_t op;
        op = alu_ri(ALU_ADD, rd, 0, imm);
        op.alu_a = A_PC;
        return op;
    endfunction

    function automatic uop_t cond_branch(input branch_condition_t condition, input int rs1, input int rs2,
            input word_t offset);
        /* verilator no_inline_task */
        uop_t op;
        op = base_uop(KIND_BRANCH, FU_INT);
        op.condition = condition;
        op.imm = offset;
        op.rs1 = regidx_t'(rs1);
        op.read_rs1 = rs1 != 0;
        op.rs2 = regidx_t'(rs2);
        op.read_rs2 = rs2 != 0;
        return op;
    endfunction

    function automatic uop_t jal(input int rd, input word_t offset);
        uop_t op;
        op = base_uop(KIND_JAL, FU_INT);
        op.imm = offset;
        op.rd = regidx_t'(rd);
        op.write_rd = rd != 0;
        op.is_call = rd == 1;
        return op;
    endfunction

    function automatic uop_t jalr(input int rd, input int rs1, input word_t imm);
        uop_t op;
        op = base_uop(KIND_JALR, FU_INT);
        op.imm = imm;
        op.rd = regidx_t'(rd);
        op.write_rd = rd != 0;
        op.rs1 = regidx_t'(rs1);
        op.read_rs1 = rs1 != 0;
        return op;
    endfunction

    function automatic uop_t multiply(input mulop_t operation, input int rd, input int rs1, input int rs2);
        /* verilator no_inline_task */
        uop_t op;
        op = alu_rr(ALU_ADD, rd, rs1, rs2);
        op.kind = KIND_MUL;
        op.fu_class = FU_MUL;
        op.mul_op = operation;
        return op;
    endfunction

    function automatic uop_t divide(input divop_t operation, input int rd, input int rs1, input int rs2);
        /* verilator no_inline_task */
        uop_t op;
        op = alu_rr(ALU_ADD, rd, rs1, rs2);
        op.kind = KIND_DIV;
        op.fu_class = FU_DIV;
        op.div_op = operation;
        return op;
    endfunction

    function automatic uop_t load(input access_size_t size, input logic unsigned_load, input int rd, input int rs1,
            input word_t offset);
        /* verilator no_inline_task */
        uop_t op;
        op = alu_ri(ALU_ADD, rd, rs1, offset);
        op.kind = KIND_LOAD;
        op.fu_class = FU_MEM;
        op.size = size;
        op.load_unsigned = unsigned_load;
        return op;
    endfunction

    function automatic uop_t store(input access_size_t size, input int rs2, input int rs1, input word_t offset);
        /* verilator no_inline_task */
        uop_t op;
        op = alu_ri(ALU_ADD, 0, rs1, offset);
        op.kind = KIND_STORE;
        op.fu_class = FU_MEM;
        op.size = size;
        op.rs2 = regidx_t'(rs2);
        op.read_rs2 = rs2 != 0;
        return op;
    endfunction

    function automatic uop_t no_cost(input uop_kind_t kind);
        /* verilator no_inline_task */
        uop_t op;
        op = base_uop(kind, FU_MISC);
        op.no_cost = 1'b1;
        op.serialize_after = kind != KIND_FENCE;
        return op;
    endfunction

    // csrrw/csrrs/csrrc rd, address, rs1
    function automatic uop_t csr(input csr_op_t operation, input int rd, input csridx_t address, input int rs1);
        /* verilator no_inline_task */
        uop_t op;
        op = no_cost(KIND_CSR);
        op.csr_op = operation;
        op.csr_address = address;
        op.rd = regidx_t'(rd);
        op.write_rd = rd != 0;
        op.csr_read = operation != CSR_WRITE || rd != 0;
        op.rs1 = regidx_t'(rs1);
        op.read_rs1 = rs1 != 0;
        op.csr_write = operation == CSR_WRITE || rs1 != 0;
        return op;
    endfunction

    function automatic uop_t mret();
        /* verilator no_inline_task */
        uop_t op;
        op = base_uop(KIND_MRET, FU_INT);
        op.serialize_after = 1'b1;
        return op;
    endfunction

    function automatic uop_t illegal(input word_t tval);
        uop_t op;
        op = no_cost(KIND_FAULT);
        op.serialize_after = 1'b0;
        op.fault_cause = 8'd2;
        op.imm = tval;
        return op;
    endfunction

    function automatic uop_t fetch_fault();
        uop_t op;
        op = base_uop(KIND_FAULT, FU_INT);
        op.any_unit = 1'b1;
        op.fault_cause = 8'd1;
        return op;
    endfunction

    task automatic place(input word_t pc, input uop_t op);
        uop_t placed;
        placed = op;
        placed.pc = pc;
        placed.instruction = {pc[23:0], 8'(op.kind)} ^ 32'hA500_005A; // distinct per pc, unlike the pc
        program_memory[pc] = placed;
    endtask

    // The trap handler at HANDLER_BASE: reads mtval, mcause and mepc, and
    // returns past the trapping micro-op, or to mepc for an interrupt.
    // HANDLER_CAUSE and HANDLER_PC belong to it.
    task automatic place_handler();
        place(HANDLER_BASE + 0, csr(CSR_SET, HANDLER_CAUSE, ADDRESS_MTVAL, 0));
        place(HANDLER_BASE + 4, csr(CSR_SET, HANDLER_CAUSE, ADDRESS_MCAUSE, 0));
        place(HANDLER_BASE + 8, csr(CSR_SET, HANDLER_PC, ADDRESS_MEPC, 0));
        place(HANDLER_BASE + 12, cond_branch(CONDITION_LT, HANDLER_CAUSE, 0, 32'd8));
        place(HANDLER_BASE + 16, alu_ri(ALU_ADD, HANDLER_PC, HANDLER_PC, 32'd4));
        place(HANDLER_BASE + 20, csr(CSR_WRITE, 0, ADDRESS_MEPC, HANDLER_PC));
        place(HANDLER_MRET, mret());
    endtask

    word_t fetch_pc;
    stream_t fetch_stream;
    prediction_t fetch_prediction;
    int fetch_resume; // first cycle a group may arrive
    logic fetch_stopped; // after SUSPEND or HALT until the next redirect
    logic fetch_enabled = 1'b0;
    int arrival_cycle [word_t]; // first current-stream arrival of each pc
    int first_arrival; // cycle of the program's first group; -1 before it

    always @(posedge clk) begin
        if (!n_rst) begin
            group_in <= '0;
            fetch_stream <= '0;
            fetch_prediction <= '0;
            fetch_pc <= PROGRAM_BASE;
            fetch_resume <= 0;
            fetch_stopped <= 1'b0;
            first_arrival = -1;
        end
        else if (branch_changes_stream(branch.reason)) begin
            group_in <= '0;
            fetch_stream <= branch.new_stream;
            fetch_pc <= branch.target;
            fetch_resume <= cycle + FRONT_DELAY;
            fetch_stopped <= branch.reason == BRANCH_SUSPEND || branch.reason == BRANCH_HALT;
        end
        else if (fetch_enabled && can_reserve && !fetch_stopped && cycle + 1 >= fetch_resume &&
                !(arrive_at.exists(fetch_pc) != 0 && first_arrival >= 0 && cycle + 1 < first_arrival + arrive_at[fetch_pc]) &&
                $urandom_range(99) >= gap_percent) begin
            uop_group_t group;
            word_t pc;
            logic ended;
            prediction_t prediction;
            group = '0;
            pc = fetch_pc;
            ended = 1'b0;
            prediction = fetch_prediction;
            if (first_arrival < 0) begin
                first_arrival = cycle + 1;
            end
            for (int i = 0; i < WIDTH; i++) begin
                if (i > 0 && arrive_at.exists(pc) != 0) begin
                    ended = 1'b1;
                end
                if (!ended && program_memory.exists(pc) != 0) begin
                    group[i] = program_memory[pc];
                    group[i].stream = fetch_stream;
                    group[i].prediction = prediction;
                    if (arrival_cycle.exists(pc) == 0) begin
                        arrival_cycle[pc] = cycle + 1;
                    end
                    if (predicted_target.exists(pc) != 0) begin
                        group[i].tried_predict = 1'b1;
                        group[i].predicted_taken = 1'b1;
                        group[i].predicted_target = predicted_target[pc];
                        pc = predicted_target[pc];
                        prediction = prediction + 1'b1;
                        ended = 1'b1;
                    end
                    else begin
                        pc = pc + 32'd4;
                    end
                end
                else begin
                    ended = 1'b1;
                end
            end
            group_in <= group;
            fetch_pc <= pc;
            fetch_prediction <= prediction;
        end
        else begin
            group_in <= '0;
        end
    end

    // Memory model. An access record keeps the request until it is sent;
    // sending performs it on ram and fixes the cycles of its response and
    // of its result.
    typedef struct packed {
        memory_fire_t request;
        memory_response_t record;
        logic sent;
        int ready_cycle; // response valid from this cycle
        int result_cycle; // the cache's load data arrives in this cycle; -1 for none
        logic owes; // complete, but its value has not been on memory_result
        int placed_cycle; // placed as the queue head by the memory unit in this cycle; -1 for never
    } access_t;

    word_t ram [RAM_WORDS]; // random contents, kept from one program to the next

    initial begin
        for (int word = 0; word < RAM_WORDS; word++) begin
            ram[word] = $urandom();
        end
    end
    access_t accesses [LSQ_CAPACITY];
    int access_count;
    word_t forward_word [FORWARD_SLOTS]; // word addresses of recent stores
    int forward_until [FORWARD_SLOTS];
    logic ready_drop;

    function automatic int size_bytes(input access_size_t size);
        if (size == ACCESS_BYTE) begin
            return 1;
        end
        else if (size == ACCESS_HALF) begin
            return 2;
        end
        return 4;
    endfunction

    function automatic logic [3:0] byte_mask(input access_size_t size, input word_t address);
        logic [3:0] mask;
        mask = size == ACCESS_BYTE ? 4'b0001 : size == ACCESS_HALF ? 4'b0011 : 4'b1111;
        return mask << address[1:0];
    endfunction

    function automatic word_t lane_bits(input logic [3:0] mask);
        return {{8{mask[3]}}, {8{mask[2]}}, {8{mask[1]}}, {8{mask[0]}}};
    endfunction

    function automatic word_t extend(input word_t word, input word_t address, input access_size_t size,
            input logic unsigned_load);
        word_t shifted;
        shifted = word >> (8 * address[1:0]);
        if (size == ACCESS_BYTE) begin
            return unsigned_load ? {24'b0, shifted[7:0]} : {{24{shifted[7]}}, shifted[7:0]};
        end
        else if (size == ACCESS_HALF) begin
            return unsigned_load ? {16'b0, shifted[15:0]} : {{16{shifted[15]}}, shifted[15:0]};
        end
        return shifted;
    endfunction

    function automatic logic misaligned(input memory_fire_t request);
        return (request.base + request.offset) % word_t'(size_bytes(request.size)) != 0;
    endfunction

    // The access a request describes, with its fault or the load data from
    // memory_word, the word that holds its address.
    function automatic memory_response_t perform(input memory_fire_t request, input word_t memory_word);
        memory_response_t record;
        word_t address;
        logic [3:0] mask;
        address = request.base + request.offset;
        mask = byte_mask(request.size, address);
        record = '0;
        record.valid = 1'b1;
        record.tag = request.tag;
        record.store = request.store;
        record.address = address;
        if (misaligned(request)) begin
            record.fault = 1'b1;
            record.fault_cause = request.store ? 8'd6 : 8'd4;
        end
        else if (address >= FAULT_BASE) begin
            record.fault = 1'b1;
            record.fault_cause = request.store ? 8'd7 : 8'd5;
        end
        else if (request.store) begin
            record.write_mask = mask;
            record.write_value = (request.store_data << (8 * address[1:0])) & lane_bits(mask);
        end
        else begin
            record.read_mask = mask;
            record.read_value = memory_word & lane_bits(mask);
            record.load_value = extend(memory_word, address, request.size, request.load_unsigned);
        end
        return record;
    endfunction

    function automatic int word_index(input word_t address);
        return int'(address[11:2]);
    endfunction

    function automatic logic recently_stored(input word_t address);
        for (int slot = 0; slot < FORWARD_SLOTS; slot++) begin
            if (forward_until[slot] >= cycle && forward_word[slot] == {2'b0, address[31:2]}) begin
                return 1'b1;
            end
        end
        return 1'b0;
    endfunction

    // Completes when sent, without a cache access: stores (store-buffer room
    // is unlimited), misaligned accesses and loads of a recently stored word.
    function automatic logic completes_at_once(input memory_fire_t request);
        return request.store || misaligned(request) || recently_stored(request.base + request.offset);
    endfunction

    // A load may be sent once no older store waits in the queue.
    function automatic logic store_ahead(input access_t queue [LSQ_CAPACITY], input int position);
        for (int i = 0; i < position; i++) begin
            if (queue[i].request.store) begin
                return 1'b1;
            end
        end
        return 1'b0;
    endfunction

    // request_ready, response and result come from the model's registers;
    // immediate also from this cycle's request.
    assign memory_request_ready = access_count < LSQ_CAPACITY && !ready_drop;

    int result_index; // the access on memory_result, -1 for none

    always_comb begin
        int owing; // the oldest load that owes its result
        int arriving; // the load whose data the cache returns

        memory_response = '0;
        memory_result = '0;
        memory_squashed = '0;
        for (int i = 0; i < LSQ_TRANSFERS; i++) begin
            if (int'(memory_squashed) == i && i < access_count && accesses[i].sent &&
                    cycle >= accesses[i].ready_cycle && accesses[i].request.stream != stream) begin
                memory_squashed = memory_squashed + 1'b1;
            end
        end
        if (int'(memory_squashed) < access_count && accesses[memory_squashed].sent &&
                cycle >= accesses[memory_squashed].ready_cycle) begin
            memory_response = accesses[memory_squashed].record;
        end
        owing = -1;
        arriving = -1;
        for (int i = LSQ_CAPACITY - 1; i >= 0; i--) begin
            if (i < access_count && accesses[i].request.stream == stream) begin
                if (accesses[i].owes && accesses[i].placed_cycle != cycle) begin
                    owing = i;
                end
                if (accesses[i].sent && accesses[i].result_cycle == cycle) begin
                    arriving = i;
                end
            end
        end
        result_index = owing == 0 || arriving < 0 ? owing : arriving;
        if (result_index >= 0) begin
            memory_result.valid = 1'b1;
            memory_result.tag = accesses[result_index].record.tag;
            memory_result.value = accesses[result_index].record.load_value;
        end
    end

    always_comb begin
        memory_immediate = '0;
        if (memory_request_ready && access_count == 0 && completes_at_once(memory_request)) begin
            memory_immediate = perform(memory_request, ram[word_index(memory_request.base + memory_request.offset)]);
        end
    end

    always @(posedge clk) begin
        if (!n_rst) begin
            access_count <= 0;
            ready_drop <= 1'b0;
            forward_until <= '{default: -1};
        end
        else begin
            access_t queue [LSQ_CAPACITY];
            int queued;
            memory_response_t popped;
            logic popped_valid;
            logic immediate_popped;
            logic store_left; // a store left the queue at this edge
            logic started; // an access started at this edge
            queue = accesses;
            queued = access_count;
            for (int i = 0; i < LSQ_CAPACITY; i++) begin
                if (i == result_index) begin
                    queue[i].owes = 1'b0;
                end
                else if (i < queued && queue[i].sent && queue[i].result_cycle == cycle) begin
                    queue[i].owes = 1'b1;
                end
            end
            popped = '0;
            popped_valid = 1'b0;
            store_left = 1'b0;
            started = 1'b0;
            immediate_popped = memory_request.valid && memory_immediate.valid && (memory_commit || memory_discard);
            if (memory_drop > memory_squashed ||
                    (memory_drop != memory_squashed && (memory_commit || memory_discard) && !immediate_popped)) begin
                $error("execute_tb: cycle %0d: memory_drop %0d of %0d squashed beside a pop %0d", cycle, memory_drop,
                    memory_squashed, memory_commit || memory_discard);
                errors++;
            end
            squashed_drops += int'(memory_drop);
            bulk_drops += int'(memory_drop >= 2);
            for (int gone = int'(memory_request_drop); gone < int'(memory_drop); gone++) begin
                store_left = store_left || queue[gone].request.store;
            end
            if (memory_request.valid && memory_request_first && memory_request_drop > memory_drop) begin
                $error("execute_tb: cycle %0d: a request behind %0d squashed accesses, %0d dropped", cycle,
                    memory_request_drop, memory_drop);
                errors++;
            end
            for (int gone = 0; gone < int'(memory_drop); gone++) begin
                for (int i = 0; i + 1 < LSQ_CAPACITY; i++) begin
                    queue[i] = queue[i + 1];
                end
                queued--;
            end
            if (immediate_popped) begin
                popped_valid = memory_commit;
                popped = memory_immediate;
            end
            else if (memory_commit || memory_discard) begin
                if (!memory_response.valid) begin
                    $error("execute_tb: memory commit or discard without a response");
                    errors++;
                end
                popped_valid = memory_commit;
                popped = queue[0].record;
                store_left = store_left || queue[0].request.store;
                for (int i = 0; i + 1 < LSQ_CAPACITY; i++) begin
                    queue[i] = queue[i + 1];
                end
                queued--;
            end
            if (popped_valid && popped.store && !popped.fault) begin
                ram[word_index(popped.address)] <= (ram[word_index(popped.address)] & ~lane_bits(popped.write_mask)) |
                    popped.write_value;
                forward_word[cycle % FORWARD_SLOTS] <= {2'b0, popped.address[31:2]};
                forward_until[cycle % FORWARD_SLOTS] <= cycle + mem_latency + 1;
            end
            if (memory_request.valid && memory_request_ready && !immediate_popped) begin
                queue[queued].request = memory_request;
                queue[queued].record = '0;
                queue[queued].sent = 1'b0;
                queue[queued].ready_cycle = 0;
                queue[queued].result_cycle = -1;
                queue[queued].owes = 1'b0;
                queue[queued].placed_cycle = -1;
                queued++;
            end
            // The oldest access that has not started may start. One arriving
            // this cycle starts in this cycle; one that waited starts in the
            // next, and so does one that arrived before this cycle's store pop
            // (memory_request_first).
            for (int i = 0; i < LSQ_CAPACITY; i++) begin
                if (i < queued && !queue[i].sent && (i == 0 || queue[i - 1].sent) && !started &&
                        (queue[i].request.store || !store_ahead(queue, i))) begin
                    word_t address;
                    word_t memory_word;
                    int start;
                    logic arrived_now;
                    logic at_once;
                    address = queue[i].request.base + queue[i].request.offset;
                    arrived_now = memory_request.valid && memory_request.tag == queue[i].request.tag &&
                        !(memory_request_first && store_left && !queue[i].request.store);
                    start = arrived_now ? cycle : cycle + 1;
                    // ram takes this edge's committed store after the edge.
                    memory_word = ram[word_index(address)];
                    at_once = completes_at_once(queue[i].request) || (popped_valid && popped.store && !popped.fault &&
                        popped.address[31:2] == address[31:2]);
                    if (popped_valid && popped.store && !popped.fault &&
                            word_index(popped.address) == word_index(address)) begin
                        memory_word = (memory_word & ~lane_bits(popped.write_mask)) | popped.write_value;
                    end
                    queue[i].record = perform(queue[i].request, memory_word);
                    queue[i].sent = 1'b1;
                    started = 1'b1;
                    if (at_once || queue[i].request.stream != stream) begin
                        queue[i].ready_cycle = cycle + 1;
                        queue[i].owes = !queue[i].request.store && !queue[i].record.fault;
                        if (!arrived_now && i == 0) begin
                            queue[i].placed_cycle = cycle + 1;
                        end
                    end
                    else begin
                        queue[i].ready_cycle = start + mem_latency;
                        if (!queue[i].request.store && !queue[i].record.fault) begin
                            queue[i].result_cycle = start + mem_latency - 1 > cycle ? start + mem_latency - 1 : cycle + 1;
                        end
                    end
                end
            end
            accesses <= queue;
            access_count <= queued;
            ready_drop <= $urandom_range(99) < ready_drop_percent;
        end
    end

    int most_in_flight; // since the last clear_program

    // Of each pc, since the program started: the cycle its first copy issued,
    // the tag it took and the number of micro-ops in flight at the start of
    // that cycle.
    int issue_cycle [word_t];
    tag_t issue_tag [word_t];
    int issue_count [word_t];
    int request_cycle [word_t]; // the cycle the first access to each byte address entered the memory unit

    always @(posedge clk) begin
        if (n_rst) begin
            if (int'(dut.count) > most_in_flight) begin
                most_in_flight = int'(dut.count);
            end
            for (int j = 0; j < ISSUE_LIMIT; j++) begin
                if (dut.issued[j] && issue_cycle.exists(dut.candidate[j].pc) == 0) begin
                    issue_cycle[dut.candidate[j].pc] = cycle;
                    issue_tag[dut.candidate[j].pc] = dut.issue_tag[j];
                    issue_count[dut.candidate[j].pc] = int'(dut.count);
                end
            end
            if (memory_request.valid && memory_request_ready &&
                    request_cycle.exists(memory_request.base + memory_request.offset) == 0) begin
                request_cycle[memory_request.base + memory_request.offset] = cycle;
            end
        end
    end

    // How committed loads met memory_result, since the last clear_program.
    int pops_without_result; // the value never was on memory_result
    int squashed_drops; // accesses that left through memory_drop
    int bulk_drops; // cycles in which two or more did
    int pops_beside_result; // delivered earlier, popped while it carried another load
    int results_after_pop; // another load's result the cycle after a pop without one
    logic [(1 << TAG_W)-1:0] delivered; // this holder of the tag has been on memory_result
    logic popped_without_result; // in the last cycle

    always @(posedge clk) begin
        if (!n_rst) begin
            delivered <= '0;
            popped_without_result <= 1'b0;
        end
        else begin
            memory_response_t popping;
            logic without;
            popping = memory_request.valid && memory_immediate.valid ? memory_immediate : memory_response;
            without = memory_commit && !popping.store && !popping.fault && !delivered[popping.tag] &&
                !(memory_result.valid && memory_result.tag == popping.tag);
            if (without) begin
                pops_without_result++;
            end
            if (memory_commit && !popping.store && !popping.fault && delivered[popping.tag] && memory_result.valid) begin
                pops_beside_result++;
            end
            if (popped_without_result && memory_result.valid) begin
                results_after_pop++;
            end
            popped_without_result <= without;
            if (memory_result.valid) begin
                delivered[memory_result.tag] <= 1'b1;
            end
            if (memory_request.valid && memory_request_ready) begin
                delivered[memory_request.tag] <= 1'b0;
            end
        end
    end

    // Device accesses are the only ones that keep an interrupt waiting.
    assign memory_idle = 1'b1;

    word_t csr_mtvec;
    word_t csr_mepc;
    word_t csr_mcause;
    word_t csr_mtval;
    word_t csr_mscratch;
    logic csr_mie;
    logic csr_mpie;
    int fence_cycles; // cycles the current fence request has been held

    // The CSRs the bench's system model keeps; the other legal ones read zero
    // and ignore writes.
    function automatic logic bench_csr(input csridx_t address);
        return address == ADDRESS_MSTATUS || address == ADDRESS_MTVEC || address == ADDRESS_MSCRATCH ||
            address == ADDRESS_MEPC || address == ADDRESS_MCAUSE || address == ADDRESS_MTVAL;
    endfunction

    // The programs name only these CSRs and unimplemented addresses.
    function automatic logic legal_access(input csridx_t address, input logic write);
        return bench_csr(address) || address == ADDRESS_MCYCLE ||
            (!write && (address == ADDRESS_CYCLE || address == ADDRESS_MHARTID));
    endfunction

    assign trap_target = csr_mtvec;
    assign interrupt_pending = irq_level && csr_mie;
    assign interrupt_cause = INTERRUPT_CAUSE;
    assign wake_pending = irq_level || irq_wake;

    always_comb begin
        system_response = '0;
        case (system_request.kind)
            KIND_CSR: begin
                system_response.done = 1'b1;
                if (!system_request.csr_legal) begin
                    system_response.exception = 1'b1;
                    system_response.cause = 8'd2;
                    system_response.tval = system_request.instruction;
                end
                else begin
                    case (system_request.csr_address)
                        ADDRESS_MSTATUS: begin
                            system_response.value = {24'b0, csr_mpie, 3'b0, csr_mie, 3'b0};
                        end

                        ADDRESS_MTVEC: begin
                            system_response.value = csr_mtvec;
                        end

                        ADDRESS_MSCRATCH: begin
                            system_response.value = csr_mscratch;
                        end

                        ADDRESS_MEPC: begin
                            system_response.value = csr_mepc;
                        end

                        ADDRESS_MCAUSE: begin
                            system_response.value = csr_mcause;
                        end

                        ADDRESS_MTVAL: begin
                            system_response.value = csr_mtval;
                        end

                        default: begin
                            system_response.value = '0;
                        end
                    endcase
                end
            end

            KIND_ECALL: begin
                system_response.done = 1'b1;
                system_response.exception = 1'b1;
                system_response.cause = 8'd11;
            end

            KIND_EBREAK: begin
                system_response.done = 1'b1;
                system_response.exception = 1'b1;
                system_response.cause = 8'd3;
            end

            KIND_MRET: begin
                system_response.done = 1'b1;
                system_response.redirect = 1'b1;
                system_response.target = csr_mepc;
            end

            KIND_WFI: begin
                system_response.done = 1'b1;
                system_response.halt = terminal_wfi;
                system_response.suspend = !terminal_wfi && !wake_pending;
            end

            default: begin
                system_response.done = fence_cycles >= FENCE_DELAY;
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (!n_rst) begin
            csr_mtvec <= HANDLER_BASE;
            csr_mepc <= '0;
            csr_mcause <= '0;
            csr_mtval <= '0;
            csr_mscratch <= '0;
            csr_mie <= 1'b1;
            csr_mpie <= 1'b0;
            fence_cycles <= 0;
        end
        else begin
            if (system_request.valid && !system_response.done) begin
                fence_cycles <= fence_cycles + 1;
            end
            else begin
                fence_cycles <= 0;
            end
            if (trap.valid) begin
                csr_mepc <= trap.pc;
                csr_mcause <= {trap.interrupt, 23'b0, trap.cause};
                csr_mtval <= trap.tval;
                csr_mpie <= csr_mie;
                csr_mie <= 1'b0;
            end
            else if (system_request.valid && system_response.done && !system_response.exception) begin
                if (system_request.kind == KIND_MRET) begin
                    csr_mie <= csr_mpie;
                    csr_mpie <= 1'b1;
                end
                else if (system_request.kind == KIND_CSR && system_request.csr_write) begin
                    word_t written;
                    written = csr_operate(system_request.csr_op, system_response.value, system_request.operand);
                    case (system_request.csr_address)
                        ADDRESS_MSTATUS: begin
                            csr_mie <= written[3];
                            csr_mpie <= written[7];
                        end

                        ADDRESS_MTVEC: begin
                            csr_mtvec <= written;
                        end

                        ADDRESS_MSCRATCH: begin
                            csr_mscratch <= written;
                        end

                        ADDRESS_MEPC: begin
                            csr_mepc <= written;
                        end

                        ADDRESS_MCAUSE: begin
                            csr_mcause <= written;
                        end

                        ADDRESS_MTVAL: begin
                            csr_mtval <= written;
                        end

                        default: begin
                        end
                    endcase
                end
            end
        end
    end

    // The interrupt levels rise in the cycles a case sets; trap entry for an
    // interrupt lowers irq_level and a wake lowers irq_wake, as a handler
    // clearing its source would.
    int interrupt_records;

    always @(posedge clk) begin
        if (!n_rst) begin
            irq_level <= 1'b0;
            irq_wake <= 1'b0;
            interrupt_records <= 0;
        end
        else begin
            if (trap.valid && trap.interrupt) begin
                irq_level <= 1'b0;
                interrupt_records <= interrupt_records + 1;
            end
            else if (cycle == irq_level_at) begin
                irq_level <= 1'b1;
            end
            if (branch.reason == BRANCH_INTERRUPT && irq_wake) begin
                irq_wake <= 1'b0;
            end
            else if (cycle == irq_wake_at) begin
                irq_wake <= 1'b1;
            end
        end
    end

    word_t ref_x [32];
    word_t ref_ram [RAM_WORDS];
    word_t ref_pc;
    word_t ref_mtvec;
    word_t ref_mepc;
    word_t ref_mcause;
    word_t ref_mtval;
    word_t ref_mscratch;
    logic ref_mie;
    logic ref_mpie;
    int halts_seen; // halt records since the program started
    int records_seen;
    int traps_seen;
    int commit_cycle [word_t]; // first retirement cycle of each pc
    branch_reason_t branch_seen [word_t]; // last branch reason reported for each pc
    logic checking = 1'b0;

    task automatic reference_reset();
        for (int r = 0; r < 32; r++) begin
            ref_x[r] = '0;
        end
        ref_ram = ram;
        ref_pc = PROGRAM_BASE;
        ref_mtvec = HANDLER_BASE;
        ref_mepc = '0;
        ref_mcause = '0;
        ref_mtval = '0;
        ref_mscratch = '0;
        ref_mie = 1'b1;
        ref_mpie = 1'b0;
        halts_seen = 0;
        records_seen = 0;
        traps_seen = 0;
        commit_cycle.delete();
        branch_seen.delete();
        arrival_cycle.delete();
        issue_cycle.delete();
        issue_tag.delete();
        issue_count.delete();
        request_cycle.delete();
    endtask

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

    function automatic word_t reference_multiply(input mulop_t operation, input word_t a, input word_t b);
        logic signed [65:0] product;
        logic signed [32:0] left;
        logic signed [32:0] right;
        left = {(operation == MUL_HIGH_SS || operation == MUL_HIGH_SU) && a[31], a};
        right = {operation == MUL_HIGH_SS && b[31], b};
        product = 66'(left) * 66'(right);
        return operation == MUL_LOW ? product[31:0] : product[63:32];
    endfunction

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

    task automatic reference_trap(input commit_record_t expected_in, input logic [7:0] cause, input word_t tval,
            output commit_record_t expected);
        expected = expected_in;
        expected.trap = 1'b1;
        expected.cause = {24'b0, cause};
        expected.pc_after = ref_mtvec;
        expected.write_rd = 1'b0;
        expected.memory = 1'b0;
        ref_mepc = ref_pc;
        ref_mcause = {24'b0, cause};
        ref_mtval = tval;
        ref_mpie = ref_mie;
        ref_mie = 1'b0;
        ref_pc = ref_mtvec;
    endtask

    // Executes the micro-op at ref_pc and returns the record it must produce.
    task automatic reference_step(output commit_record_t expected);
        uop_t op;
        word_t a;
        word_t b;
        word_t next_pc;
        expected = '0;
        if (program_memory.exists(ref_pc) == 0) begin
            $error("execute_tb: reference reached pc %h outside the program", ref_pc);
            errors++;
            return;
        end
        op = program_memory[ref_pc];
        expected.valid = 1'b1;
        expected.pc = ref_pc;
        expected.instruction = op.instruction;
        a = op.read_rs1 ? ref_x[op.rs1] : '0;
        b = op.read_rs2 ? ref_x[op.rs2] : '0;
        next_pc = ref_pc + 32'd4;
        expected.write_rd = op.write_rd;
        expected.rd = op.rd;
        case (op.kind)
            KIND_ALU: begin
                expected.rd_value = reference_alu(op.alu_op, op.alu_a == A_PC ? ref_pc : op.alu_a == A_ZERO ? '0 : a,
                    op.alu_b_imm ? op.imm : b);
            end

            KIND_BRANCH: begin
                if (reference_condition(op.condition, a, b)) begin
                    next_pc = ref_pc + op.imm;
                end
            end

            KIND_JAL: begin
                expected.rd_value = ref_pc + 32'd4;
                next_pc = ref_pc + op.imm;
            end

            KIND_JALR: begin
                expected.rd_value = ref_pc + 32'd4;
                next_pc = (a + op.imm) & ~32'd1;
            end

            KIND_MUL: begin
                expected.rd_value = reference_multiply(op.mul_op, a, b);
            end

            KIND_DIV: begin
                expected.rd_value = reference_divide(op.div_op, a, b);
            end

            KIND_LOAD, KIND_STORE: begin
                memory_fire_t request;
                memory_response_t access;
                request = '0;
                request.store = op.kind == KIND_STORE;
                request.size = op.size;
                request.load_unsigned = op.load_unsigned;
                request.base = a;
                request.offset = op.imm;
                request.store_data = b;
                access = perform(request, ref_ram[word_index(a + op.imm)]);
                if (access.fault) begin
                    reference_trap(expected, access.fault_cause, access.address, expected);
                    return;
                end
                expected.memory = 1'b1;
                expected.memory_address = access.address;
                expected.read_mask = access.read_mask;
                expected.write_mask = access.write_mask;
                expected.read_value = access.read_value;
                expected.write_value = access.write_value;
                expected.rd_value = access.load_value;
                if (request.store) begin
                    ref_ram[word_index(access.address)] = (ref_ram[word_index(access.address)] &
                        ~lane_bits(access.write_mask)) | access.write_value;
                end
            end

            KIND_CSR: begin
                word_t old_value;
                word_t operand;
                if (!legal_access(op.csr_address, op.csr_write)) begin
                    reference_trap(expected, 8'd2, op.instruction, expected);
                    return;
                end
                case (op.csr_address)
                    ADDRESS_MSTATUS: begin
                        old_value = {24'b0, ref_mpie, 3'b0, ref_mie, 3'b0};
                    end

                    ADDRESS_MTVEC: begin
                        old_value = ref_mtvec;
                    end

                    ADDRESS_MSCRATCH: begin
                        old_value = ref_mscratch;
                    end

                    ADDRESS_MEPC: begin
                        old_value = ref_mepc;
                    end

                    ADDRESS_MCAUSE: begin
                        old_value = ref_mcause;
                    end

                    ADDRESS_MTVAL: begin
                        old_value = ref_mtval;
                    end

                    default: begin
                        old_value = '0;
                    end
                endcase
                expected.rd_value = old_value;
                operand = op.csr_immediate ? {27'b0, op.imm[4:0]} : a;
                if (op.csr_write) begin
                    word_t written;
                    written = csr_operate(op.csr_op, old_value, operand);
                    case (op.csr_address)
                        ADDRESS_MSTATUS: begin
                            ref_mie = written[3];
                            ref_mpie = written[7];
                        end

                        ADDRESS_MTVEC: begin
                            ref_mtvec = written;
                        end

                        ADDRESS_MSCRATCH: begin
                            ref_mscratch = written;
                        end

                        ADDRESS_MEPC: begin
                            ref_mepc = written;
                        end

                        ADDRESS_MCAUSE: begin
                            ref_mcause = written;
                        end

                        ADDRESS_MTVAL: begin
                            ref_mtval = written;
                        end

                        default: begin
                        end
                    endcase
                end
            end

            KIND_ECALL: begin
                reference_trap(expected, 8'd11, '0, expected);
                return;
            end

            KIND_EBREAK: begin
                reference_trap(expected, 8'd3, '0, expected);
                return;
            end

            KIND_MRET: begin
                next_pc = ref_mepc;
                ref_mie = ref_mpie;
                ref_mpie = 1'b1;
            end

            KIND_WFI: begin
                expected.halt = terminal_wfi;
            end

            KIND_FAULT: begin
                reference_trap(expected, op.fault_cause, op.imm, expected);
                return;
            end

            default: begin
            end
        endcase
        if (expected.write_rd && expected.rd != '0) begin
            ref_x[expected.rd] = expected.rd_value;
        end
        expected.pc_after = next_pc;
        ref_pc = next_pc;
    endtask

    task automatic check_record(input commit_record_t observed);
        commit_record_t expected;
        logic expected_writes; // a register write the architecture sees
        logic observed_writes;
        if (observed.trap && observed.cause[31]) begin
            expected = '0;
            expected.valid = 1'b1;
            expected.pc = ref_pc;
            expected.trap = 1'b1;
            expected.cause = {1'b1, 23'b0, INTERRUPT_CAUSE};
            expected.pc_after = ref_mtvec;
            ref_mepc = ref_pc;
            ref_mcause = expected.cause;
            ref_mtval = '0;
            ref_mpie = ref_mie;
            ref_mie = 1'b0;
            ref_pc = ref_mtvec;
        end
        else begin
            reference_step(expected);
        end
        records_seen++;
        records_checked++;
        if (observed.trap) begin
            traps_seen++;
        end
        if (!observed.trap && commit_cycle.exists(observed.pc) == 0) begin
            commit_cycle[observed.pc] = cycle;
        end
        if (observed.halt) begin
            halts_seen++;
        end
        expected_writes = expected.write_rd && expected.rd != '0 && !expected.trap;
        observed_writes = observed.write_rd && observed.rd != '0 && !observed.trap;
        if (observed.pc !== expected.pc || observed.instruction !== expected.instruction ||
                observed.pc_after !== expected.pc_after || observed.trap !== expected.trap ||
                observed.cause !== expected.cause || observed.halt !== expected.halt ||
                observed_writes !== expected_writes ||
                (expected_writes && (observed.rd !== expected.rd || observed.rd_value !== expected.rd_value)) ||
                observed.memory !== expected.memory ||
                (expected.memory && (observed.memory_address !== expected.memory_address ||
                    observed.write_mask !== expected.write_mask || observed.write_value !== expected.write_value ||
                    observed.read_mask !== expected.read_mask || observed.read_value !== expected.read_value))) begin
            $error("execute_tb: cycle %0d record %0d mismatch: pc %h/%h instruction %h/%h pc_after %h/%h trap %0d/%0d cause %h/%h write %0d/%0d rd %0d=%h/%0d=%h mem %0d/%0d addr %h/%h",
                cycle, records_seen, observed.pc, expected.pc, observed.instruction, expected.instruction,
                observed.pc_after, expected.pc_after, observed.trap, expected.trap, observed.cause, expected.cause,
                observed_writes, expected_writes, observed.rd, observed.rd_value, expected.rd, expected.rd_value,
                observed.memory, expected.memory, observed.memory_address, expected.memory_address);
            errors++;
        end
    endtask

    always @(posedge clk) begin
        if (n_rst && checking) begin
            int retiring;
            logic gap;
            retiring = 0;
            gap = 1'b0;
            for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
                if (commits[slot].valid) begin
                    if (gap) begin
                        $error("execute_tb: commit lane %0d valid after an empty lane", slot);
                        errors++;
                    end
                    check_record(commits[slot]);
                    if (!commits[slot].trap) begin
                        retiring++;
                    end
                end
                else begin
                    gap = 1'b1;
                end
            end
            if (retire_count !== RETIRE_W'(retiring)) begin
                $error("execute_tb: cycle %0d retire_count %0d, records retire %0d", cycle, retire_count, retiring);
                errors++;
            end
        end
    end

    task automatic start_program();
        n_rst = 1'b0;
        checking = 1'b0;
        fetch_enabled = 1'b0;
        repeat (2) @(posedge clk);
        #1;
        reference_reset();
        n_rst = 1'b1;
        checking = 1'b1;
        fetch_enabled = 1'b1;
    endtask

    task automatic clear_program();
        program_memory.delete();
        predicted_target.delete();
        arrive_at.delete();
        mem_latency = 2;
        ready_drop_percent = 0;
        gap_percent = 0;
        terminal_wfi = 1'b0;
        irq_level_at = -1;
        irq_wake_at = -1;
        most_in_flight = 0;
        pops_without_result = 0;
        squashed_drops = 0;
        bulk_drops = 0;
        pops_beside_result = 0;
        results_after_pop = 0;
    endtask

    // The retirements ahead of a requested system micro-op, which is in commits
    // only if it completes.
    always @(posedge clk) begin
        if (n_rst && checking && system_request.valid) begin
            int older;
            logic reached;

            older = 0;
            reached = 1'b0;
            for (int slot = 0; slot < COMMIT_LIMIT; slot++) begin
                reached = reached || (commits[slot].valid && commits[slot].pc == system_request.pc);
                if (!reached && commits[slot].valid && !commits[slot].trap) begin
                    older++;
                end
            end
            if (retired_before !== RETIRE_W'(older)) begin
                $error("execute_tb: cycle %0d: retired_before %0d for the system micro-op at %h, %0d retire ahead of it",
                    cycle, retired_before, system_request.pc, older);
                errors++;
            end
        end
    end

    // The cycle that takes an interrupt issues nothing, so every group in the
    // input buffer stays. The buffer is full if can_reserve was low a cycle
    // earlier, when no group arrives, or if it has room for one group and that
    // arrives.
    logic reserve_before; // can_reserve in the previous cycle
    int full_interrupts; // interrupts taken with a full input buffer
    int wrong_stream_interrupts; // beside the arrival of a group from before a redirect

    always @(posedge clk) begin
        reserve_before <= can_reserve;
        if (!n_rst) begin
            reserve_before <= 1'b1;
        end
        else if (checking && trap.valid && trap.interrupt) begin
            if (trap.cause !== INTERRUPT_CAUSE) begin
                $error("execute_tb: cycle %0d: the interrupt trap carries cause %0d, expected %0d", cycle, trap.cause,
                    INTERRUPT_CAUSE);
                errors++;
            end
            if (branch_changes_stream(branch.reason) && group_in[0].valid) begin
                wrong_stream_interrupts++;
            end
            if (!reserve_before || (EXECUTE_INPUT_BUFFER == 1 && group_in[0].valid)) begin
                full_interrupts++;
                if (can_reserve) begin
                    $error("execute_tb: cycle %0d: can_reserve with a full input buffer as an interrupt is taken", cycle);
                    errors++;
                end
            end
        end
    end

    // Every reported branch advances the stream exactly when its reason
    // changes stream.
    always @(posedge clk) begin
        if (n_rst && checking && branch.reason != BRANCH_NONE) begin
            branch_seen[branch.pc] = branch.reason;
            if (branch.new_stream !== fetch_stream + stream_t'(branch_changes_stream(branch.reason))) begin
                $error("execute_tb: cycle %0d: branch at %h reason %0d new_stream %0d after stream %0d", cycle,
                    branch.pc, branch.reason, branch.new_stream, fetch_stream);
                errors++;
            end
        end
    end

    task automatic expect_branch(input string name, input word_t pc, input branch_reason_t reason);
        if (branch_seen.exists(pc) == 0) begin
            $error("execute_tb: %s: no branch reported for pc %h", name, pc);
            errors++;
        end
        else if (branch_seen[pc] != reason) begin
            $error("execute_tb: %s: branch reason %0d for pc %h, expected %0d", name, branch_seen[pc], pc, reason);
            errors++;
        end
    endtask

    // Twice the cycles the placed program takes from here when it runs passes
    // times, each micro-op waits for the one before it in every unit, and the
    // last arrival or interrupt waits for all of them.
    localparam int UNITS_LAT = INT_OP_LAT + MUL_OP_LAT + DIV_OP_LAT + DIV_ISSUE_LAT + MEM_OP_LAT +
        MEM_EXTRA_ASSUMED_LAT + MISC_OP_LAT;

    function automatic int program_limit(input int passes);
        int last;

        last = larger(0, larger(irq_level_at, irq_wake_at) - cycle);
        foreach (arrive_at[pc]) begin
            last = larger(last, arrive_at[pc]);
        end
        return 2 * (last + passes * (program_memory.size() + 1) * (UNITS_LAT + mem_latency + FRONT_DELAY));
    endfunction

    // Runs until the reference reaches end_pc (or a halt record), then for
    // a few cycles more to expose any extra record. passes is the iterations of
    // the program's loop.
    task automatic run_until(input word_t end_pc, input string name, input logic report = 1'b1, input int passes = 1);
        int limit;
        int waited;

        limit = program_limit(passes);
        waited = 0;
        while (ref_pc != end_pc && halts_seen == 0 && waited < limit) begin
            @(posedge clk);
            waited++;
        end
        if (waited >= limit) begin
            $error("execute_tb: %s did not finish in %0d cycles (reference pc %h)", name, limit, ref_pc);
            errors++;
        end
        repeat (20) @(posedge clk);
        if (report) begin
            $display("execute_tb: %s: %0d records, %0d traps, %0d interrupts, %0d cycles", name, records_seen,
                traps_seen, interrupt_records, waited);
        end
    endtask

    // The meetings of commit and memory_result a case must have produced.
    task automatic expect_load_results(input string name, input int beside, input int without, input int after);
        if (pops_beside_result < beside || pops_without_result < without || results_after_pop < after) begin
            $error("execute_tb: %s: %0d loads committed beside another load's result (at least %0d expected), %0d without a result (%0d), %0d times with another load's result in the next cycle (%0d)",
                name, pops_beside_result, beside, pops_without_result, without, results_after_pop, after);
            errors++;
        end
    endtask

    // An access enters the memory unit no earlier than the micro-op at pc, which
    // it waits for, commits.
    task automatic expect_request_after(input string name, input word_t address, input word_t pc);
        if (request_cycle.exists(address) == 0 || commit_cycle.exists(pc) == 0) begin
            $error("execute_tb: %s: address %h never requested or pc %h never committed", name, address, pc);
            errors++;
        end
        else if (request_cycle[address] < commit_cycle[pc]) begin
            $error("execute_tb: %s: address %h requested %0d cycles before pc %h committed", name, address,
                commit_cycle[pc] - request_cycle[address], pc);
            errors++;
        end
    endtask

    // Some run reached the meeting a case is about, unless the configuration
    // lacks what the meeting needs.
    task automatic expect_coverage(input string name, input int runs, input logic applies, input string needs);
        if (!applies && runs == 0) begin
            $display("SKIP execute_tb %s: needs %s", name, needs);
        end
        else begin
            $display("execute_tb: %s: %0d runs", name, runs);
            if (runs == 0) begin
                $error("execute_tb: %s: no run reached it", name);
                errors++;
            end
        end
    endtask

    task automatic expect_commit(input string name, input word_t pc, input word_t origin, input int offset);
        if (commit_cycle.exists(pc) == 0 || arrival_cycle.exists(origin) == 0) begin
            $error("execute_tb: %s: pc %h never committed", name, pc);
            errors++;
        end
        else if (commit_cycle[pc] != arrival_cycle[origin] + offset) begin
            $error("execute_tb: %s: pc %h committed at t+%0d, expected t+%0d", name, pc,
                commit_cycle[pc] - arrival_cycle[origin], offset);
            errors++;
        end
    endtask

    `include "execute_tb_timelines.svh"
    `include "execute_tb_system.svh"
    `include "execute_tb_tag_reuse.svh"
    `include "execute_tb_access_wait.svh"
    `include "execute_tb_tag_wrap.svh"
    `include "execute_tb_window.svh"
    `include "execute_tb_commit_bus.svh"
    `include "execute_tb_random.svh"

    // Runs one case and reports it. Each case draws the same programs whatever
    // ran before it.
    task automatic run_case(input string name);
        void'($urandom(RANDOM_SEED));
        running_case = name;
        records_checked = 0;
        skip_reason = "";
        case (name)
            "timelines": begin
                run_timelines();
            end

            "system": begin
                run_system();
            end

            "tag_reuse": begin
                run_tag_reuse();
            end

            "access_wait": begin
                run_access_wait();
            end

            "tag_wrap": begin
                run_tag_wrap();
            end

            "window": begin
                run_window();
            end

            "commit_bus": begin
                run_commit_bus();
            end

            "random": begin
                run_random();
            end

            default: begin
                $fatal(1, "execute_tb: no case is named %s", name);
            end
        endcase
        if (skip_reason != "") begin
            $display("SKIP execute_tb %s: %s", name, skip_reason);
        end
        else if (records_checked == 0) begin
            $error("execute_tb: %s checked no commit record", name);
            errors++;
        end
        if (errors != 0) begin
            $fatal(1, "execute_tb CASE=%s: %0d errors", name, errors);
        end
        if (skip_reason == "") begin
            $display("execute_tb CASE=%s: PASS", name);
        end
    endtask

    initial begin
        foreach (CASES[i]) begin
            run_case(CASES[i]);
        end
        $display("execute_tb: PASS");
        $finish;
    end
endmodule
