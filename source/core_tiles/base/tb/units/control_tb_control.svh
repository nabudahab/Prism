// The Base decoder receives legal arithmetic, memory and CSR encodings. Check selected
// operations, side effects and MEM bypass qualification.
// Run: make sim source/core_tiles/base/core.toml BENCH=control_tb

        bit done = 1'b0;

        parameter PERIOD = 10;

        logic clk = 0;
        always #(PERIOD/2) begin
            if (!done) begin
                clk++;
            end
        end
        control_if ctif ();
        control #(.M_EXTENSION(EXTENSIONS[12])) DUT(.cif(ctif));
        int checks = 0;
        int failures = 0;
        task test_alu_op(input word_t instruction,
            input aluop_t expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.alu.op !== expected_val) begin
                $display("\033[1;31mERROR: alu_op mismatch! Expected: %s, Got: %s\033[0m", expected_val.name(), control_tb.control.ctif.control.alu.op.name());
                err_flag = 1'b1;
                failures++;
            end
        endtask
        task test_reg_write(input word_t instruction,
            input logic expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.writeback.write !== expected_val) begin
                $display("\033[1;31mERROR: reg_write mismatch! Expected: %b, Got: %b\033[0m", expected_val, control_tb.control.ctif.control.writeback.write);
                err_flag = 1'b1;
                failures++;
            end
        endtask
        task test_reg_src(input word_t instruction,
            input register_source_t expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.writeback.source !== expected_val) begin
                $display("\033[1;31mERROR: reg_src mismatch! Expected: %s, Got: %s\033[0m", expected_val.name(), control_tb.control.ctif.control.writeback.source.name());
                err_flag = 1'b1;
                failures++;
            end
        endtask
        task test_mem_write(input word_t instruction,
            input logic expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.memory.write !== expected_val) begin
                $display("\033[1;31mERROR: mem_write mismatch! Expected: %b, Got: %b\033[0m", expected_val, control_tb.control.ctif.control.memory.write);
                err_flag = 1'b1;
                failures++;
            end
        endtask
        task test_ALU_srcA(input word_t instruction,
            input logic expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.alu.register_a !== expected_val) begin
                $display("\033[1;31mERROR: ALU_srcA mismatch! Expected: %b, Got: %b\033[0m", expected_val, control_tb.control.ctif.control.alu.register_a);
                err_flag = 1'b1;
                failures++;
            end
        endtask
        task test_ALU_srcB(input word_t instruction,
            input logic expected_val,
            inout logic err_flag);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            checks++;
            if (control_tb.control.ctif.control.alu.immediate_b !== expected_val) begin
                $display("\033[1;31mERROR: ALU_srcB mismatch! Expected: %b, Got: %b\03-3[0m", expected_val, control_tb.control.ctif.control.alu.immediate_b);
                err_flag = 1'b1;
                failures++;
            end
        endtask

        task automatic test_mem_eligibility(input word_t encoding,
            input logic eligible);
            // register_operands checks the E profile's illegal x16-x31 destinations.
            for (int destination = 0; destination < (E_EXTENSION ? 16 : 32); destination++) begin
                control_tb.control.ctif.instruction.raw = encoding;
                control_tb.control.ctif.instruction.r.rd = regidx_t'(destination);
                @(negedge clk);
                checks++;
                if (control_tb.control.ctif.control.writeback.mem_forwardable !== (eligible && destination != 0)) begin
                    failures++;
                    $display("ERROR: MEM eligibility instruction=%h", control_tb.control.ctif.instruction.raw);
                end
            end
        endtask

        task automatic check_control(input string name,
            input logic [31:0] actual,
            input logic [31:0] expected);
            checks++;
            if (actual !== expected) begin
                failures++;
                $display("ERROR: %s expected=%h actual=%h", name, expected, actual);
            end
            else begin
                $display("CASE: %s", name);
            end
        endtask

        task automatic test_csr(input funct3_system_t operation,
            input regidx_t destination,
            operand,
            input bit expected_read,
            input bit expected_write,
            input bit expected_immediate,
            input csr_op_t expected_operation);
            system_t instruction;
            instruction = '0;
            instruction.opcode = SYSTEM;
            instruction.csr = CSR_MSCRATCH;
            instruction.funct3 = operation;
            instruction.rd = destination;
            instruction.rs1 = operand;
            control_tb.control.ctif.instruction = word_t'(instruction);
            @(negedge clk);
            check_control($sformatf("%s rd=%0d rs1/zimm=%0d", operation.name(), destination, operand),
                {control_tb.control.ctif.control.csr.read, control_tb.control.ctif.control.csr.write, control_tb.control.ctif.control.csr.immediate, control_tb.control.ctif.control.csr.op,
                control_tb.control.ctif.control.read_rs1, control_tb.control.ctif.control.read_rs2, control_tb.control.ctif.control.writeback.write, control_tb.control.ctif.control.writeback.source,
                control_tb.control.ctif.control.memory.read, control_tb.control.ctif.control.memory.write, control_tb.control.ctif.control.memory.atomic},
                {expected_read, expected_write, expected_immediate, expected_operation,
                !expected_immediate, 1'b0, (destination != 0), CSR,
                3'b0});
        endtask

        task automatic test_csr_defaults(input word_t instruction,
            input string name);
            control_tb.control.ctif.instruction = instruction;
            @(negedge clk);
            check_control(name, {control_tb.control.ctif.control.csr.read, control_tb.control.ctif.control.csr.write, control_tb.control.ctif.control.csr.immediate, control_tb.control.ctif.control.csr.op},
                {3'b0, CSR_WRITE});
        endtask

        initial begin
            automatic opcode_t opcode;
            automatic regidx_t rs1;
            automatic regidx_t rs2;
            automatic regidx_t rd;
            automatic funct3_r_t funct3_r;
            automatic funct3_b_t funct3_b;
            automatic funct3_s_t funct3_s;
            automatic funct3_i_t funct3_i;
            automatic funct3_ld_t funct3_ld;
            automatic funct7_r_t funct7_r;
            automatic logic [19:0] imm_u_j;
            automatic logic [6:0] imm2_s_b;
            automatic logic [4:0] imm1_s_b;
            automatic logic [11:0] imm_i;
            automatic word_t instruction;
            automatic r_t add_instr;
            automatic i_t xori_instr;
            automatic i_t lw_instr;
            automatic i_t jalr_instr;
            automatic s_t sw_instr;
            automatic b_t bne_instr;
            automatic j_t jal_instr;
            automatic u_t lui_instr;
            automatic u_t auipc_instr;

            logic err;
            // ADD x4,x6,x2: use two registers and write the ALU result without a memory write.
            opcode = RTYPE;
            rs1 = 5'b00110;
            rs2 = 5'b00010;
            rd = 5'b00100;
            funct3_r = ADD_SUB;
            funct7_r = ADD;
            add_instr.opcode = opcode;
            add_instr.rd     = rd;
            add_instr.funct3 = funct3_r;
            add_instr.rs1    = rs1;
            add_instr.rs2    = rs2;
            add_instr.funct7 = funct7_r;
            instruction = word_t'(add_instr);
            err = 0;
            $display("Testing ADD instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, ALU_OUT, err);
            test_ALU_srcA(instruction, 1'b1, err);
            test_ALU_srcB(instruction, 1'b0, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mR-TYPE: ADD test passed\033[0m");
            end
            else begin
                $display("\033[1;31mR-TYPE: ADD test failed\033[0m");
            end
            // XORI x5,x7,-241: select the immediate B operand and ALU result.
            opcode = ITYPE;
            rs1 = 5'b00111;
            rd = 5'b00101;
            funct3_i = XORI;
            imm_i = 12'hF0F;
            xori_instr.opcode = opcode;
            xori_instr.rd     = rd;
            xori_instr.funct3 = funct3_i;
            xori_instr.rs1    = rs1;
            xori_instr.imm    = imm_i;
            instruction = word_t'(xori_instr);
            err = 0;
            $display("Testing XORI instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_XOR, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, ALU_OUT, err);
            test_ALU_srcA(instruction, 1'b1, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mI-TYPE: XORI test passed\033[0m");
            end
            else begin
                $display("\033[1;31mI-TYPE: XORI test failed\033[0m");
            end
            // LW x9,-1348(x8): calculate base+offset and select returned memory data.
            opcode = LOAD;
            rs1 = 5'b01000;
            rd = 5'b01001;
            funct3_ld = LW;
            imm_i = 12'hABC;
            lw_instr.opcode = opcode;
            lw_instr.rd     = rd;
            lw_instr.funct3 = funct3_i_t'(funct3_ld);
            lw_instr.rs1    = rs1;
            lw_instr.imm    = imm_i;
            instruction = word_t'(lw_instr);
            err = 0;
            $display("Testing LW instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, MEM_DATA, err);
            test_ALU_srcA(instruction, 1'b1, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mI-TYPE: LW test passed\033[0m");
            end
            else begin
                $display("\033[1;31mI-TYPE: LW test failed\033[0m");
            end
            // JALR x11,-529(x10): calculate the register-relative target and write PC+4.
            opcode = JALR;
            rs1 = 5'b01010;
            rd = 5'b01011;
            funct3_i = funct3_i_t'(3'b000); // JALR has a fixed funct3 of 0
            imm_i = 12'hDEF;
            jalr_instr.opcode = opcode;
            jalr_instr.rd     = rd;
            jalr_instr.funct3 = funct3_i;
            jalr_instr.rs1    = rs1;
            jalr_instr.imm    = imm_i;
            instruction = word_t'(jalr_instr);
            err = 0;
            $display("Testing JALR instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, RETURN_ADDRESS, err);
            test_ALU_srcA(instruction, 1'b1, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mI-TYPE: JALR test passed\033[0m");
            end
            else begin
                $display("\033[1;31mI-TYPE: JALR test failed\033[0m");
            end
            // SW x13,-802(x12): form the store address, enable memory and suppress GPR write.
            opcode = STYPE;
            rs1 = 5'b01100;
            rs2 = 5'b01101; // Data to be stored
            funct3_s = SW;
            // Immediate split for S-type: imm[11:5] -> imm2, imm[4:0] -> imm1
            imm2_s_b = 7'b1100110; // imm[11:5]
            imm1_s_b = 5'b11110;   // imm[4:0]
            sw_instr.opcode = opcode;
            sw_instr.imm1   = imm1_s_b;
            sw_instr.funct3 = funct3_s;
            sw_instr.rs1    = rs1;
            sw_instr.rs2    = rs2;
            sw_instr.imm2   = imm2_s_b;
            instruction = word_t'(sw_instr);
            err = 0;
            $display("Testing SW instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b0, err);
            test_ALU_srcA(instruction, 1'b1, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b1, err);

            if(~err) begin
                $display("\033[0;32mS-TYPE: SW test passed\033[0m");
            end
            else begin
                $display("\033[1;31mS-TYPE: SW test failed\033[0m");
            end
            // BNE x14,x15,+42: use PC+offset for the target and suppress writes.
            opcode = BTYPE;
            rs1 = 5'b01110;
            rs2 = 5'b01111;
            funct3_b = BNE;
            // Immediate split for B-type: imm[12|10:5] -> imm2, imm[4:1|11] -> imm1
            // imm[12] = 0, imm[11] = 0, imm[10:5] = 000001, imm[4:1] = 0101
            imm2_s_b = 7'b0000001; // imm[12], imm[10:5]
            imm1_s_b = 5'b01010;   // imm[4:1], imm[11]
            bne_instr.opcode = opcode;
            bne_instr.imm1   = imm1_s_b;
            bne_instr.funct3 = funct3_b;
            bne_instr.rs1    = rs1;
            bne_instr.rs2    = rs2;
            bne_instr.imm2   = imm2_s_b;
            instruction = word_t'(bne_instr);
            err = 0;
            $display("Testing BNE address calculation: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b0, err);
            test_ALU_srcA(instruction, 1'b0, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mB-TYPE: BNE address calculation test passed\033[0m");
            end
            else begin
                $display("\033[1;31mB-TYPE: BNE address calculation test failed\033[0m");
            end
            // JAL x7: select PC-relative address calculation and PC+4 link writeback.
            opcode = JAL;
            rd = 5'd7;
            imm_u_j = 20'hA5A5A;
            jal_instr.opcode = opcode;
            jal_instr.rd     = rd;
            jal_instr.imm    = imm_u_j;
            instruction = word_t'(jal_instr);
            err = 0;
            $display("Testing JAL instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, RETURN_ADDRESS, err);
            test_ALU_srcA(instruction, 1'b0, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mJ-TYPE: JAL test passed\033[0m");
            end
            else begin
                $display("\033[1;31mJ-TYPE: JAL test failed\033[0m");
            end
            // LUI x8,0xdeadb: write the immediate; ALU controls are unconsumed.
            opcode = LUI;
            rd = 5'd8;
            // Immediate for U-type: imm[31:12]
            imm_u_j = 20'hDEADB;
            lui_instr.opcode = opcode;
            lui_instr.rd     = rd;
            lui_instr.imm    = imm_u_j;
            instruction = word_t'(lui_instr);
            err = 0;
            $display("Testing LUI instruction: 0x%h", instruction);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, R_IMMEDIATE, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mU-TYPE: LUI test passed\033[0m");
            end
            else begin
                $display("\033[1;31mU-TYPE: LUI test failed\033[0m");
            end
            // AUIPC x9,0xfaded: add the upper immediate to PC for writeback.
            opcode = AUIPC;
            rd = 5'd9;
            // Immediate for U-type: imm[31:12]
            imm_u_j = 20'hFADED;
            auipc_instr.opcode = opcode;
            auipc_instr.rd     = rd;
            auipc_instr.imm    = imm_u_j;
            instruction = word_t'(auipc_instr);
            err = 0;
            $display("Testing AUIPC instruction: 0x%h", instruction);
            test_alu_op(instruction, ALU_ADD, err);
            test_reg_write(instruction, 1'b1, err);
            test_reg_src(instruction, ALU_OUT, err);
            test_ALU_srcA(instruction, 1'b0, err);
            test_ALU_srcB(instruction, 1'b1, err);
            test_mem_write(instruction, 1'b0, err);

            if(~err) begin
                $display("\033[0;32mU-TYPE: AUIPC test passed\033[0m");
            end
            else begin
                $display("\033[1;31mU-TYPE: AUIPC test failed\033[0m");
            end
            // All six instructions: ordinary operands, rd=x0, and rs1/zimm=0.
            // These cases distinguish source-index suppression from destination suppression.
            test_csr(CSRRW,  5, 6, 1, 1, 0, CSR_WRITE);
            test_csr(CSRRS,  5, 6, 1, 1, 0, CSR_SET);
            test_csr(CSRRC,  5, 6, 1, 1, 0, CSR_CLEAR);
            test_csr(CSRRWI, 5, 6, 1, 1, 1, CSR_WRITE);
            test_csr(CSRRSI, 5, 6, 1, 1, 1, CSR_SET);
            test_csr(CSRRCI, 5, 6, 1, 1, 1, CSR_CLEAR);

            test_csr(CSRRW,  0, 6, 0, 1, 0, CSR_WRITE);
            test_csr(CSRRS,  0, 6, 1, 1, 0, CSR_SET);
            test_csr(CSRRC,  0, 6, 1, 1, 0, CSR_CLEAR);
            test_csr(CSRRWI, 0, 6, 0, 1, 1, CSR_WRITE);
            test_csr(CSRRSI, 0, 6, 1, 1, 1, CSR_SET);
            test_csr(CSRRCI, 0, 6, 1, 1, 1, CSR_CLEAR);

            test_csr(CSRRW,  5, 0, 1, 1, 0, CSR_WRITE);
            test_csr(CSRRS,  5, 0, 1, 0, 0, CSR_SET);
            test_csr(CSRRC,  5, 0, 1, 0, 0, CSR_CLEAR);
            test_csr(CSRRWI, 5, 0, 1, 1, 1, CSR_WRITE);
            test_csr(CSRRSI, 5, 0, 1, 0, 1, CSR_SET);
            test_csr(CSRRCI, 5, 0, 1, 0, 1, CSR_CLEAR);

            // Controls must not retain values from the preceding CSR instruction.
            test_csr_defaults(32'h00100093, "ADDI clears CSR controls"); // addi x1,x0,1
            test_csr(CSRRSI, 5, 6, 1, 1, 1, CSR_SET);
            test_csr_defaults(32'h00000073, "PRIV has no CSR read/write"); // ecall
            test_csr(CSRRCI, 5, 6, 1, 1, 1, CSR_CLEAR);
            test_csr_defaults(32'h00004073, "reserved SYSTEM funct3 has no CSR read/write"); // reserved-SYSTEM x0,0x0,x0

            // Every result source, loads, nonwriters, and x0 destinations.
            test_mem_eligibility(32'h00100093, 1); // addi x1,x0,1
            test_mem_eligibility(32'h000010b7, 1); // lui x1,0x1
            test_mem_eligibility(32'h000000ef, 1); // jal x1,+0
            test_mem_eligibility(32'h000000e7, 1); // jalr x1,0(x0)
            test_mem_eligibility(32'h340010f3, 1); // csrrw x1,mscratch,x0
            test_mem_eligibility(32'h00002083, 0); // lw x1,0(x0)
            test_mem_eligibility(32'h00000063, 0); // beq x0,x0,+0
            test_mem_eligibility(32'h00002023, 0); // sw x0,0(x0)
            test_mem_eligibility(32'hffffffff, 0); // .word 0xffffffff (illegal), with each rd field

            $display("CONTROL_SUMMARY|checks=%0d|passed=%0d|failed=%0d", checks, checks-failures, failures);
            if (failures) begin
                $fatal(1, "Control testbench found %0d failures", failures);
            end

            done = 1'b1;
        end
