`ifndef RISCV_PKG_VH
`define RISCV_PKG_VH

// RV32 architectural widths, standard instruction encodings and formats.
package riscv_pkg;
    // Fixed RV32 word/instruction fields; changing these alone cannot widen RTL.
    parameter WORD_W    = 32;
    parameter WBYTES    = WORD_W/8;
    parameter OP_W      = 7;

    parameter REG_W     = 5;
    parameter CSR_REG_W = 12;
    parameter FUNC7_W    = OP_W;
    parameter FUNC3_W    = 3;
    parameter IMM_W_I    = 12;
    parameter IMM20_W    = 20;
    // Major opcode groups. LOAD selects all loads, STYPE all stores and AMO
    // the atomic opcode space, with LR/SC funct5 values below.
    typedef enum logic [OP_W-1:0] {
        RTYPE     = 7'b0110011,
        ITYPE     = 7'b0010011,
        LOAD      = 7'b0000011,
        JALR      = 7'b1100111,
        STYPE     = 7'b0100011,
        BTYPE     = 7'b1100011,
        JAL       = 7'b1101111,
        LUI       = 7'b0110111,
        AUIPC     = 7'b0010111,
        AMO       = 7'b0101111,
        SYSTEM    = 7'b1110011
    } opcode_t;

    typedef enum logic[4:0] {
        LR = 5'h02,
        SC = 5'h03
    } funct5_atomic_t;

    // Register arithmetic funct3. funct7 distinguishes ADD/SUB and SRL/SRA.
    typedef enum logic [FUNC3_W-1:0] {
        SLL     = 3'h1,
        SRL_SRA = 3'h5,
        ADD_SUB = 3'h0,
        AND     = 3'h7,
        OR      = 3'h6,
        XOR     = 3'h4,
        SLT     = 3'h2,
        SLTU    = 3'h3
    } funct3_r_t;

    // Immediate arithmetic; shift forms use the high immediate bits as funct7.
    typedef enum logic [FUNC3_W-1:0] {
        ADDI    = 3'h0,
        XORI    = 3'h4,
        ORI     = 3'h6,
        ANDI    = 3'h7,
        SLLI    = 3'h1,
        SRLI_SRAI = 3'h5,
        SLTI    = 3'h2,
        SLTIU   = 3'h3
    } funct3_i_t;

    // Load width and extension: B/H/W are 1/2/4 bytes; U zero-extends.
    typedef enum logic [FUNC3_W-1:0] {
        LB      = 3'h0,
        LH      = 3'h1,
        LW      = 3'h2,
        LBU     = 3'h4,
        LHU     = 3'h5
    } funct3_ld_t;

    // Store width: B/H/W select 1/2/4 bytes from the low source bits.
    typedef enum logic [FUNC3_W-1:0] {
        SB      = 3'h0,
        SH      = 3'h1,
        SW      = 3'h2
    } funct3_s_t;

    // Branch predicates: EQ/NE equality; LT/GE signed; LTU/GEU unsigned.
    typedef enum logic [FUNC3_W-1:0] {
        BEQ     = 3'h0,
        BNE     = 3'h1,
        BLT     = 3'h4,
        BGE     = 3'h5,
        BLTU    = 3'h6,
        BGEU    = 3'h7
    } funct3_b_t;

    // PRIV selects ECALL/EBREAK/MRET/WFI by full encoding. CSR RW replaces,
    // RS sets and RC clears bits; I forms take an unsigned five-bit zimm.
    typedef enum logic [FUNC3_W-1:0] {
        PRIV      = 3'b000,
        CSRRW     = 3'b001,
        CSRRS     = 3'b010,
        CSRRC     = 3'b011,
        CSRRWI    = 3'b101,
        CSRRSI    = 3'b110,
        CSRRCI    = 3'b111
    } funct3_system_t;

    // funct7 extension to register arithmetic. MULDIV selects the M/Zmmul
    // forms, with funct3 choosing MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU.
    typedef enum logic [FUNC7_W-1:0] {
        ADD     = 7'h00,
        MULDIV  = 7'h01
    } funct7_r_t;

    // funct7 that selects SRA over SRL.
    typedef enum logic [FUNC7_W-1:0] {
        SRA     = 7'h20
    } funct7_sh_t;

    typedef logic [REG_W-1:0] regidx_t; // integer register index, x0..x31
    typedef logic [CSR_REG_W-1:0] csridx_t; // CSR address, instruction[31:20]

    // Shared machine-level CSR encodings; each core decides which are implemented.
    // RV32 high-half counters use separate CSR addresses.
    typedef enum logic [CSR_REG_W-1:0] {
        CSR_MSTATUS   = 12'h300,
        CSR_MISA      = 12'h301,
        CSR_MIE       = 12'h304,
        CSR_MTVEC     = 12'h305,
        CSR_MSTATUSH  = 12'h310,
        CSR_MSCRATCH  = 12'h340,
        CSR_MEPC      = 12'h341,
        CSR_MCAUSE    = 12'h342,
        CSR_MTVAL     = 12'h343,
        CSR_MIP       = 12'h344,
        CSR_MCYCLE    = 12'hB00,
        CSR_MINSTRET  = 12'hB02,
        CSR_MCYCLEH   = 12'hB80,
        CSR_MINSTRETH = 12'hB82,
        CSR_MHARTID   = 12'hF14,
        CSR_MWBERR    = 12'h7C0  // Prism custom: D-cache write-back error record
    } csr_addr_t;

    // RV32 mstatus field positions from the privileged specification, including
    // fields of optional extensions; each core's CSR file decides which fields
    // it implements. Bits 0, 2, 4 and 30:25 are reserved in this layout.
    // UXL/SXL are RV64-only.
    typedef enum logic [4:0] {
        MSTATUS_SIE_BIT         = 5'd1,
        MSTATUS_MIE_BIT         = 5'd3,
        MSTATUS_SPIE_BIT        = 5'd5,
        MSTATUS_UBE_BIT         = 5'd6,
        MSTATUS_MPIE_BIT        = 5'd7,
        MSTATUS_SPP_BIT         = 5'd8,
        MSTATUS_VS_LSB          = 5'd9,
        MSTATUS_VS_MSB          = 5'd10,
        MSTATUS_MPP_LSB         = 5'd11,
        MSTATUS_MPP_MSB         = 5'd12,
        MSTATUS_FS_LSB          = 5'd13,
        MSTATUS_FS_MSB          = 5'd14,
        MSTATUS_XS_LSB          = 5'd15,
        MSTATUS_XS_MSB          = 5'd16,
        MSTATUS_MPRV_BIT        = 5'd17,
        MSTATUS_SUM_BIT         = 5'd18,
        MSTATUS_MXR_BIT         = 5'd19,
        MSTATUS_TVM_BIT         = 5'd20,
        MSTATUS_TW_BIT          = 5'd21,
        MSTATUS_TSR_BIT         = 5'd22,
        MSTATUS_SPELP_BIT       = 5'd23,
        MSTATUS_SDT_BIT         = 5'd24,
        MSTATUS_SD_BIT          = 5'd31
    } mstatus_bit_t;

    typedef enum logic [31:0] {
        MSTATUS_SIE_MASK      = 32'd1 << MSTATUS_SIE_BIT,
        MSTATUS_MIE_MASK      = 32'd1 << MSTATUS_MIE_BIT,
        MSTATUS_SPIE_MASK     = 32'd1 << MSTATUS_SPIE_BIT,
        MSTATUS_UBE_MASK      = 32'd1 << MSTATUS_UBE_BIT,
        MSTATUS_MPIE_MASK     = 32'd1 << MSTATUS_MPIE_BIT,
        MSTATUS_SPP_MASK      = 32'd1 << MSTATUS_SPP_BIT,
        MSTATUS_MPRV_MASK     = 32'd1 << MSTATUS_MPRV_BIT,
        MSTATUS_SUM_MASK      = 32'd1 << MSTATUS_SUM_BIT,
        MSTATUS_MXR_MASK      = 32'd1 << MSTATUS_MXR_BIT,
        MSTATUS_TVM_MASK      = 32'd1 << MSTATUS_TVM_BIT,
        MSTATUS_TW_MASK       = 32'd1 << MSTATUS_TW_BIT,
        MSTATUS_TSR_MASK      = 32'd1 << MSTATUS_TSR_BIT,
        MSTATUS_SPELP_MASK    = 32'd1 << MSTATUS_SPELP_BIT,
        MSTATUS_SDT_MASK      = 32'd1 << MSTATUS_SDT_BIT,
        MSTATUS_SD_MASK       = 32'd1 << MSTATUS_SD_BIT,
        MSTATUS_VS_MASK       = 32'd3 << MSTATUS_VS_LSB,
        MSTATUS_MPP_MASK      = 32'd3 << MSTATUS_MPP_LSB,
        MSTATUS_FS_MASK       = 32'd3 << MSTATUS_FS_LSB,
        MSTATUS_XS_MASK       = 32'd3 << MSTATUS_XS_LSB,
        MSTATUS_RESERVED_MASK = 32'h7E000015 // bits 30:25, 4, 2 and 0
    } mstatus_mask_t;

    // RV32 mstatush positions are relative to mstatush[31:0], not RV64 mstatus.
    // SBE/MBE: endianness; GVA/MPV: H; MPELP: Zicfilp; MDT: Smdbltrp.
    typedef enum logic [4:0] {
        MSTATUSH_SBE_BIT = 5'd4,
        MSTATUSH_MBE_BIT = 5'd5,
        MSTATUSH_GVA_BIT = 5'd6,
        MSTATUSH_MPV_BIT = 5'd7,
        MSTATUSH_MPELP_BIT = 5'd9,
        MSTATUSH_MDT_BIT = 5'd10
    } mstatush_bit_t;
    typedef enum logic [31:0] {
        MSTATUSH_SBE_MASK      = 32'd1 << MSTATUSH_SBE_BIT,
        MSTATUSH_MBE_MASK      = 32'd1 << MSTATUSH_MBE_BIT,
        MSTATUSH_GVA_MASK      = 32'd1 << MSTATUSH_GVA_BIT,
        MSTATUSH_MPV_MASK      = 32'd1 << MSTATUSH_MPV_BIT,
        MSTATUSH_MPELP_MASK    = 32'd1 << MSTATUSH_MPELP_BIT,
        MSTATUSH_MDT_MASK      = 32'd1 << MSTATUSH_MDT_BIT,
        MSTATUSH_RESERVED_MASK = 32'hFFFFF90F // bits 31:11, 8 and 3:0
    } mstatush_mask_t;

    // Standard machine interrupt sources plus the Prism write-back error
    // interrupt. MIE enables are software-writable; the corresponding MIP
    // pending bits are source-controlled and read-only to CSR instructions.
    typedef enum logic [4:0] {
        MIE_MSIE_BIT = 5'd3,  // Machine software interrupt enable
        MIE_MTIE_BIT = 5'd7,  // Machine timer interrupt enable
        MIE_MEIE_BIT = 5'd11, // Machine external interrupt enable
        MIE_WBEIE_BIT = 5'd16 // Prism write-back error interrupt enable
    } mie_bit_t;

    typedef enum logic [31:0] {
        MIE_MSIE_MASK    = 32'd1 << MIE_MSIE_BIT,
        MIE_MTIE_MASK    = 32'd1 << MIE_MTIE_BIT,
        MIE_MEIE_MASK    = 32'd1 << MIE_MEIE_BIT,
        MIE_WBEIE_MASK   = 32'd1 << MIE_WBEIE_BIT,
        MIE_MACHINE_MASK = MIE_MSIE_MASK | MIE_MTIE_MASK | MIE_MEIE_MASK | MIE_WBEIE_MASK
    } mie_mask_t;

    typedef enum logic [4:0] {
        MIP_MSIP_BIT = 5'd3,  // Machine software interrupt pending
        MIP_MTIP_BIT = 5'd7,  // Machine timer interrupt pending
        MIP_MEIP_BIT = 5'd11, // Machine external interrupt pending
        MIP_WBEIP_BIT = 5'd16 // Prism write-back error pending: MWBERR VALID
    } mip_bit_t;

    typedef enum logic [31:0] {
        MIP_MSIP_MASK    = 32'd1 << MIP_MSIP_BIT,
        MIP_MTIP_MASK    = 32'd1 << MIP_MTIP_BIT,
        MIP_MEIP_MASK    = 32'd1 << MIP_MEIP_BIT,
        MIP_WBEIP_MASK   = 32'd1 << MIP_WBEIP_BIT,
        MIP_MACHINE_MASK = MIP_MSIP_MASK | MIP_MTIP_MASK | MIP_MEIP_MASK | MIP_WBEIP_MASK
    } mip_mask_t;

    // Raw J-format immediate bits; imm_gen assembles the signed displacement.
    typedef struct packed {
        logic [IMM20_W-1:0] imm;
        regidx_t              rd;
        opcode_t              opcode;
    } j_t;

    // U-format immediate becomes bits 31:12 of the result.
    typedef struct packed {
        logic [IMM20_W-1:0] imm;
        regidx_t              rd;
        opcode_t              opcode;
    } u_t;

    // B-format immediate is split across imm2/imm1; imm_gen reorders it.
    typedef struct packed {
        logic [7-1:0]       imm2;
        regidx_t            rs2;
        regidx_t            rs1;
        funct3_b_t          funct3;
        logic [5-1:0]       imm1;
        opcode_t            opcode;
    } b_t;

    // S-format displacement concatenates imm2 and imm1.
    typedef struct packed {
        logic [7-1:0]       imm2;
        regidx_t            rs2;
        regidx_t            rs1;
        funct3_s_t          funct3;
        logic [5-1:0]       imm1;
        opcode_t            opcode;
    } s_t;

    // I-format immediate occupies instruction[31:20].
    typedef struct packed {
        logic [IMM_W_I-1:0] imm;
        regidx_t            rs1;
        funct3_i_t          funct3;
        regidx_t            rd;
        opcode_t            opcode;
    } i_t;

    // R-format register operands and function fields.
    typedef struct packed {
        funct7_r_t          funct7;
        regidx_t            rs2;
        regidx_t            rs1;
        funct3_r_t          funct3;
        regidx_t            rd;
        opcode_t            opcode;
    } r_t;

    // SYSTEM I-type layout: rs1 is a GPR index or the 5-bit zimm field;
    // csr is the 12-bit CSR address.
    typedef struct packed {
        csridx_t            csr;    // [31:20] CSR address
        regidx_t            rs1;    // [19:15] GPR source index or unsigned zimm
        funct3_system_t     funct3; // [14:12] CSR instruction operation/form
        regidx_t            rd;     // [11:7] Integer destination for the old CSR value
        opcode_t            opcode; // [6:0] SYSTEM
    } system_t;

    typedef logic [WORD_W-1:0] word_t;

    // Atomic instruction layout, including the acquire/release qualifiers.
    typedef struct packed {
        funct5_atomic_t funct5;
        logic aq;
        logic rl;
        regidx_t rs2;
        regidx_t rs1;
        logic [FUNC3_W-1:0] funct3;
        regidx_t rd;
        opcode_t opcode;
    } atomic_t;

    // Every member is a view of the same 32 instruction bits; no extra storage.
    typedef union packed {
        word_t raw;
        r_t r;
        i_t i;
        s_t s;
        b_t b;
        u_t u;
        j_t j;
        system_t system;
        atomic_t atomic;
    } instruction_t;
endpackage
`endif // RISCV_PKG_VH
