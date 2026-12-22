`ifndef PIPELINE_PKG_VH
`define PIPELINE_PKG_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Records that cross Minor's stage and unit boundaries. Stage names and
// sequence numbers follow gem5 MinorCPU (src/cpu/minor/pipe_data.hh).
package pipeline_pkg;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    // Execute advances the stream number with every branch record whose reason
    // changes the stream (branch_changes_stream): a branch or trap whose next
    // PC fetch2 predicted wrong, a serialize-after instruction, an interrupt
    // entry, a WFI sleep, the wake that ends it, or a halt. A branch or trap
    // to the predicted PC keeps the number. A stage compares it for equality
    // only. A record that can wait while 2**STREAM_W changes pass would match
    // again, so its holder must mark it at the first change and discard it by
    // that mark, as fetch1 does with stale for a line request in flight. A
    // fetched instruction or a memory access needs no mark: instructions of
    // later streams commit behind it, so at most two changes pass it: one that
    // an older instruction or its own causes, then a WFI wake or an interrupt
    // entry. Not both: a wake needs MIE clear and leaves it clear, and an
    // interrupt entry clears MIE and ends a sleep.
    //
    // Fetch2 advances the prediction number at every taken prediction, on a
    // wrong path too, and a stream change takes fetch1 back to the number of
    // the instruction that caused it. Every instruction fetched in between can
    // be a taken prediction, so equal numbers do not show the same prediction:
    // the number labels records, and no stage may select a line or an
    // instruction by it.
    localparam int STREAM_W = 4;
    localparam int PREDICTION_W = 4;
    typedef logic [STREAM_W-1:0] stream_t;
    typedef logic [PREDICTION_W-1:0] prediction_t;

    // Number of an in-flight micro-op, modulo 2**TAG_W: consecutive micro-ops
    // of any stream have consecutive tags. 2**TAG_W is at least
    // INFLIGHT_DEPTH + SPARE_TAGS, so a tag issued in a cycle never equals a
    // tag that is in flight at the start of that cycle, and offsets from the
    // in-flight head order the micro-ops in flight and those issuing behind
    // them by age.
    typedef logic [TAG_W-1:0] tag_t;
    typedef logic [FU_W-1:0] fu_index_t;

    // Predictor state that fetch2 attaches to a predicted instruction and
    // execute returns with its outcome, so the predictor can repair
    // speculative state. Fetch2 owns the encoding.
    localparam int PREDICTOR_ID_W = 8;
    typedef logic [PREDICTOR_ID_W-1:0] predictor_id_t;

    localparam int LINE_BITS = 8 * FETCH1_LINE_BYTES;

    // Fetch1 to fetch2: one fetched line (gem5 ForwardLineData).
    typedef struct packed {
        logic valid;
        stream_t stream;
        prediction_t prediction;
        word_t line_address; // address of data[7:0], a multiple of FETCH1_LINE_BYTES
        word_t pc; // first instruction byte wanted from this line
        logic access_fault; // the fetch failed; data is meaningless
        logic [LINE_BITS-1:0] data;
    } fetch_line_t;

    // Fetch2 to decode: one extracted instruction with its prediction.
    typedef struct packed {
        logic valid;
        word_t pc;
        word_t instruction; // 32-bit word, or the 16-bit parcel in [15:0] with [31:16] zero
        logic compressed;
        stream_t stream;
        prediction_t prediction;
        logic tried_predict; // fetch2 consulted the predictor: execute reports the outcome
        logic predicted_taken;
        word_t predicted_target;
        predictor_id_t predictor_id;
        logic access_fault; // fetch fault; instruction holds the faulting parcel's address (mtval)
    } fetched_instruction_t;

    typedef fetched_instruction_t [DECODE_WIDTH-1:0] fetched_group_t;

    // What computes a micro-op's result. The functional-unit class that times
    // it is a separate field, because gem5 times some system instructions in
    // an integer unit.
    typedef enum logic [3:0] {
        KIND_ALU,      // alu_op on (rs1 or pc or zero) and (rs2 or imm)
        KIND_BRANCH,   // conditional branch on rs1 and rs2, target pc+imm
        KIND_JAL,      // target pc+imm, rd receives the sequential PC
        KIND_JALR,     // target (rs1+imm) with bit 0 cleared, rd receives the sequential PC
        KIND_MUL,
        KIND_DIV,
        KIND_LOAD,
        KIND_STORE,
        KIND_CSR,
        KIND_ECALL,
        KIND_EBREAK,
        KIND_MRET,
        KIND_WFI,
        KIND_FENCE,
        KIND_FENCE_I,
        KIND_FAULT     // traps at commit with fault_cause and imm as mtval
    } uop_kind_t;

    typedef enum logic [1:0] {
        A_RS1,  // register rs1
        A_PC,   // the instruction's PC (AUIPC)
        A_ZERO  // zero (LUI)
    } alu_a_select_t;

    // Conditional-branch comparison, equal to funct3: bit 0 inverts.
    typedef enum logic [2:0] {
        CONDITION_EQ  = 3'b000,
        CONDITION_NE  = 3'b001,
        CONDITION_LT  = 3'b100,
        CONDITION_GE  = 3'b101,
        CONDITION_LTU = 3'b110,
        CONDITION_GEU = 3'b111
    } branch_condition_t;

    // Decode to execute: one micro-op (gem5 MinorDynInst after decode).
    typedef struct packed {
        logic valid;
        word_t pc;
        word_t instruction; // as fetched, for the retirement record and mtval
        logic compressed; // the sequential PC is pc+2
        stream_t stream;
        prediction_t prediction;
        logic tried_predict;
        logic predicted_taken;
        word_t predicted_target;
        predictor_id_t predictor_id;
        fu_class_t fu_class; // functional-unit class that times this micro-op
        // The micro-op occupies no functional unit (gem5 No_OpClass), and
        // fu_class is ignored. It issues without a scoreboard check and
        // completes at the head of the in-flight queue: at once, or, for a kind
        // the system unit executes, in the cycle in which that unit reports
        // done. A completion with an exception is a trap entry; any other is a
        // retirement.
        logic no_cost;
        // The micro-op takes the first free functional unit of any class and
        // that unit's latency (gem5 times a fetch fault this way).
        logic any_unit;
        uop_kind_t kind;
        // read_rs1/read_rs2 and write_rd are low for x0, so x0 never creates
        // a dependency or a write.
        logic read_rs1;
        logic read_rs2;
        logic write_rd;
        regidx_t rs1;
        regidx_t rs2;
        regidx_t rd;
        word_t imm; // immediate, or mtval for KIND_FAULT
        aluop_t alu_op;
        alu_a_select_t alu_a;
        logic alu_b_imm; // ALU operand B is imm instead of rs2
        branch_condition_t condition;
        // gem5's call and return flags for the return-address stack: a jump
        // whose rd is x1 or x5 is a call; a JALR whose rs1 is x1 or x5 and
        // differs from a link rd is a return, as is MRET. Both can be set.
        logic is_call;
        logic is_return;
        mulop_t mul_op;
        divop_t div_op;
        access_size_t size; // load and store access size
        logic load_unsigned;
        csr_op_t csr_op;
        logic csr_immediate; // CSR operand is the zero-extended rs1 field in imm[4:0]
        logic csr_read; // low only for CSRRW/CSRRWI with rd x0, which skip the read
        logic csr_write; // the CSR write has an effect
        csridx_t csr_address;
        // Execute changes stream when this micro-op completes (gem5
        // IsSerializeAfter and IsSquashAfter). After its retirement, fetch
        // resumes at the sequential PC, or at mepc for an MRET, or stops for a
        // WFI that sleeps or halts. If it raises an exception instead, the
        // stream change is the trap entry and fetch resumes at the handler.
        logic serialize_after;
        logic [7:0] fault_cause; // mcause for KIND_FAULT
    } uop_t;

    typedef uop_t [EXECUTE_INPUT_WIDTH-1:0] uop_group_t;

    // gem5 BranchData::Reason. A stream change redirects fetch1 and makes
    // every stage discard the instructions of the old stream behind the one
    // that commits with it. An exception counts as a taken branch to the trap
    // handler, so its reason follows from the trapping instruction's
    // prediction. A serialize-after instruction (CSR access, FENCE.I, ECALL,
    // EBREAK, MRET, WFI) always changes stream: a terminal WFI as BRANCH_HALT, a
    // WFI that sleeps as BRANCH_SUSPEND, any other as BRANCH_UNPREDICTED, to
    // the next instruction, the handler or mepc.
    typedef enum logic [3:0] {
        BRANCH_NONE,           // no branch information this cycle
        BRANCH_CORRECT,        // predicted taken with the right target: trains the predictor
        BRANCH_UNPREDICTED,    // taken without a taken prediction, or serialize-after: stream change
        BRANCH_PREDICTION,     // fetch2 predicts taken: fetch1 follows, prediction number changes
        BRANCH_BAD_TARGET,     // predicted taken to the wrong target: stream change
        BRANCH_BAD_PREDICTION, // predicted taken, falls through: stream change
        BRANCH_INTERRUPT,      // interrupt entry, or the wake that ends a WFI sleep: stream change
        BRANCH_SUSPEND,        // WFI sleep: fetch stops until wake
        BRANCH_HALT            // terminal WFI: fetch stops until reset
    } branch_reason_t;

    function automatic logic branch_changes_stream(input branch_reason_t reason);
        return reason == BRANCH_UNPREDICTED || reason == BRANCH_BAD_TARGET ||
            reason == BRANCH_BAD_PREDICTION || reason == BRANCH_INTERRUPT ||
            reason == BRANCH_SUSPEND || reason == BRANCH_HALT;
    endfunction

    // Execute to fetch1 and fetch2 through BRANCH_DELAY registers, and
    // fetch2 to fetch1 for predictions (gem5 BranchData).
    typedef struct packed {
        branch_reason_t reason;
        stream_t new_stream;
        prediction_t new_prediction;
        word_t target; // next fetch PC
        // The instruction that commits with this branch information, for
        // predictor training: a branch, or one that traps or changes stream.
        // valid_instruction is low, and the fields after it are meaningless,
        // for an interrupt entry, a WFI wake and an instruction access fault.
        logic valid_instruction;
        logic tried_predict; // the predictor holds a record for predictor_id
        word_t pc;
        logic compressed;
        logic conditional;
        logic indirect;
        logic is_call;
        logic is_return;
        logic taken;
        predictor_id_t predictor_id;
    } branch_t;

    // Execute to the memory unit when a load or store fires with its
    // operands, in program order, at most one per cycle.
    typedef struct packed {
        logic valid;
        tag_t tag;
        stream_t stream;
        logic store;
        access_size_t size;
        logic load_unsigned;
        // The address is base + offset. Execute sends rs1 + imm in base and
        // zero in offset, so a user of the request adds the two.
        word_t base;
        word_t offset;
        word_t store_data; // rs2
    } memory_fire_t;

    // Memory unit to execute: the oldest access that can commit (gem5
    // LSQ::findResponse). For a store, valid also requires store-buffer room.
    typedef struct packed {
        logic valid;
        tag_t tag;
        logic store;
        word_t load_value; // sign- or zero-extended load result
        logic fault;
        logic [7:0] fault_cause;
        word_t address; // original byte address; mtval on a fault
        logic [3:0] read_mask; // byte lanes within address & ~3, for the retirement record
        logic [3:0] write_mask;
        word_t read_value; // raw masked bytes within address & ~3
        word_t write_value;
    } memory_response_t;

    // A result that reaches waiting operands and the completion buffer:
    // driven combinationally during the unit's last compute cycle.
    typedef struct packed {
        logic valid;
        tag_t tag;
        word_t value;
    } result_t;

    // Execute to the system unit for the micro-op at the head of the
    // in-flight queue.
    typedef struct packed {
        logic valid;
        uop_kind_t kind;
        word_t pc;
        word_t instruction; // as fetched, for mtval of an illegal CSR access
        logic compressed;
        csr_op_t csr_op;
        logic csr_read;
        logic csr_write;
        csridx_t csr_address;
        logic csr_legal; // KIND_CSR: the CSR exists and csr_write names no read-only one
        word_t operand; // rs1 value, or the zero-extended immediate
    } system_request_t;

    // System unit to execute, valid in the cycle done is high.
    typedef struct packed {
        logic done; // the request completes this cycle
        word_t value; // CSR read data for rd
        logic exception; // the instruction traps instead of committing
        logic [7:0] cause;
        word_t tval;
        logic redirect; // commit continues at target (MRET)
        word_t target;
        logic suspend; // WFI: stop fetch until wake
        logic halt; // terminal WFI
    } system_response_t;

    // Execute to the system unit: enter a trap for the instruction at pc.
    typedef struct packed {
        logic valid;
        logic interrupt;
        logic [7:0] cause;
        word_t pc; // mepc
        word_t tval;
    } trap_request_t;

    // One committed micro-op or trap entry, for the retirement reporter. rd and
    // rd_value are meaningful only with write_rd, the memory fields only with
    // memory.
    typedef struct packed {
        logic valid;
        word_t pc;
        word_t instruction;
        word_t pc_after;
        logic trap;
        word_t cause;
        logic write_rd;
        regidx_t rd;
        word_t rd_value;
        logic memory;
        word_t memory_address;
        logic [3:0] read_mask;
        logic [3:0] write_mask;
        word_t read_value;
        word_t write_value;
        logic halt;
    } commit_record_t;
endpackage
`endif // PIPELINE_PKG_VH
