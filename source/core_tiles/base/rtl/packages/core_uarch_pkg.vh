`ifndef CORE_UARCH_PKG_VH
`define CORE_UARCH_PKG_VH
`include "riscv_pkg.vh"
`include "core_memory_pkg.vh"
`include "core_config.vh"
package core_uarch_pkg;
  import riscv_pkg::*;

    // E restricts integer operands to x0-x15; M builds both arithmetic units;
    // A adds LR/SC, the AMOs and the MEM-stage AMO ALU; C builds the 16-bit
    // fetch and decode path.
    parameter bit E_EXTENSION = `PRISM_ISA_E;
    parameter bit M_EXTENSION = `PRISM_ISA_M;
    parameter bit A_EXTENSION = `PRISM_ISA_A;
    parameter bit C_EXTENSION = `PRISM_ISA_C;
    localparam int REGISTER_COUNT = E_EXTENSION ? 16 : 32;
    localparam bit EVENT_COUNTERS = `PRISM_CORE_EVENT_COUNTERS;
    localparam csridx_t CSR_CONTROL_TRANSFERS = 12'hfc0;
    localparam csridx_t CSR_REDIRECTS = 12'hfc1;
    localparam csridx_t CSR_FETCH_WAITS = 12'hfc2;
    localparam csridx_t CSR_DATA_WAITS = 12'hfc3;

    typedef struct packed {
        logic transfer;
        logic redirect;
        logic fetch_wait;
        logic data_wait;
    } performance_events_t;

    parameter int DIV_BITS = `PRISM_CORE_DIV_BITS; // Quotient bits computed per divider iteration.
    // Register stages between the AMO ALU and the D-cache write data: 0 or 1.
    // With 1, every store's write data comes from a MEM register and an AMO's
    // write starts one cycle later. AMOSWAP's write never waits for the ALU.
    parameter int AMO_ALU_CYCLES = `PRISM_CORE_AMO_ALU_CYCLES;
    // LR/SC reservation set: the naturally aligned block of this many bytes
    // that holds the LR's word, a power of two of at least 4. Spike
    // comparison reads this value and reserves the same block.
    parameter int RESERVATION_BYTES = `PRISM_CORE_RESERVATION_BYTES;

    // MISA.A/C/E/I/M are bits 0/2/4/8/12.
    localparam logic [25:0] ISA_EXTENSIONS = 26'(A_EXTENSION) | (26'(C_EXTENSION) << 2) |
        (E_EXTENSION ? (26'd1 << 4) : (26'd1 << 8)) | (26'(M_EXTENSION) << 12);
    localparam string ISA_MARCH = {"rv32", E_EXTENSION ? "e" : "i", M_EXTENSION ? "m" : "",
        A_EXTENSION ? "a" : "", C_EXTENSION ? "c" : "", "_zicsr_zifencei"};

    // Low PC bits that instruction alignment keeps zero: 2-byte alignment
    // with C, 4-byte alignment otherwise.
    localparam int PC_ZERO_BITS = C_EXTENSION ? 1 : 2;
    localparam string ISA_CUSTOM_EXTENSIONS = "";

  localparam int ISSUE_LANES = 1; // Scalar pipeline width.

  // Stored CSR state for this core; MISA and MHARTID are constants.
  typedef struct packed {
    word_t mstatus;
    word_t mie;
    word_t mtvec;
    word_t mscratch;
    word_t mepc;
    word_t mcause;
    word_t mtval;
    word_t mip;
    word_t mwberr; // [31:2] first lost line, [1] OVERFLOW, [0] VALID
    logic [63:0] mcycle;
    logic [63:0] minstret;
  } csr_state_t;

  // Addresses that exist on Base. Decode raises an illegal-instruction trap
  // for any other address, and for a write to a read-only (0xCxx/0xFxx) one.
  function automatic logic csr_implemented(input csridx_t address);
    case (address)
      CSR_CONTROL_TRANSFERS, CSR_REDIRECTS, CSR_FETCH_WAITS, CSR_DATA_WAITS: begin
        return EVENT_COUNTERS;
      end

      CSR_MSTATUS, CSR_MISA, CSR_MIE, CSR_MTVEC, CSR_MSTATUSH, CSR_MSCRATCH,
      CSR_MEPC, CSR_MCAUSE, CSR_MTVAL, CSR_MIP, CSR_MCYCLE, CSR_MINSTRET,
      CSR_MCYCLEH, CSR_MINSTRETH, CSR_MHARTID, CSR_MWBERR,
      12'h306, 12'h30A, 12'h31A, 12'h320, // mcounteren, menvcfg(h), mcountinhibit: zero
      12'hC00, 12'hC02, 12'hC80, 12'hC82, // cycle, instret and high halves
      12'hF11, 12'hF12, 12'hF13, 12'hF15: begin // vendor, arch, impl, config: zero
        return 1'b1;
      end

      default: begin
        return 1'b0;
      end
    endcase
  endfunction

  // Software-write result as observed by a subsequent CSR read. Shared by
  // CSR storage and bypass logic, so forwarded values obey the same WARL rules.
  function automatic word_t csr_apply_write(
      input csridx_t address,
      input word_t old_value,
      input word_t write_value
  );
    case (address)
      CSR_MSTATUS: begin
        return (write_value & (MSTATUS_MIE_MASK | MSTATUS_MPIE_MASK)) |
                          MSTATUS_MPP_MASK;
      end

      CSR_MSTATUSH: begin
        return '0;
      end

      CSR_MIE: begin
        return write_value & MIE_MACHINE_MASK;
      end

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

      // Fixed, hardware-controlled, read-only, and unimplemented addresses.
      default: begin
        return old_value;
      end
    endcase
  endfunction

  // Access size: WORD=4 bytes, BYTE=1, HALF=2. Zero-initialized metadata
  // selects WORD; the hart checks natural alignment before the cache access.
  typedef core_memory_pkg::access_size_t access_size_t;
    localparam access_size_t ACCESS_WORD = core_memory_pkg::ACCESS_WORD;
    localparam access_size_t ACCESS_BYTE = core_memory_pkg::ACCESS_BYTE;
    localparam access_size_t ACCESS_HALF = core_memory_pkg::ACCESS_HALF;
  // Encodings are shared by decode and the combinational ALU.
  parameter AOP_W     = 4;

  typedef enum logic [AOP_W-1:0] {
    ALU_SLL     = 4'b0000, // Logical left shift
    ALU_SRL     = 4'b0001, // Logical right shift
    ALU_SRA     = 4'b0010, // Sign-filling right shift
    ALU_ADD     = 4'b0011,
    ALU_SUB     = 4'b0100,
    ALU_AND     = 4'b0101,
    ALU_OR      = 4'b0110,
    ALU_XOR     = 4'b0111,
    ALU_SLT     = 4'b1010, // Signed less-than, returned as 0/1
    ALU_SLTU    = 4'b1011 // Unsigned less-than, returned as 0/1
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

  // AMO write value from the old memory word and rs2. SWAP writes rs2 and
  // bypasses amo_alu; MIN/MAX compare signed, MINU/MAXU unsigned.
  typedef enum logic [3:0] {
    AMO_SWAP = 4'd0,
    AMO_ADD  = 4'd1,
    AMO_XOR  = 4'd2,
    AMO_AND  = 4'd3,
    AMO_OR   = 4'd4,
    AMO_MIN  = 4'd5,
    AMO_MAX  = 4'd6,
    AMO_MINU = 4'd7,
    AMO_MAXU = 4'd8
  } amo_op_t;

  // Instruction funct3[1:0]: bit 0 selects unsigned, bit 1 remainder.
  typedef enum logic [1:0] {
    DIV_SIGNED   = 2'b00, // DIV
    DIV_UNSIGNED = 2'b01, // DIVU
    REM_SIGNED   = 2'b10, // REM
    REM_UNSIGNED = 2'b11  // REMU
  } divop_t;
    typedef enum logic [2:0] {
        ALU_OUT         = 3'b000, // Arithmetic/address result
        MEM_DATA        = 3'b001, // Completed load value, extended by the hart
        RETURN_ADDRESS  = 3'b010, // Sequential PC: pc+2 after a 16-bit instruction, pc+4 otherwise
        R_IMMEDIATE     = 3'b011, // Decoded upper immediate for LUI
        CSR             = 3'b100, // Old CSR value returned to integer rd
        MUL_OUT         = 3'b101, // Multiplier result, completed in MEM
        DIV_OUT         = 3'b110 // Divider result, completed in MEM
    } register_source_t;

    typedef enum logic [1:0] {
        CSR_WRITE = 2'b00, // Replace with operand
        CSR_SET   = 2'b01, // Old value OR operand
        CSR_CLEAR = 2'b10 // Old value AND complemented operand
    } csr_op_t;

    typedef enum logic [1:0] {
        CONTINUE        = 2'b00, // Sequential PC
        BRANCH          = 2'b01 // Resolved/predicted target
    } pcSRC_t;

    // Exactly one of the saved operand, MEM result or WB result is selected.
    typedef struct packed {
        logic saved;
        logic memory;
        logic writeback;
    } forward_grants_t;

    localparam string PREDICTOR = `PRISM_CORE_PREDICTOR;
    localparam int BHT_INDEX_W = `PRISM_CORE_BHT_INDEX_W;
    localparam int BHT_COUNTER_BITS = `PRISM_CORE_BHT_COUNTER_BITS;
    localparam string BTB = `PRISM_CORE_BTB;
    localparam int BTB_INDEX_W = `PRISM_CORE_BTB_INDEX_W;

    // Payload loads are separate from these occupancy actions: a late redirect
    // invalidates one bit without gating or clearing the wide payload flops.
    // HOLD preserves occupancy, LOAD sets it, INVALIDATE clears it. Payload
    // capture is independently controlled by pipeline_register.load_enable.
    typedef enum logic [1:0] {STAGE_HOLD, STAGE_LOAD, STAGE_INVALIDATE} stage_action_t;

    typedef logic [BHT_COUNTER_BITS-1:0] bht_path_t;
    localparam bht_path_t STAY_S = '0;
    localparam bht_path_t TAKE_S = '1;
    localparam bht_path_t TAKE_W = bht_path_t'(1 << (BHT_COUNTER_BITS - 1));
    localparam bht_path_t STAY_W = TAKE_W - 1'b1;

    typedef struct packed {
        bht_path_t path;
        logic tracked; // First outcome initializes the counter near its midpoint.
    } bht_entry_t;
endpackage
`endif // CORE_UARCH_PKG_VH
