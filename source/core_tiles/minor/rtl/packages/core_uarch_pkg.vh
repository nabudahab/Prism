`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "core_config.vh"

// Minor implementation parameters. The pipeline has gem5 MinorCPU's stages
// and scheduling rules, and each parameter below has the meaning of the gem5
// parameter named beside it, so one set of values describes both this RTL and
// a gem5 MinorCPU run (docs/minor.md gives the mapping).
package core_uarch_pkg;
    import riscv_pkg::*;

    // M builds the multiply and divide units; C builds 16-bit instruction
    // extraction in fetch2 and expansion in decode. Execute requires C: it
    // checks taken targets for 2-byte alignment only. The RTL fixes A off:
    // decode takes every LR, SC and AMO encoding as an illegal instruction, so
    // ISA_MARCH and MISA leave A out whatever the manifest requests.
    parameter bit E_EXTENSION = `PRISM_ISA_E;
    parameter bit M_EXTENSION = `PRISM_ISA_M;
    parameter bit C_EXTENSION = `PRISM_ISA_C;
    localparam int REGISTER_COUNT = E_EXTENSION ? 16 : 32;

    // MISA.C/E/I/M are bits 2/4/8/12.
    localparam logic [25:0] ISA_EXTENSIONS = (26'(C_EXTENSION) << 2) |
        (E_EXTENSION ? (26'd1 << 4) : (26'd1 << 8)) | (26'(M_EXTENSION) << 12);
    localparam string ISA_MARCH = {"rv32", E_EXTENSION ? "e" : "i", M_EXTENSION ? "m" : "",
        C_EXTENSION ? "c" : "", "_zicsr_zifencei"};
    localparam string ISA_CUSTOM_EXTENSIONS = "";

    // Low PC bits that instruction alignment keeps zero: 2-byte alignment
    // with C, 4-byte alignment otherwise.
    localparam int PC_ZERO_BITS = C_EXTENSION ? 1 : 2;

    // Front end.
    // Bytes per fetch1 line request (fetch1LineSnapWidth and fetch1LineWidth).
    // Must be 8: a line is one beat of the instruction cache's read port.
    parameter int FETCH1_LINE_BYTES = `PRISM_CORE_FETCH1_LINE_BYTES;
    // Line requests in flight between fetch1 and the instruction cache
    // (fetch1FetchLimit).
    parameter int FETCH1_FETCH_LIMIT = `PRISM_CORE_FETCH1_FETCH_LIMIT;
    // Lines buffered at fetch2's input (fetch2InputBufferSize).
    parameter int FETCH2_INPUT_BUFFER = `PRISM_CORE_FETCH2_INPUT_BUFFER;
    // Instructions fetch2 and decode pass on per cycle (decodeInputWidth).
    parameter int DECODE_WIDTH = `PRISM_CORE_DECODE_WIDTH;
    // Groups of DECODE_WIDTH instructions buffered at decode's input
    // (decodeInputBufferSize).
    parameter int DECODE_INPUT_BUFFER = `PRISM_CORE_DECODE_INPUT_BUFFER;

    // Execute.
    // Micro-ops decode passes to execute per cycle (executeInputWidth).
    parameter int EXECUTE_INPUT_WIDTH = `PRISM_CORE_EXECUTE_INPUT_WIDTH;
    // Groups of EXECUTE_INPUT_WIDTH micro-ops buffered at execute's input
    // (executeInputBufferSize).
    parameter int EXECUTE_INPUT_BUFFER = `PRISM_CORE_EXECUTE_INPUT_BUFFER;
    parameter int ISSUE_LIMIT = `PRISM_CORE_ISSUE_LIMIT; // executeIssueLimit
    parameter int MEM_ISSUE_LIMIT = `PRISM_CORE_MEM_ISSUE_LIMIT; // executeMemoryIssueLimit
    parameter int COMMIT_LIMIT = `PRISM_CORE_COMMIT_LIMIT; // executeCommitLimit
    // In-flight micro-ops, from the oldest, that execute's commit loop examines
    // per cycle, which bounds how many leave the in-flight queue in one (RTL
    // only: gem5's loop discards wrong-path micro-ops without a bound). From
    // COMMIT_LIMIT to INFLIGHT_DEPTH.
    parameter int COMMIT_LANES = `PRISM_CORE_COMMIT_LANES;
    // executeMemoryCommitLimit; must be 1, since the LSQ presents one
    // response per cycle.
    parameter int MEM_COMMIT_LIMIT = `PRISM_CORE_MEM_COMMIT_LIMIT;
    // Register stages on the branch path from execute to fetch1 and fetch2
    // (executeBranchDelay).
    parameter int BRANCH_DELAY = `PRISM_CORE_BRANCH_DELAY;

    // Functional-unit pool. Issue searches the units in this order: INT_UNITS
    // integer units, MUL_UNITS multipliers, the divider, the memory unit, the
    // miscellaneous unit. For each class, OP_LAT is the unit's pipeline length
    // in cycles from issue to the earliest commit (MinorFU.opLat) and SRC_LAT
    // is the number of cycles after issue by which the unit needs its source
    // registers (MinorFUTiming.srcRegsRelativeLats, one value for all sources).
    parameter int INT_UNITS = `PRISM_CORE_INT_UNITS;
    parameter int INT_OP_LAT = `PRISM_CORE_INT_OP_LAT;
    parameter int INT_SRC_LAT = `PRISM_CORE_INT_SRC_LAT;
    parameter int MUL_UNITS = `PRISM_CORE_MUL_UNITS; // at least 1 with M
    parameter int MUL_OP_LAT = `PRISM_CORE_MUL_OP_LAT;
    parameter int MUL_SRC_LAT = `PRISM_CORE_MUL_SRC_LAT;
    parameter int DIV_OP_LAT = `PRISM_CORE_DIV_OP_LAT;
    // Cycles between two issues to the divider (MinorFU.issueLat). The
    // divider holds one operation, so this is at least DIV_OP_LAT.
    parameter int DIV_ISSUE_LAT = `PRISM_CORE_DIV_ISSUE_LAT;
    parameter int DIV_SRC_LAT = `PRISM_CORE_DIV_SRC_LAT;
    parameter int DIV_BITS = `PRISM_CORE_DIV_BITS; // Quotient bits per divider iteration.
    parameter int MEM_OP_LAT = `PRISM_CORE_MEM_OP_LAT;
    parameter int MEM_SRC_LAT = `PRISM_CORE_MEM_SRC_LAT;
    // Cycles after MEM_OP_LAT at which the scoreboard assumes a load's result
    // (MinorFUTiming.extraAssumedLat). Zero makes consumers wait for the
    // load's commit.
    parameter int MEM_EXTRA_ASSUMED_LAT = `PRISM_CORE_MEM_EXTRA_ASSUMED_LAT;
    parameter int MISC_OP_LAT = `PRISM_CORE_MISC_OP_LAT;

    // Memory queues (executeLSQRequestsQueueSize, executeLSQTransfersQueueSize,
    // executeLSQStoreBufferSize).
    parameter int LSQ_REQUESTS = `PRISM_CORE_LSQ_REQUESTS;
    parameter int LSQ_TRANSFERS = `PRISM_CORE_LSQ_TRANSFERS;
    parameter int STORE_BUFFER = `PRISM_CORE_STORE_BUFFER;
    // Cycles from a load's entry into the LSQ to its completion when the
    // store buffer supplies all its bytes. 0 completes it in the entry cycle,
    // as gem5 does; 1 registers the forwarded data, which takes the address
    // adder and the store-buffer search out of the commit decision.
    parameter int LSQ_FORWARD_LAT = `PRISM_CORE_LSQ_FORWARD_LAT;
    // 1: an integer, multiply or divide unit whose oldest waiting operation
    // needs the load data on memory_result starts it in that cycle, so an
    // integer consumer of a load that arrives later than the scoreboard
    // assumed can commit in the load's commit cycle, as in gem5. 0: the
    // unit captures the data and starts a cycle later, which takes the
    // D-cache data out of the units' combinational inputs.
    parameter int LOAD_USE_BYPASS = `PRISM_CORE_LOAD_USE_BYPASS;

    // Branch prediction in fetch2: a table of BP_COUNTERS two-bit counters
    // indexed by PC, a direct-mapped BTB and a return-address stack.
    parameter int BP_COUNTERS = `PRISM_CORE_BP_COUNTERS;
    parameter int BTB_ENTRIES = `PRISM_CORE_BTB_ENTRIES;
    parameter int RAS_ENTRIES = `PRISM_CORE_RAS_ENTRIES;

    // Functional-unit classes, in pool order.
    typedef enum logic [2:0] {
        FU_INT  = 3'd0,
        FU_MUL  = 3'd1,
        FU_DIV  = 3'd2,
        FU_MEM  = 3'd3,
        FU_MISC = 3'd4
    } fu_class_t;

    localparam int MUL_UNIT_COUNT = M_EXTENSION ? MUL_UNITS : 0;
    localparam int DIV_UNIT_COUNT = M_EXTENSION ? 1 : 0;
    localparam int FU_COUNT = INT_UNITS + MUL_UNIT_COUNT + DIV_UNIT_COUNT + 2;
    // Unit indices by class: [0, INT_UNITS) integer, then the multipliers,
    // the divider, the memory unit and the miscellaneous unit.
    localparam int FU_FIRST_MUL = INT_UNITS;
    localparam int FU_FIRST_DIV = FU_FIRST_MUL + MUL_UNIT_COUNT;
    localparam int FU_MEM_INDEX = FU_FIRST_DIV + DIV_UNIT_COUNT;
    localparam int FU_MISC_INDEX = FU_MEM_INDEX + 1;
    localparam int FU_W = $clog2(FU_COUNT);

    function automatic fu_class_t fu_class_of(input int index);
        if (index < FU_FIRST_MUL) begin
            return FU_INT;
        end
        else if (index < FU_FIRST_DIV) begin
            return FU_MUL;
        end
        else if (index < FU_MEM_INDEX) begin
            return FU_DIV;
        end
        else if (index == FU_MEM_INDEX) begin
            return FU_MEM;
        end
        else begin
            return FU_MISC;
        end
    endfunction

    function automatic int fu_op_lat(input fu_class_t unit);
        case (unit)
            FU_INT: begin
                return INT_OP_LAT;
            end

            FU_MUL: begin
                return MUL_OP_LAT;
            end

            FU_DIV: begin
                return DIV_OP_LAT;
            end

            FU_MEM: begin
                return MEM_OP_LAT;
            end

            default: begin
                return MISC_OP_LAT;
            end
        endcase
    endfunction

    function automatic int fu_src_lat(input fu_class_t unit);
        case (unit)
            FU_INT: begin
                return INT_SRC_LAT;
            end

            FU_MUL: begin
                return MUL_SRC_LAT;
            end

            FU_DIV: begin
                return DIV_SRC_LAT;
            end

            FU_MEM: begin
                return MEM_SRC_LAT;
            end

            // The miscellaneous unit has no timing entry, so its sources
            // must have returned by the issue cycle.
            default: begin
                return 0;
            end
        endcase
    endfunction

    function automatic int fu_issue_lat(input fu_class_t unit);
        return unit == FU_DIV ? DIV_ISSUE_LAT : 1;
    endfunction

    // Cycles from issue at which the scoreboard marks a unit's destination
    // register returned: opLat, plus extraAssumedLat for the memory unit.
    function automatic int fu_return_lat(input fu_class_t unit);
        return fu_op_lat(unit) + (unit == FU_MEM ? MEM_EXTRA_ASSUMED_LAT : 0);
    endfunction

    // A unit captures its operands by the end of cycle issue+FIRE_LAT-1 and
    // computes from cycle issue+FIRE_LAT with registered operands.
    function automatic int fu_fire_lat(input fu_class_t unit);
        return fu_src_lat(unit) > 1 ? fu_src_lat(unit) : 1;
    endfunction

    // Compute cycles each unit has between firing and the cycle the
    // scoreboard promises its result, by which the result is registered.
    localparam int INT_STAGES = INT_OP_LAT - (INT_SRC_LAT > 1 ? INT_SRC_LAT : 1);
    localparam int MUL_STAGES = MUL_OP_LAT - (MUL_SRC_LAT > 1 ? MUL_SRC_LAT : 1);
    localparam int DIV_STAGES = DIV_OP_LAT - (DIV_SRC_LAT > 1 ? DIV_SRC_LAT : 1);
    // Divider cycles: the firing cycle, which registers the operand magnitudes
    // and the first quotient bits, and one iteration per DIV_BITS quotient
    // bits. The last iteration also applies the signs.
    localparam int DIV_CYCLES = (32 + DIV_BITS - 1) / DIV_BITS + 1;

    // The largest latency and input buffer execute accepts, and the largest
    // number of units in a class and of entries in an LSQ queue. They keep the
    // depths and widths derived from these values representable.
    localparam int SIZE_MOST = 127;
    localparam int COUNT_MOST = 32;

    function automatic logic in_range(input int value, input int least, input int most);
        return value >= least && value <= most;
    endfunction

    // In-flight queue capacity: one entry per functional-unit pipeline slot,
    // per memory access that left its unit for the LSQ, and per micro-op of
    // one issue group that occupies no unit. Issue stops while it is full.
    localparam int INFLIGHT_DEPTH = INT_UNITS * INT_OP_LAT + MUL_UNIT_COUNT * MUL_OP_LAT +
        DIV_UNIT_COUNT * DIV_OP_LAT + MEM_OP_LAT + MISC_OP_LAT +
        LSQ_REQUESTS + LSQ_TRANSFERS + ISSUE_LIMIT;

    function automatic int larger(input int a, input int b);
        return a > b ? a : b;
    endfunction

    // Micro-op tags that stay free behind a full in-flight queue: one for each
    // micro-op an issue group can add, and at least the two whose record slots
    // issue writes before it decides.
    localparam int SPARE_TAGS = larger(ISSUE_LIMIT, 2);
    localparam int TAG_W = $clog2(INFLIGHT_DEPTH + SPARE_TAGS);
    // Widest scoreboard countdown: the largest return latency of any class.
    localparam int RETURN_LAT_MAX = larger(larger(INT_OP_LAT, MUL_OP_LAT),
        larger(larger(DIV_OP_LAT, MISC_OP_LAT), MEM_OP_LAT + MEM_EXTRA_ASSUMED_LAT));

    // Retirement records published per cycle. The build reads this constant
    // to size the tile's retirement report.
    localparam int RETIREMENT_LANES = COMMIT_LIMIT;

    // Access size: WORD=4 bytes, BYTE=1, HALF=2.
    typedef core_memory_pkg::access_size_t access_size_t;
    localparam access_size_t ACCESS_WORD = core_memory_pkg::ACCESS_WORD;
    localparam access_size_t ACCESS_BYTE = core_memory_pkg::ACCESS_BYTE;
    localparam access_size_t ACCESS_HALF = core_memory_pkg::ACCESS_HALF;

    // Encodings are shared by decode and the combinational ALU.
    parameter AOP_W = 4;

    typedef enum logic [AOP_W-1:0] {
        ALU_SLL  = 4'b0000, // Logical left shift
        ALU_SRL  = 4'b0001, // Logical right shift
        ALU_SRA  = 4'b0010, // Sign-filling right shift
        ALU_ADD  = 4'b0011,
        ALU_SUB  = 4'b0100,
        ALU_AND  = 4'b0101,
        ALU_OR   = 4'b0110,
        ALU_XOR  = 4'b0111,
        ALU_SLT  = 4'b1010, // Signed less-than, returned as 0/1
        ALU_SLTU = 4'b1011  // Unsigned less-than, returned as 0/1
    } aluop_t;

    // Zmmul operation, equal to the instruction's funct3[1:0]. LOW returns
    // product bits [31:0]; the others return bits [63:32] with the named
    // rs1/rs2 signedness (S = signed, U = unsigned).
    typedef enum logic [1:0] {
        MUL_LOW     = 2'b00, // MUL
        MUL_HIGH_SS = 2'b01, // MULH
        MUL_HIGH_SU = 2'b10, // MULHSU
        MUL_HIGH_UU = 2'b11  // MULHU
    } mulop_t;

    // Instruction funct3[1:0]: bit 0 selects unsigned, bit 1 remainder.
    typedef enum logic [1:0] {
        DIV_SIGNED   = 2'b00, // DIV
        DIV_UNSIGNED = 2'b01, // DIVU
        REM_SIGNED   = 2'b10, // REM
        REM_UNSIGNED = 2'b11  // REMU
    } divop_t;

    typedef enum logic [1:0] {
        CSR_WRITE = 2'b00, // Replace with operand
        CSR_SET   = 2'b01, // Old value OR operand
        CSR_CLEAR = 2'b10  // Old value AND complemented operand
    } csr_op_t;

    // Machine CSRs. Minor implements Base's set with Base's reset values and
    // WARL rules; system_unit and csr_file own the state.

    // Stored CSR state; MISA and MHARTID are constants.
    typedef struct packed {
        word_t mstatus;
        word_t mie;
        word_t mtvec;
        word_t mscratch;
        word_t mepc;
        word_t mcause;
        word_t mtval;
        word_t mip; // device levels sampled each cycle; WBEIP comes from mwberr
        word_t mwberr; // [31:2] first lost line, [1] OVERFLOW, [0] VALID
        logic [63:0] mcycle;
        logic [63:0] minstret;
    } csr_state_t;

    // Addresses that exist. An access to any other address, and a write to a
    // read-only (0xCxx/0xFxx) one, is an illegal instruction.
    function automatic logic csr_implemented(input csridx_t address);
        case (address)
            CSR_MSTATUS, CSR_MISA, CSR_MIE, CSR_MTVEC, CSR_MSTATUSH, CSR_MSCRATCH,
            CSR_MEPC, CSR_MCAUSE, CSR_MTVAL, CSR_MIP, CSR_MCYCLE, CSR_MINSTRET,
            CSR_MCYCLEH, CSR_MINSTRETH, CSR_MHARTID, CSR_MWBERR,
            12'h306, 12'h30A, 12'h31A, 12'h320, // mcounteren, menvcfg(h), mcountinhibit: zero
            12'hC00, 12'hC02, 12'hC80, 12'hC82, // cycle, instret and their high halves
            12'hF11, 12'hF12, 12'hF13, 12'hF15: begin // vendor, arch, impl, config: zero
                return 1'b1;
            end

            default: begin
                return 1'b0;
            end
        endcase
    endfunction

    // CSRRW/CSRRS/CSRRC result before the WARL rules of csr_apply_write.
    function automatic word_t csr_operate(input csr_op_t op, input word_t old_value, input word_t operand);
        case (op)
            CSR_SET: begin
                return old_value | operand;
            end

            CSR_CLEAR: begin
                return old_value & ~operand;
            end

            default: begin
                return operand;
            end
        endcase
    endfunction

    // Value a software write leaves in the CSR, as a later read sees it.
    function automatic word_t csr_apply_write(
        input csridx_t address,
        input word_t old_value,
        input word_t write_value
    );
        case (address)
            // MIE and MPIE are writable; MPP reads machine mode; other bits read zero.
            CSR_MSTATUS: begin
                return (write_value & (MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK)) | MSTATUS_MPP_MASK;
            end

            CSR_MIE: begin
                return write_value & MIE_MACHINE_MASK;
            end

            // Direct mode only.
            CSR_MTVEC: begin
                return {write_value[31:2], 2'b00};
            end

            CSR_MEPC: begin
                return {write_value[31:PC_ZERO_BITS], PC_ZERO_BITS'(0)};
            end

            CSR_MSCRATCH, CSR_MCAUSE, CSR_MTVAL,
            CSR_MCYCLE, CSR_MCYCLEH, CSR_MINSTRET, CSR_MINSTRETH: begin
                return write_value;
            end

            // Software can only clear VALID and OVERFLOW; LINE is read-only.
            CSR_MWBERR: begin
                return {old_value[31:2], old_value[1:0] & write_value[1:0]};
            end

            // MSTATUSH, MIP, the constant and read-only addresses.
            default: begin
                return old_value;
            end
        endcase
    endfunction
endpackage
`endif // CORE_UARCH_PKG_VH
