// The Base decoder receives malformed, privileged, multiply and atomic encodings. Check
// exception metadata and the selected ISA's control outputs.
// Run: make sim source/core_tiles/base/core.toml BENCH=control_tb

        bit done = 1'b0;
        word_t partial_fences[4] = '{
            32'h0330000f, // fence rw,rw
            32'h0120000f, // fence w,r
            32'h0480000f, // fence o,i
            32'h8330000f  // fence.tso
        };

        control_if cif();
        control #(.M_EXTENSION(EXTENSIONS[12])) DUT(.cif(cif));
        // valid is the expected exception-valid output, rather than instruction legality.
        // The task names this case's cif through the case block: Verilator 5.020
        // does not resolve a block's interface instance by its bare name inside a task.
        task automatic check(input word_t insn,
            input bit valid,
            input logic [7:0] cause,
            input word_t mtval);
            control_exception.cif.instruction.raw = insn;
            #1;
            assert (control_exception.cif.exception_valid == valid && control_exception.cif.exception_cause == cause &&
                control_exception.cif.exception_mtval == mtval)
            else begin
                $fatal(1, "Exception decode instruction=%h: expected valid=%0b cause=%0d mtval=%h, observed valid=%0b cause=%0d mtval=%h",
                    insn, valid, cause, mtval, control_exception.cif.exception_valid, control_exception.cif.exception_cause,
                    control_exception.cif.exception_mtval);
            end

            if (valid) begin
                assert (control_exception.cif.control == '0)
                else begin
                    $fatal(1, "Faulting instruction=%h has effects: control=%h", insn, control_exception.cif.control);
                end
            end
        endtask
        initial begin
            // Illegal encodings carry their raw word as mtval and clear all ordinary
            // controls. Legal successors clear prior metadata.
            check(32'h00000073, 1, 8'd11, 0); // ecall
            check(32'h00100073, 1, 8'd3, 0); // ebreak
            // MUL/MULH/MULHSU/MULHU x3,x1,x2 decode when M is enabled, as
            // late (MEM-completing) results that never forward from MEM.
            for (int funct3 = 0; funct3 < 4; funct3++) begin
                word_t multiply;
                multiply = 32'h022081b3 | (word_t'(funct3) << 12);
                if (EXTENSIONS[12]) begin
                    check(multiply, 0, 0, 0);
                    assert (cif.control.writeback.write && cif.control.writeback.source == core_uarch_pkg::MUL_OUT &&
                        !cif.control.writeback.mem_forwardable && cif.control.read_rs1 && cif.control.read_rs2 &&
                        cif.control.multiply == core_uarch_pkg::mulop_t'(funct3) &&
                        !cif.control.memory.read && !cif.control.memory.write)
                    else begin
                        $fatal(1, "Multiply controls instruction=%h", multiply);
                    end
                end
                else begin
                    check(multiply, 1, 8'd2, multiply);
                end
            end
            // DIV/DIVU/REM/REMU use the same late-result interlock as multiplies.
            for (int funct3 = 4; funct3 < 8; funct3++) begin
                word_t divide;
                divide = 32'h022081b3 | (word_t'(funct3) << 12);
                if (EXTENSIONS[12]) begin
                    check(divide, 0, 0, 0);
                    assert (cif.control.writeback.write && cif.control.writeback.source == core_uarch_pkg::DIV_OUT &&
                        !cif.control.writeback.mem_forwardable && cif.control.read_rs1 && cif.control.read_rs2 &&
                        cif.control.divide == core_uarch_pkg::divop_t'(funct3) &&
                        !cif.control.memory.read && !cif.control.memory.write)
                    else begin
                        $fatal(1, "Divide controls instruction=%h", divide);
                    end
                end
                else begin
                    check(divide, 1, 8'd2, divide);
                end
            end
            check(32'h00000000, 1, 8'd2, 0); // .word 0 (illegal)
            check(32'h0000007f, 1, 8'd2, 32'h0000007f); // .word 0x7f (illegal)
            check(32'hffffffff, 1, 8'd2, 32'hffffffff); // .word 0xffffffff (illegal)
            check(32'h00003083, 1, 8'd2, 32'h00003083); // ld x1,0(x0): load funct3 3
            check(32'h00004073, 1, 8'd2, 32'h00004073); // SYSTEM funct3 4, all other fields 0
            check(32'h00100093, 0, 0, 0); // addi x1,x0,1
            check(32'h00002083, 0, 0, 0); // lw x1,0(x0)
            check(32'h00002023, 0, 0, 0); // sw x0,0(x0)
            check(32'h00000013, 0, 0, 0); // addi x0,x0,0
            // Recognized opcodes with unsupported subfields must still trap.
            check(32'h402081b3, 0, 0, 0); // sub x3,x1,x2
            check(32'h4020d1b3, 0, 0, 0); // sra x3,x1,x2
            check(32'h402091b3, 1, 8'd2, 32'h402091b3); // sll x3,x1,x2 with funct7 0x20
            check(32'h4020f1b3, 1, 8'd2, 32'h4020f1b3); // and x3,x1,x2 with funct7 0x20
            check(32'h00109193, 0, 0, 0); // slli x3,x1,1
            check(32'h4010d193, 0, 0, 0); // srai x3,x1,1
            check(32'h40109193, 1, 8'd2, 32'h40109193); // slli x3,x1,1 with imm[11:5] 0x20
            check(32'h0210d193, 1, 8'd2, 32'h0210d193); // srli x3,x1,33: shamt[5] set
            check(32'h00003023, 1, 8'd2, 32'h00003023); // sd x0,0(x0): store funct3 3
            check(32'h00002063, 1, 8'd2, 32'h00002063); // branch funct3 2 x0,x0,+0
            check(32'h000010e7, 1, 8'd2, 32'h000010e7); // jalr x1,0(x0) with funct3 1
            check(32'h000000e7, 0, 0, 0); // jalr x1,0(x0)
            // ordering[1] sets aq; ordering[0] sets rl. With A, every ordering
            // decodes alike; without A, each carries its raw word as mtval and
            // clears the memory controls.
            for (int ordering = 0; ordering < 4; ordering++) begin
                word_t load_reserved;
                word_t store_conditional;
                load_reserved = 32'h1000a1af | (word_t'(ordering) << 25); // lr.w x3,(x1)
                store_conditional = 32'h1820a1af | (word_t'(ordering) << 25); // sc.w x3,x2,(x1)
                if (EXTENSIONS[0]) begin
                    check(load_reserved, 0, 0, 0);
                    assert (cif.control.memory.atomic && cif.control.memory.read && !cif.control.memory.write &&
                        cif.control.read_rs1 && !cif.control.read_rs2 && cif.control.writeback.write &&
                        cif.control.writeback.source == core_uarch_pkg::MEM_DATA &&
                        !cif.control.writeback.mem_forwardable && cif.control.memory.size == ACCESS_WORD)
                    else begin
                        $fatal(1, "LR controls instruction=%h", load_reserved);
                    end
                    check(store_conditional, 0, 0, 0);
                    assert (cif.control.memory.atomic && !cif.control.memory.read && cif.control.memory.write &&
                        cif.control.read_rs1 && cif.control.read_rs2 && cif.control.writeback.write &&
                        cif.control.writeback.source == core_uarch_pkg::MEM_DATA &&
                        !cif.control.writeback.mem_forwardable)
                    else begin
                        $fatal(1, "SC controls instruction=%h", store_conditional);
                    end
                end
                else begin
                    check(load_reserved, 1, 8'd2, load_reserved);
                    check(store_conditional, 1, 8'd2, store_conditional);
                end
            end
            // Each AMO funct5 selects its operation; the access reads and then writes.
            for (int operation = 0; operation < 9; operation++) begin
                logic [4:0] funct5;
                word_t amo;
                core_uarch_pkg::amo_op_t expected;
                // Key: SWAP 01, ADD 00, XOR 04, AND 0c, OR 08, MIN 10, MAX 14, MINU 18, MAXU 1c.
                case (operation)
                    0: begin
                        funct5 = 5'h01;
                        expected = core_uarch_pkg::AMO_SWAP;
                    end

                    1: begin
                        funct5 = 5'h00;
                        expected = core_uarch_pkg::AMO_ADD;
                    end

                    2: begin
                        funct5 = 5'h04;
                        expected = core_uarch_pkg::AMO_XOR;
                    end

                    3: begin
                        funct5 = 5'h0c;
                        expected = core_uarch_pkg::AMO_AND;
                    end

                    4: begin
                        funct5 = 5'h08;
                        expected = core_uarch_pkg::AMO_OR;
                    end

                    5: begin
                        funct5 = 5'h10;
                        expected = core_uarch_pkg::AMO_MIN;
                    end

                    6: begin
                        funct5 = 5'h14;
                        expected = core_uarch_pkg::AMO_MAX;
                    end

                    7: begin
                        funct5 = 5'h18;
                        expected = core_uarch_pkg::AMO_MINU;
                    end

                    default: begin
                        funct5 = 5'h1c;
                        expected = core_uarch_pkg::AMO_MAXU;
                    end
                endcase
                amo = 32'h0020a1af | (word_t'(funct5) << 27); // amo<op>.w x3,x2,(x1)
                if (EXTENSIONS[0]) begin
                    check(amo, 0, 0, 0);
                    assert (cif.control.memory.atomic && cif.control.memory.read && cif.control.memory.write &&
                        cif.control.memory.amo == expected && cif.control.read_rs1 && cif.control.read_rs2 &&
                        cif.control.writeback.write && cif.control.writeback.source == core_uarch_pkg::MEM_DATA)
                    else begin
                        $fatal(1, "AMO controls instruction=%h", amo);
                    end
                end
                else begin
                    check(amo, 1, 8'd2, amo);
                end
            end
            check(32'h1010a1af, 1, 8'd2, 32'h1010a1af); // lr.w x3,(x1) with rs2 = x1
            check(32'h100091af, 1, 8'd2, 32'h100091af); // lr.w x3,(x1) with funct3 1
            check(32'h0020b1af, 1, 8'd2, 32'h0020b1af); // amoadd.d x3,x2,(x1): funct3 3
            check(32'h2820a1af, 1, 8'd2, 32'h2820a1af); // atomic funct5 0x05 (reserved) x3,x2,(x1)
            if (core_uarch_pkg::EVENT_COUNTERS) begin
                check(32'hfc002573, 0, 0, 0); // csrrs x10,0xfc0,x0
            end
            else begin
                check(32'hfc002573, 1, 8'd2, 32'hfc002573); // csrrs x10,0xfc0,x0
            end
            check(32'hfc001073, 1, 8'd2, 32'hfc001073); // csrrw x0,0xfc0,x0
            check(32'h00200073, 1, 8'd2, 32'h00200073); // uret
            check(32'h000000f3, 1, 8'd2, 32'h000000f3); // ecall with rd = x1
            check(32'h00108073, 1, 8'd2, 32'h00108073); // ecall with rs1 = x1
            check(32'h00100073, 1, 8'd3, 0); // ebreak
            check(32'h00000073, 1, 8'd11, 0); // ecall
            check(32'h00000013, 0, 0, 0); // addi x0,x0,0
            // MRET and WFI decode only from their exact words; any nonzero
            // reserved operand field is an illegal instruction.
            check(32'h30200073, 0, 0, 0); // mret
            assert (cif.control.mret && !cif.control.csr.write && !cif.control.writeback.write)
            else begin
                $fatal(1, "MRET control bit/effects");
            end

            check(32'h10500073, 0, 0, 0); // wfi
            assert (cif.control.wfi && !cif.control.mret &&
                !cif.control.csr.write && !cif.control.writeback.write &&
                !cif.control.memory.read && !cif.control.memory.write && !cif.control.fence)
            else begin
                $fatal(1, "WFI has register, memory or maintenance effects");
            end

            check(32'h105000f3, 1, 8'd2, 32'h105000f3); // wfi with rd = x1
            check(32'h10508073, 1, 8'd2, 32'h10508073); // wfi with rs1 = x1
            check(32'h00000013, 0, 0, 0); // addi x0,x0,0
            assert (!cif.control.mret && !cif.control.wfi)
            else begin
                $fatal(1, "MRET/WFI bits not cleared");
            end

            check(32'h0000100f, 0, 0, 0); // fence.i
            assert (cif.control.fence && cif.control.fence_i &&
                !cif.control.writeback.write && !cif.control.memory.read &&
                !cif.control.memory.write)
            else begin
                $fatal(1, "FENCE.I has incorrect controls");
            end

            // fence.i with imm 0xfff, rs1 = x31, rd = x31: reserved fields are ignored.
            check(32'hffff9f8f, 0, 0, 0);
            assert (cif.control.fence && cif.control.fence_i && !cif.control.writeback.write)
            else begin
                $fatal(1, "FENCE.I reserved fields changed behavior");
            end

            check(32'h0ff0000f, 0, 0, 0); // fence iorw,iorw
            assert (cif.control.fence && !cif.control.fence_i)
            else begin
                $fatal(1, "FENCE decode mismatch");
            end

            // Base runs every ordinary FENCE as the full fence, so a narrower
            // predecessor/successor set or the TSO fm field still starts maintenance.
            foreach (partial_fences[index]) begin
                check(partial_fences[index], 0, 0, 0);
                assert (cif.control.fence && !cif.control.fence_i &&
                    !cif.control.writeback.write && !cif.control.memory.read &&
                    !cif.control.memory.write)
                else begin
                    $fatal(1, "FENCE instruction=%h omits maintenance", partial_fences[index]);
                end
            end

            check(32'h0000200f, 1, 8'd2, 32'h0000200f); // MISC-MEM funct3 2
            check(32'h00000013, 0, 0, 0); // addi x0,x0,0
            assert (!cif.control.fence && !cif.control.fence_i)
            else begin
                $fatal(1, "Fence control leaked into next instruction");
            end

            $display("CASE: decode exception payload, fences and side-effect suppression");
            done = 1'b1;
        end
