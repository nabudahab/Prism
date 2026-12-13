`ifndef DATAPATH_PACKETS_PKG_VH
`define DATAPATH_PACKETS_PKG_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Wiring contracts shared by decode, prediction, execution and all stages.
// Add fields to the owning packet here, then drive them at their producer.
// Whole-packet transfers carry new fields without editing each stage boundary.
package datapath_packets_pkg;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    // A synchronous fault of the packet's instruction; mepc is that packet's
    // instruction_info_t.pc. Payload is meaningful only when valid; cause
    // zero is a real exception.
    typedef struct packed {
        logic valid;
        logic [7:0] cause; // Architectural synchronous exception code.
        word_t mtval; // Faulting address or instruction bits, depending on cause.
    } exception_t;

    // Decoder and pipeline use the same control packet. Add a control here,
    // produce it in control.sv, and whole-packet assignments carry it onward.
    typedef struct packed {
        logic read;
        logic write;
        logic immediate; // CSR source is unsigned zimm rather than an integer operand.
        csr_op_t op;
    } csr_control_t;

    // An AMO sets read, write and atomic; LR sets read and atomic; SC sets
    // write and atomic. amo is meaningful only for an AMO.
    typedef struct packed {
        logic read;
        logic write;
        logic atomic;
        amo_op_t amo;
        access_size_t size;
        logic unsigned_load;
    } memory_control_t;

    typedef struct packed {
        aluop_t op;
        logic register_a; // Select rs1 when set, instruction PC when clear.
        logic immediate_b; // Select decoded immediate when set, rs2 when clear.
    } alu_control_t;

    typedef struct packed {
        logic write;
        // ID computes eligibility; MEM only qualifies it with occupancy.
        logic mem_forwardable;
        register_source_t source;
    } writeback_control_t;

    // NONE uses unconditional; EQ tests equality, SLT signed less-than, ULT
    // unsigned less-than. invert selects the complementary branch condition.
    typedef enum logic [1:0] {CMP_NONE, CMP_EQ, CMP_SLT, CMP_ULT} branch_compare_t;
    typedef struct packed {
        branch_compare_t kind;
        logic invert;
        logic unconditional;
    } branch_control_t;

    typedef struct packed {
        branch_control_t branch;
        csr_control_t csr;
        memory_control_t memory;
        alu_control_t alu;
        mulop_t multiply; // Meaningful only when writeback.source is MUL_OUT.
        divop_t divide; // Meaningful only when writeback.source is DIV_OUT.
        logic divide_reuse; // set by datapath build_idex (conditions there); control.sv leaves it 0
        writeback_control_t writeback;
        logic read_rs1;
        logic read_rs2;
        logic is_jalr;
        logic mret;
        logic wfi;
        logic fence; // Issue a data clean for either fence encoding.
        logic fence_i; // Extend the data clean with instruction invalidation.
    } decode_control_t;

    // Source registers an instruction may read; IF registers them for ID's
    // dependency check.
    typedef struct packed {
        logic rs1;
        logic rs2;
    } source_use_t;

    typedef struct packed {
        pcSRC_t action;
        word_t target;
    } branch_prediction_t;

    typedef struct packed {
        word_t pc;
        instruction_t instruction;
    } branch_fetch_t;

    typedef struct packed {
        logic enable;
        word_t pc;
        word_t target;
        opcode_t opcode;
        pcSRC_t action;
    } branch_feedback_t;

    typedef struct packed {
        word_t read_data;
        word_t write_data;
    } csr_result_t;

    typedef struct packed {
        word_t alu_out;
        word_t divide_magnitude; // build_exmem writes; meaningful only for writeback.source == DIV_OUT
        logic divide_negate; // build_exmem writes; meaningful only for writeback.source == DIV_OUT
        word_t store_data;
        csr_result_t csr;
    } execute_result_t;

    typedef struct packed {
        word_t target; // ID PC-relative target; EX replaces it for JALR.
        logic target_mismatch; // ID PC-relative target differs from predicted target.
        // Prepared in ID for the branch_control_if.vh resolution contract.
        logic expected_result; // Predicted direction XOR branch polarity (invert).
        logic static_error; // Prediction action bit 1, or predicted-taken target mismatch.
        pcSRC_t action;
    } branch_result_t;

    // Fetch metadata travels together through prediction, redirects and retirement.
    // A 16-bit instruction's encoding is its parcel, zero-extended.
    typedef struct packed {
        instruction_t encoding;
        word_t pc;
        word_t sequential_pc; // pc+2 after a 16-bit instruction, pc+4 otherwise
        branch_prediction_t prediction;
    } instruction_info_t;

    // Decoder/register-file address contract. Unused indices are masked by the
    // consumer's control bits, rather than a separate valid bit per field.
    typedef struct packed {
        regidx_t rd;
        regidx_t rs1;
        regidx_t rs2;
    } register_indices_t;

    // Integer register values are read, forwarded and saved together. The
    // decoded immediate stays separate: it is not a register-file response.
    typedef struct packed {
        word_t rs1_data;
        word_t rs2_data;
    } operand_values_t;

    typedef struct packed {
        logic enable;
        regidx_t destination;
        word_t value;
    } register_write_t;

    typedef struct packed {
        logic enable;
        csridx_t address;
    } csr_read_request_t;

    typedef struct packed {
        logic enable;
        csridx_t address;
        word_t value;
    } csr_write_t;

    typedef struct packed {
        logic available;
        regidx_t destination;
        word_t value;
    } bypass_source_t;

    typedef struct packed {
        regidx_t rs1;
        regidx_t rs2;
    } decode_hazard_t;

    typedef struct packed {
        regidx_t destination;
        logic pending; // Result completes in MEM: a load, multiply or divide.
    } load_hazard_t;

    // Decode selects MEM or WB for the next EX cycle. These grants
    // travel with the consumer; stalled EX operands switch to their saved data.
    typedef struct packed {
        forward_grants_t rs1;
        forward_grants_t rs2;
    } operand_forwarding_t;

    // One packet definition, with a distinct registered instance at each boundary.
    // Copy the packet, then override only the fields produced at that stage.
    // Controls and producing stages determine when payload fields are meaningful.
    typedef struct packed {
        logic valid; // Architectural occupancy: all effects require this bit.
        instruction_info_t instruction;
        exception_t exception; // Travels with the instruction to MEM, which takes the trap.
        operand_values_t operands;
        operand_forwarding_t forwarding;
        word_t imm;
        register_indices_t registers;
        decode_control_t control;
        branch_result_t branch;
        execute_result_t result;
        word_t writeback_value; // Architectural result: EX selects it, MEM replaces load/multiply/divide results.
    } pipeline_packet_t;

    // TODO: Decide whether the successor may precede the clean under RVWMO.
    // mode, predecessor and successor are fm, pred and succ from FENCE.
    // The caller excludes faults, devices, atomics and FENCE.I. A grant
    // defers maintenance until this one access completes or faults.
    function automatic logic fence_allows_access(
        input logic [3:0] mode,
        input logic [3:0] predecessor,
        input logic [3:0] successor,
        input memory_control_t access
    );
        return 1'b0;
    endfunction

    function automatic word_t forwarded_operand(
        input forward_grants_t grants,
        input word_t saved_value,
        input word_t memory_value,
        input word_t writeback_value
    );
        return ({WORD_W{grants.saved}} & saved_value) |
               ({WORD_W{grants.memory}} & memory_value) |
               ({WORD_W{grants.writeback}} & writeback_value);
    endfunction

    function automatic logic branch_prediction_wrong(
        input logic actual_taken,
        input pcSRC_t predicted_action,
        input logic target_wrong
    );
        // CONTINUE=00 and BRANCH=01 carry the predicted direction in bit 0.
        // Bit 1 forces recovery for an invalid prediction action.
        return predicted_action[1] || (actual_taken ^ predicted_action[0]) ||
               (actual_taken && target_wrong);
    endfunction

    // Source use of a 32-bit instruction from its opcode and funct3 alone,
    // without the legality decode. It names every register that control.sv's
    // read_rs1/read_rs2 name; an encoding control.sv rejects may also set a
    // flag, which costs at most an interlock cycle before its trap.
    function automatic source_use_t source_use(input instruction_t instruction);
        case (instruction.r.opcode)
            RTYPE, STYPE, BTYPE, AMO: begin
                return '{rs1: 1'b1, rs2: 1'b1};
            end

            ITYPE, LOAD, JALR: begin
                return '{rs1: 1'b1, rs2: 1'b0};
            end

            // The register CSR forms read rs1; the immediate forms carry
            // zimm there, and funct3 000 holds ECALL, EBREAK, MRET and WFI.
            SYSTEM: begin
                return '{rs1: instruction.system.funct3 inside {CSRRW, CSRRS, CSRRC}, rs2: 1'b0};
            end

            default: begin
                return '{rs1: 1'b0, rs2: 1'b0};
            end
        endcase
    endfunction

    // Pure interface adaptations; dependency decisions stay in hazard.sv.
    function automatic decode_hazard_t decode_hazard(
        input register_indices_t registers,
        input decode_control_t control,
        input logic valid
    );
        return '{rs1: valid && control.read_rs1 ? registers.rs1 : regidx_t'('0),
                 rs2: valid && control.read_rs2 ? registers.rs2 : regidx_t'('0)};
    endfunction

    function automatic load_hazard_t load_hazard(input pipeline_packet_t packet);
        return '{destination: packet.valid && packet.control.writeback.write
                    ? packet.registers.rd : regidx_t'('0),
                 pending: packet.valid && packet.control.writeback.source inside {MEM_DATA, MUL_OUT, DIV_OUT}};
    endfunction

    function automatic csr_write_t csr_write_request(
        input pipeline_packet_t packet,
        input logic enable
    );
        return '{enable: enable && packet.valid && packet.control.csr.write,
                 address: packet.instruction.encoding.system.csr,
                 value: packet.result.csr.write_data};
    endfunction

    // Adapt the EX branch result to predictor feedback.
    function automatic branch_feedback_t branch_feedback(
        input pipeline_packet_t packet,
        input word_t target,
        input pcSRC_t action,
        input logic enable
    );
        return '{enable: enable, pc: packet.instruction.pc,
                 target: target, opcode: packet.instruction.encoding.r.opcode, action: action};
    endfunction

endpackage
`endif // DATAPATH_PACKETS_PKG_VH
