`timescale 1ns/1ps
`include "pipeline_pkg.vh"
`include "trap_causes_pkg.vh"

// uop_decoder on its own, under the core's ISA (RV32IMC as supplied). Each
// encoding is built by a field encoder; the comment beside each call gives its
// assembly. M encodings are unsupported when the ISA omits M.
// Checks, per encoding class of RV32I, M, Zicsr, Zifencei, the privileged
// instructions and every RV32C quadrant: kind, fu_class, no_cost, any_unit,
// serialize_after, the call/return flags, operand reads and writes with the
// x0 rule, register indices, immediate, ALU operation and operand selects,
// memory size and signedness, multiply/divide operation and CSR fields.
// Reserved and unsupported encodings decode to KIND_FAULT with cause 2,
// no_cost and the encoding as mtval, except that c.addi4spn with immediate 0
// has an ALU operation's unit in place of no_cost; a fetch fault decodes to
// KIND_FAULT with cause 1, any_unit and the mtval fetch2 supplies. pc, stream,
// prediction and predictor fields pass through.
// Cases, each a named block with its own DUT:
//   integer, memory, control, system (uop_decoder_tb_integer.svh,
//     uop_decoder_tb_memory.svh, uop_decoder_tb_control.svh,
//     uop_decoder_tb_system.svh): the 32-bit encodings
//   compressed, reserved (uop_decoder_tb_compressed.svh,
//     uop_decoder_tb_reserved.svh): the legal and the reserved parcels
//   fault (uop_decoder_tb_fault.svh): a fetch fault
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb
module uop_decoder_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    // Each case has its own DUT. The cases run one after another.
    localparam int CASES = 7;
    int turn; // position of the running case
    int failures; // failed cases

    for (genvar index = 0; index < CASES; index++) begin : cases
        localparam int TURN = index;

        fetched_instruction_t fetched;
        uop_t uop;
        string assembly;

        uop_decoder dut(.fetched(fetched), .uop(uop));

        bit failed; // the case has failed

        // A failed check ends its case: the next case starts, and the calling
        // process stays here.
        task automatic fail(input string what);
            if (!failed) begin
                $display("FAIL uop_decoder_tb %s (%h): %s", assembly, fetched.instruction, what);
                failed = 1'b1;
                failures = failures + 1;
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
            wait (turn == TURN);
        endtask

        task automatic end_case(input string name);
            if (!failed) begin
                $display("PASS uop_decoder_tb %s", name);
            end
            if (turn == TURN) begin
                turn = TURN + 1;
            end
        endtask

        function automatic word_t r_type(input logic [6:0] funct7, input int rs2, input int rs1, input logic [2:0] funct3,
            input int rd, input logic [6:0] opcode);
            return {funct7, 5'(rs2), 5'(rs1), funct3, 5'(rd), opcode};
        endfunction

        function automatic word_t i_type(input int immediate, input int rs1, input logic [2:0] funct3, input int rd,
            input logic [6:0] opcode);
            return {12'(immediate), 5'(rs1), funct3, 5'(rd), opcode};
        endfunction

        function automatic word_t s_type(input int immediate, input int rs2, input int rs1, input logic [2:0] funct3);
            logic [11:0] i;

            i = 12'(immediate);
            return {i[11:5], 5'(rs2), 5'(rs1), funct3, i[4:0], 7'b0100011};
        endfunction

        function automatic word_t b_type(input int offset, input int rs2, input int rs1, input logic [2:0] funct3);
            logic [12:0] o;

            o = 13'(offset);
            return {o[12], o[10:5], 5'(rs2), 5'(rs1), funct3, o[4:1], o[11], 7'b1100011};
        endfunction

        function automatic word_t j_type(input int offset, input int rd);
            logic [20:0] o;

            o = 21'(offset);
            return {o[20], o[10:1], o[11], o[19:12], 5'(rd), 7'b1101111};
        endfunction

        // Drives one 32-bit encoding, or a parcel in [15:0] when compressed.
        task automatic decode(input string text, input word_t encoding);
            assembly = text;
            fetched = '0;
            fetched.valid = 1'b1;
            fetched.pc = 32'h0000_1234;
            fetched.instruction = encoding;
            fetched.compressed = encoding[1:0] != 2'b11;
            fetched.stream = 4'h5;
            fetched.prediction = 4'h9;
            fetched.tried_predict = 1'b1;
            fetched.predicted_taken = 1'b1;
            fetched.predicted_target = 32'h0000_4000;
            fetched.predictor_id = 8'ha5;
            #1;
            if (uop.valid !== 1'b1 || uop.pc !== fetched.pc || uop.stream !== fetched.stream ||
                uop.prediction !== fetched.prediction || uop.tried_predict !== 1'b1 || uop.predicted_taken !== 1'b1 ||
                uop.predicted_target !== fetched.predicted_target || uop.predictor_id !== fetched.predictor_id) begin
                fail("pass-through fields differ");
            end
            if (uop.compressed !== fetched.compressed) begin
                fail("compressed differs");
            end
        endtask

        // Timing class and serialization: kind, fu_class, no_cost,
        // serialize_after; any_unit is set only for a fetch fault.
        task automatic expect_class(input uop_kind_t kind, input fu_class_t fu_class, input logic no_cost,
            input logic serialize_after);
            if (uop.kind !== kind) begin
                fail($sformatf("kind %s, expected %s", uop.kind.name(), kind.name()));
            end
            if (!no_cost && uop.fu_class !== fu_class) begin
                fail($sformatf("fu_class %s, expected %s", uop.fu_class.name(), fu_class.name()));
            end
            if (uop.no_cost !== no_cost || uop.serialize_after !== serialize_after || uop.any_unit !== 1'b0) begin
                fail($sformatf("no_cost %b serialize_after %b any_unit %b, expected %b %b 0", uop.no_cost,
                    uop.serialize_after, uop.any_unit, no_cost, serialize_after));
            end
        endtask

        // Register use after the x0 rule; -1 for an unused field.
        task automatic expect_registers(input int rd, input int rs1, input int rs2);
            if (uop.write_rd !== (rd > 0) || (rd > 0 && uop.rd !== 5'(rd))) begin
                fail($sformatf("write_rd %b rd x%0d, expected x%0d", uop.write_rd, uop.rd, rd));
            end
            if (uop.read_rs1 !== (rs1 > 0) || (rs1 > 0 && uop.rs1 !== 5'(rs1))) begin
                fail($sformatf("read_rs1 %b rs1 x%0d, expected x%0d", uop.read_rs1, uop.rs1, rs1));
            end
            if (uop.read_rs2 !== (rs2 > 0) || (rs2 > 0 && uop.rs2 !== 5'(rs2))) begin
                fail($sformatf("read_rs2 %b rs2 x%0d, expected x%0d", uop.read_rs2, uop.rs2, rs2));
            end
        endtask

        task automatic expect_immediate(input word_t immediate);
            if (uop.imm !== immediate) begin
                fail($sformatf("imm %h, expected %h", uop.imm, immediate));
            end
        endtask

        task automatic expect_alu(input aluop_t alu_op, input alu_a_select_t alu_a, input logic alu_b_imm);
            if (uop.alu_op !== alu_op || uop.alu_a !== alu_a || uop.alu_b_imm !== alu_b_imm) begin
                fail($sformatf("alu %s a %s b_imm %b, expected %s %s %b", uop.alu_op.name(), uop.alu_a.name(),
                    uop.alu_b_imm, alu_op.name(), alu_a.name(), alu_b_imm));
            end
        endtask

        task automatic expect_link(input logic is_call, input logic is_return);
            if (uop.is_call !== is_call || uop.is_return !== is_return) begin
                fail($sformatf("is_call %b is_return %b, expected %b %b", uop.is_call, uop.is_return, is_call, is_return));
            end
        endtask

        task automatic expect_memory(input access_size_t size, input logic load_unsigned);
            if (uop.size !== size || uop.load_unsigned !== load_unsigned) begin
                fail($sformatf("size %0d unsigned %b, expected %0d %b", uop.size, uop.load_unsigned, size, load_unsigned));
            end
        endtask

        task automatic expect_csr(input csr_op_t csr_op, input logic csr_immediate, input logic csr_read,
            input logic csr_write, input csridx_t csr_address);
            if (uop.csr_op !== csr_op || uop.csr_immediate !== csr_immediate || uop.csr_read !== csr_read ||
                uop.csr_write !== csr_write || uop.csr_address !== csr_address) begin
                fail($sformatf("csr op %s immediate %b read %b write %b address %h", uop.csr_op.name(), uop.csr_immediate,
                    uop.csr_read, uop.csr_write, uop.csr_address));
            end
        endtask

        // An illegal encoding: cause 2, mtval the encoding, no_cost and no
        // operands. One that gem5 decodes as a call, a return or a serializing
        // instruction keeps those flags, and one that it times as an ALU
        // operation (timed) uses an integer unit in place of no_cost.
        task automatic expect_illegal(input logic is_call = 1'b0, input logic is_return = 1'b0,
            input logic serialize_after = 1'b0, input logic timed = 1'b0);
            if (uop.kind !== KIND_FAULT || uop.fault_cause !== trap_causes_pkg::ILLEGAL_INSTRUCTION[7:0] ||
                uop.imm !== fetched.instruction || uop.no_cost !== !timed || uop.any_unit !== 1'b0 ||
                (timed && uop.fu_class !== FU_INT) || uop.read_rs1 !== 1'b0 || uop.read_rs2 !== 1'b0 ||
                uop.write_rd !== 1'b0 || uop.csr_read !== 1'b0 || uop.csr_write !== 1'b0) begin
                fail($sformatf("expected an illegal-instruction fault: kind %s cause %0d imm %h no_cost %b", uop.kind.name(),
                    uop.fault_cause, uop.imm, uop.no_cost));
            end
            if (uop.instruction !== fetched.instruction) begin
                fail("an illegal instruction keeps its encoding");
            end
            if (uop.is_call !== is_call || uop.is_return !== is_return || uop.serialize_after !== serialize_after) begin
                fail($sformatf("is_call %b is_return %b serialize_after %b, expected %b %b %b", uop.is_call, uop.is_return,
                    uop.serialize_after, is_call, is_return, serialize_after));
            end
        endtask

        if (index == 0) begin : integers
            `include "uop_decoder_tb_integer.svh"

            initial begin : run
                wait (turn == TURN);
                check_integer();
                end_case("integers");
            end
        end

        if (index == 1) begin : memory
            `include "uop_decoder_tb_memory.svh"

            initial begin : run
                wait (turn == TURN);
                check_memory();
                end_case("memory");
            end
        end

        if (index == 2) begin : control
            `include "uop_decoder_tb_control.svh"

            initial begin : run
                wait (turn == TURN);
                check_control();
                end_case("control");
            end
        end

        if (index == 3) begin : system
            `include "uop_decoder_tb_system.svh"

            initial begin : run
                wait (turn == TURN);
                check_system();
                end_case("system");
            end
        end

        if (index == 4) begin : compressed
            `include "uop_decoder_tb_compressed.svh"

            initial begin : run
                wait (turn == TURN);
                check_compressed();
                end_case("compressed");
            end
        end

        if (index == 5) begin : reserved
            `include "uop_decoder_tb_reserved.svh"

            initial begin : run
                wait (turn == TURN);
                check_reserved();
                end_case("reserved");
            end
        end

        if (index == 6) begin : fault
            `include "uop_decoder_tb_fault.svh"

            initial begin : run
                wait (turn == TURN);
                check_fault();
                end_case("fault");
            end
        end
    end

    initial begin : finish
        wait (turn == CASES);
        #1;
        if (failures != 0) begin
            $fatal(1, "uop_decoder_tb: %0d failed cases", failures);
        end
        $display("PASS uop_decoder_tb");
        $finish;
    end
endmodule
