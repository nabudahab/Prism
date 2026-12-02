// Drive each register field of the Base decoder across all 32 indices. Under E, high
// register operands must raise illegal instruction and suppress side effects.
// Run: make sim source/core_tiles/base/core.toml BENCH=control_tb

        bit done = 1'b0;

        control_if cif();
        control #(.M_EXTENSION(EXTENSIONS[12])) DUT(.cif(cif));
        // Substitutes each index 0-31 into every operand field the encoding uses.
        task automatic check_operands(input word_t encoding, input bit rd, input bit rs1, input bit rs2);
            word_t trial;
            bit illegal;
            for (int field_index = 0; field_index < 3; field_index++) begin
                if ((field_index == 0 && rd) || (field_index == 1 && rs1) || (field_index == 2 && rs2)) begin
                    for (int r = 0; r < 32; r++) begin
                        trial = encoding;
                        case (field_index)
                            0: begin
                                trial[11:7] = regidx_t'(r);
                            end

                            1: begin
                                trial[19:15] = regidx_t'(r);
                            end

                            default: begin
                                trial[24:20] = regidx_t'(r);
                            end
                        endcase
                        illegal = E_EXTENSION && r >= 16;
                        control_tb.register_operands.cif.instruction.raw = trial;
                        #1;
                        assert (control_tb.register_operands.cif.exception_valid == illegal &&
                            (!illegal || (control_tb.register_operands.cif.exception_cause == 8'd2 &&
                            control_tb.register_operands.cif.exception_mtval == trial &&
                            control_tb.register_operands.cif.control == '0)))
                        else begin
                            $fatal(1, "Operand index %0d in %h: exception=%b expected %b", r, trial,
                                control_tb.register_operands.cif.exception_valid, illegal);
                        end
                    end
                end
            end
        endtask
        initial begin
            check_operands(32'h002081b3, 1, 1, 1); // add x3,x1,x2
            check_operands(32'hfff08193, 1, 1, 0); // addi x3,x1,-1
            check_operands(32'h01f0d193, 1, 1, 0); // srli x3,x1,31
            check_operands(32'hffc0a183, 1, 1, 0); // lw x3,-4(x1)
            check_operands(32'hfe20ae23, 0, 1, 1); // sw x2,-4(x1)
            check_operands(32'hfe208ee3, 0, 1, 1); // beq x1,x2,-4
            check_operands(32'hfffff1b7, 1, 0, 0); // lui x3,0xfffff
            check_operands(32'hfffff197, 1, 0, 0); // auipc x3,0xfffff
            check_operands(32'hffdff1ef, 1, 0, 0); // jal x3,-4
            check_operands(32'hfff081e7, 1, 1, 0); // jalr x3,-1(x1)
            check_operands(32'h340091f3, 1, 1, 0); // csrrw x3,mscratch,x1
            check_operands(32'h3400a1f3, 1, 1, 0); // csrrs x3,mscratch,x1
            check_operands(32'h3400b1f3, 1, 1, 0); // csrrc x3,mscratch,x1
            check_operands(32'h340fd1f3, 1, 0, 0); // csrrwi x3,mscratch,31
            check_operands(32'h340fe1f3, 1, 0, 0); // csrrsi x3,mscratch,31
            check_operands(32'h340ff1f3, 1, 0, 0); // csrrci x3,mscratch,31
            if (EXTENSIONS[12]) begin
                check_operands(32'h022081b3, 1, 1, 1); // mul x3,x1,x2
                check_operands(32'h0220c1b3, 1, 1, 1); // div x3,x1,x2
            end
            $display("CASE: register operand indices under %s", E_EXTENSION ? "E" : "I");
            done = 1'b1;
        end
