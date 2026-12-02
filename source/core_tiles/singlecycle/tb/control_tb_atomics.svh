// An independent decoder receives atomic instruction encodings. Check operand
// restrictions, access controls and AMO operations under the selected ISA.
// Run: make sim verification/configs/singlecycle.toml BENCH=control_tb

        bit done = 1'b0;
        word_t instruction;
        decode_control_t decoded;
        control_if atomic_cif();
        control atomic_DUT(atomic_cif);
        assign atomic_cif.instruction = instruction;
        assign decoded = atomic_cif.control;

        // Legal funct5 values and the operation each one decodes to.
        function automatic bit legal_funct5(input logic [4:0] funct5);
            return funct5 inside {5'h00, 5'h01, 5'h02, 5'h03, 5'h04, 5'h08, 5'h0c, 5'h10, 5'h14, 5'h18, 5'h1c};
        endfunction

        function automatic aluop_t amo_operation(input logic [4:0] funct5);
            case (funct5)
                5'h01: begin
                    return ALU_PASS_B;
                end

                5'h04: begin
                    return ALU_XOR;
                end

                5'h0c: begin
                    return ALU_AND;
                end

                5'h08: begin
                    return ALU_OR;
                end

                5'h10: begin
                    return ALU_MIN;
                end

                5'h14: begin
                    return ALU_MAX;
                end

                5'h18: begin
                    return ALU_MINU;
                end

                5'h1c: begin
                    return ALU_MAXU;
                end

                default: begin
                    return ALU_ADD;
                end
            endcase
        endfunction

        function automatic word_t atomic_word(input logic [4:0] funct5, input logic [1:0] ordering,
                input int rs2, input int rs1, input logic [2:0] funct3, input int rd);
            return {funct5, ordering, regidx_t'(rs2), regidx_t'(rs1), funct3, regidx_t'(rd), 7'h2f};
        endfunction

        task automatic check_atomic(input word_t encoding, input bit illegal, input logic [4:0] funct5);
            instruction = encoding;
            #1;
            assert (decoded.illegal === illegal)
            else begin
                $fatal(1, "Atomic %h: illegal=%b expected=%b", encoding, decoded.illegal, illegal);
            end
            if (!illegal) begin
                assert (decoded.atomic && decoded.reg_write && decoded.reg_src == MEM_DATA &&
                    decoded.size == ACCESS_WORD && decoded.mem_read == (funct5 != 5'h03) &&
                    decoded.mem_write == (funct5 != 5'h02))
                else begin
                    $fatal(1, "Atomic %h: wrong access controls %p", encoding, decoded);
                end
                if (funct5 != 5'h02 && funct5 != 5'h03) begin
                    assert (decoded.alu_op == amo_operation(funct5))
                    else begin
                        $fatal(1, "Atomic %h: ALU operation %s, expected %s", encoding,
                            decoded.alu_op.name(), amo_operation(funct5).name());
                    end
                end
            end
        endtask

        initial begin
            bit legal;
            for (int funct5 = 0; funct5 < 32; funct5++) begin
                for (int ordering = 0; ordering < 4; ordering++) begin
                    for (int funct3 = 0; funct3 < 8; funct3++) begin
                        legal = A_EXTENSION && legal_funct5(5'(funct5)) && funct3 == 2;
                        // lr.w/sc.w/amo*.w x3,x2,(x1) with this funct5, aq/rl and funct3
                        check_atomic(atomic_word(5'(funct5), 2'(ordering), funct5 == 2 ? 0 : 2, 1, 3'(funct3), 3),
                            !legal, 5'(funct5));
                    end
                end
            end

            // Each operand field takes every index; LR.W also rejects a nonzero rs2.
            for (int funct5 = 0; funct5 < 32; funct5++) begin
                if (legal_funct5(5'(funct5))) begin
                    for (int r = 0; r < 32; r++) begin
                        check_atomic(atomic_word(5'(funct5), 2'b00, funct5 == 2 ? 0 : 2, 1, 3'h2, r),
                            !A_EXTENSION || (E_EXTENSION && r >= 16), 5'(funct5));
                        check_atomic(atomic_word(5'(funct5), 2'b00, funct5 == 2 ? 0 : 2, r, 3'h2, 3),
                            !A_EXTENSION || (E_EXTENSION && r >= 16), 5'(funct5));
                        check_atomic(atomic_word(5'(funct5), 2'b00, r, 1, 3'h2, 3),
                            !A_EXTENSION || (funct5 == 2 ? r != 0 : E_EXTENSION && r >= 16), 5'(funct5));
                    end
                end
            end
            if (A_EXTENSION) begin
                $display("CASE: atomic decode with A");
            end
            else begin
                $display("CASE: atomic decode without A");
            end
            done = 1'b1;
        end
