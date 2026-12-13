// The fetch stub supplies misaligned control-flow targets without C. Check that the
// MEM-owned fault survives prediction, delayed older memory operations and IRQ
// arbitration.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            logic timer_irq = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .icache(fetch), .dcache(data),
                .soft_irq(1'b0), .timer_irq(timer_irq), .external_irq(1'b0));

            // The instruction at 0x40 targets misaligned 0x82 in every scenario except UNTAKEN.
            // BEQ/BNE: taken beq/bne. JUMP: jal. JALR_IMM: jalr with immediate 0x83.
            // JALR_FORWARD: jalr from a MEM-forwarded base 0x81. UNTAKEN: bne x0,x0 falls through.
            // REPEAT: the handler returns twice to refault at the same forward branch.
            // OLDER_LOAD/OLDER_STORE: a delayed lw/sw at 0x3c precedes the branch.
            // INTERRUPT: the timer IRQ becomes pending while the fault is in MEM.
            // YOUNGER_*: MRET, WFI, FENCE.I or an MIE clear at 0x44 must be cancelled.
            typedef enum int {
                BEQ, BNE, JUMP, JALR_IMM, JALR_FORWARD, UNTAKEN, REPEAT,
                OLDER_LOAD, OLDER_STORE, INTERRUPT, YOUNGER_MRET, YOUNGER_WFI,
                YOUNGER_FENCE, YOUNGER_MASK
            } scenario_t;
            scenario_t scenario;
            word_t rom[128];
            word_t ram;
            word_t expected_target;
            int entries;
            int ex_transfers;
            int predicted_taken;
            int target_fetch_faults;
            int loads;
            int stores;
            int wait_cycles;
            int older_stalls;
            int older_wb;
            int irq_pending_seen;
            int retirements;
            int returns;

            assign fetch.access_fault = 0;
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.read_data = rom[fetch.address[8:2]];
            assign fetch.invalidate_done = fetch.invalidate;
            assign data.hit = n_rst && (data.read_enable || data.write_enable) &&
                (!(scenario inside {OLDER_LOAD, OLDER_STORE}) || wait_cycles >= 4);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = ram;
            assign data.clean_done = data.clean;
            assign data.flushed = data.halt;

            function automatic word_t addi(input int rd, input int rs, input int imm);
                return {12'(imm), 5'(rs), 3'b000, 5'(rd), 7'h13};
            endfunction

            function automatic word_t csr(input int address, input int rd, input int rs, input int op);
                return {12'(address), 5'(rs), 3'(op), 5'(rd), 7'h73};
            endfunction

            function automatic word_t branch(input int rs1, input int rs2, input int offset, input bit ne);
                logic [12:0] imm;
                imm = 13'(offset);
                return {imm[12], imm[10:5], 5'(rs2), 5'(rs1), 3'(ne), imm[4:1], imm[11], 7'h63};
            endfunction

            function automatic word_t x(input int index);
                return datapath_tb.directed.branch_fault_defer.DUT.registerFile.regs[index];
            endfunction

            always @(posedge clk) begin
                if (n_rst) begin
                    if ((data.read_enable || data.write_enable) && !data.hit) begin
                        wait_cycles++;
                        older_stalls++;
                    end
                    if (data.read_enable && data.hit) begin
                        loads++;
                    end
                    if (data.write_enable && data.hit) begin
                        assert (scenario == OLDER_STORE && data.address == 'h200)
                        else begin
                            $fatal(1, "%s: younger store escaped", scenario.name());
                        end
                        ram = data.write_data;
                        stores++;
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 'h40) begin
                        if (DUT.ex_fire) begin
                            ex_transfers++;
                            if (DUT.idex_r.instruction.prediction.action == BRANCH) begin
                                predicted_taken++;
                            end
                            if (scenario == JALR_FORWARD) begin
                                assert (DUT.idex_r.forwarding.rs1.memory && DUT.resolved_operands.rs1_data == 'h81)
                                else begin
                                    $fatal(1, "Forwarded JALR base was not exercised");
                                end
                            end
                        end
                    end
                    if (DUT.exmem_r.valid && DUT.exmem_r.instruction.pc == 'h40 && scenario != UNTAKEN) begin
                        assert (DUT.memory_trap && !DUT.mem_fire &&
                            DUT.exmem_r.control == '0 && !DUT.mem_bypass.available &&
                            !data.read_enable && !data.write_enable && !DUT.irq_accept && !DUT.mret_accept)
                        else begin
                            $fatal(1, "%s: deferred fault produced normal effects", scenario.name());
                        end
                        if (DUT.fetch_fault.valid) begin
                            target_fetch_faults++;
                        end
                        if (DUT.memwb_r.valid && DUT.memwb_r.instruction.pc == 'h3c) begin
                            older_wb++;
                        end
                        if (DUT.csrfif.mip_value[MIP_MTIP_BIT]) begin
                            irq_pending_seen++;
                        end
                    end
                    if (DUT.trap_accept) begin
                        assert (scenario != UNTAKEN && DUT.exmem_r.instruction.pc == 'h40 && {24'b0, DUT.exmem_exception.cause} == 0 && DUT.exmem_exception.mtval == expected_target)
                        else begin
                            $fatal(1, "%s: wrong trap proposal pc=%h value=%h", scenario.name(),
                                DUT.exmem_r.instruction.pc, DUT.exmem_exception.mtval);
                        end
                    end
                    assert (!DUT.irq_accept)
                    else begin
                        $fatal(1, "IRQ overtook synchronous branch fault");
                    end
                end
            end

            always @(negedge clk) begin
                if (n_rst) begin
                    if (DUT.csrfif.trap_enter) begin
                        entries++;
                        assert (DUT.trap_request_pc == 'h40 && DUT.trap_request_cause == 0 &&
                            DUT.trap_request_value == expected_target)
                        else begin
                            $fatal(1, "%s: incorrect registered trap record", scenario.name());
                        end
                    end
                    if (DUT.csrfif.mret) begin
                        returns++;
                    end
                    #2;
                    if (DUT.retired.valid && !DUT.retired.trap) begin
                        retirements++;
                        assert (scenario == UNTAKEN || DUT.retired.pc != 'h40)
                        else begin
                            $fatal(1, "Faulting branch retired");
                        end
                        // The handler returns to 0x40, so 0x44 is always the cancelled younger slot.
                        assert (scenario == UNTAKEN || DUT.retired.pc != 'h44)
                        else begin
                            $fatal(1, "%s: cancelled instruction at 0x44 retired", scenario.name());
                        end
                    end
                    assert (DUT.csrFile.state.minstret == 64'(retirements))
                    else begin
                        $fatal(1, "%s: retirement count differs from observer", scenario.name());
                    end
                end
            end

            task automatic run(input scenario_t selected);
                int cycles;
                @(negedge clk);
                #3;
                n_rst = 0;
                timer_irq = 0;
                scenario = selected;
                rom = '{default:32'h00000013}; // addi x0,x0,0
                ram = 'h12345678;
                expected_target = 'h82;
                entries = 0;
                ex_transfers = 0;
                predicted_taken = 0;
                target_fetch_faults = 0;
                loads = 0;
                stores = 0;
                wait_cycles = 0;
                older_stalls = 0;
                older_wb = 0;
                irq_pending_seen = 0;
                retirements = 0;
                returns = 0;
                rom[0] = addi(1, 0, 'h100);
                rom[1] = csr('h305, 0, 1, 1); // csrrw x0,mtvec,x1
                rom[2] = addi(2, 0, 'h200);
                rom[3] = addi(3, 0, 1);
                rom[4] = addi(5, 0, 'h55);
                rom[5] = addi(14, 0, selected == REPEAT ? 3 : 1); // handler entries before completion
                rom[6] = addi(4, 0, 'h80);
                rom[7] = csr('h304, 0, 4, 1); // csrrw x0,mie,x4: MTIE
                rom[8] = csr('h300, 0, 8, 6); // csrrsi x0,mstatus,8: MIE
                rom['h40 >> 2] = branch(0, 0, 'h42, 0); // beq x0,x0,+0x42
                case (selected)
                    BNE: begin
                        rom['h40 >> 2] = branch(3, 0, 'h42, 1); // bne x3,x0,+0x42
                    end

                    JUMP: begin
                        rom['h40 >> 2] = 32'h042002ef; // jal x5,+0x42
                    end

                    JALR_IMM: begin
                        rom['h40 >> 2] = 32'h083002e7; // jalr x5,0x83(x0): bit 0 clears
                    end

                    JALR_FORWARD: begin
                        rom['h3c >> 2] = addi(3, 0, 'h81); // addi x3,x0,0x81
                        rom['h40 >> 2] = 32'h001182e7; // jalr x5,1(x3): low-bit carry
                    end

                    UNTAKEN: begin
                        rom['h40 >> 2] = branch(0, 0, 'h42, 1); // bne x0,x0,+0x42
                        rom['h44 >> 2] = addi(6, 0, 1);
                        rom['h48 >> 2] = 32'h30405073; // csrwi mie,0
                        rom['h4c >> 2] = 32'h10500073; // wfi
                    end

                    OLDER_LOAD: begin
                        rom['h3c >> 2] = 32'h00012383; // lw x7,0(x2)
                    end

                    OLDER_STORE: begin
                        rom['h3c >> 2] = 32'h00512023; // sw x5,0(x2)
                    end

                    default: begin
                    end
                endcase
                if (selected != UNTAKEN) begin
                    rom['h44 >> 2] = 32'h00012023; // younger sw x0,0(x2)
                    rom['h48 >> 2] = csr('h340, 0, 3, 1); // csrrw x0,mscratch,x3
                    rom['h4c >> 2] = 32'h30405073; // csrwi mie,0
                    rom['h50 >> 2] = 32'h10500073; // wfi
                end
                // A BTB hit uses the word-aligned BTB target 0x80.
                // These instructions must be discarded when EX recovers to 0x82.
                rom['h80 >> 2] = 32'h00012023; // sw x0,0(x2)
                rom['h84 >> 2] = csr('h340, 0, 3, 1); // csrrw x0,mscratch,x3
                rom['h88 >> 2] = addi(6, 0, 1);
                case (selected)
                    YOUNGER_MRET: begin
                        rom['h44 >> 2] = 32'h30200073; // mret
                    end

                    YOUNGER_WFI: begin
                        rom['h44 >> 2] = 32'h10500073; // wfi
                    end

                    YOUNGER_FENCE: begin
                        rom['h44 >> 2] = 32'h0000100f; // fence.i
                    end

                    YOUNGER_MASK: begin
                        rom['h44 >> 2] = 32'h30405073; // csrwi mie,0
                    end

                    default: begin
                    end
                endcase
                // Handler: record mcause/mepc/mtval, count entries, finish after x14 of them.
                rom['h100 >> 2] = csr('h342, 10, 0, 2); // csrrs x10,mcause,x0
                rom['h104 >> 2] = csr('h341, 11, 0, 2); // csrrs x11,mepc,x0
                rom['h108 >> 2] = csr('h343, 12, 0, 2); // csrrs x12,mtval,x0
                rom['h10c >> 2] = addi(13, 13, 1);
                rom['h110 >> 2] = branch(13, 14, 12, 1); // bne x13,x14,+12
                rom['h114 >> 2] = 32'h30405073; // csrwi mie,0
                rom['h118 >> 2] = 32'h10500073; // wfi
                rom['h11c >> 2] = 32'h30200073; // mret
                repeat (3) begin
                    @(negedge clk);
                end
                #3;
                n_rst = 1;
                if (selected == INTERRUPT) begin
                    wait (datapath_tb.directed.branch_fault_defer.DUT.exmem_r.valid && datapath_tb.directed.branch_fault_defer.DUT.exmem_r.instruction.pc == 'h40);
                    #1;
                    timer_irq = 1;
                end
                cycles = 0;
                while (!datapath_tb.directed.branch_fault_defer.data.halt) begin
                    @(negedge clk);
                    #3;
                    cycles++;
                    assert (cycles < 400)
                    else begin
                        $fatal(1, "%s: timeout pc=%h", selected.name(), datapath_tb.directed.branch_fault_defer.DUT.pc);
                    end
                end
                repeat (3) begin
                    @(negedge clk);
                    #3;
                end
                assert (x(5) == 'h55 && stores == (selected == OLDER_STORE ? 1 : 0) &&
                    datapath_tb.directed.branch_fault_defer.DUT.csrFile.state.mscratch == 0)
                else begin
                    $fatal(1, "%s: link/store/CSR side effect escaped", selected.name());
                end
                if (selected == UNTAKEN) begin
                    assert (entries == 0 && x(6) == 1 && ex_transfers == 1)
                    else begin
                        $fatal(1, "Untaken misaligned branch trapped or lost progress");
                    end
                end
                else begin
                    assert (entries == (selected == REPEAT ? 3 : 1) && ex_transfers == entries &&
                        x(10) == 0 && x(11) == 'h40 && x(12) == expected_target && x(6) == 0 &&
                        x(13) == word_t'(entries) && target_fetch_faults >= entries)
                    else begin
                        $fatal(1, "%s: entries=%0d EX=%0d fetch_faults=%0d cause=%h pc=%h value=%h handled=%0d",
                            selected.name(), entries, ex_transfers, target_fetch_faults, x(10), x(11), x(12), x(13));
                    end
                end
                if (selected == REPEAT) begin
                    bit prediction_matches;
                    if (PREDICTOR == "always_taken") begin
                        prediction_matches = predicted_taken == ex_transfers;
                    end
                    else if (PREDICTOR == "bimodal") begin
                        prediction_matches = predicted_taken > 0;
                    end
                    else begin
                        prediction_matches = predicted_taken == 0;
                    end
                    assert (returns == 2 && prediction_matches)
                    else begin
                        $fatal(1, "Unexpected forward prediction or MRET count for %s", PREDICTOR);
                    end
                end
                if (selected inside {OLDER_LOAD, OLDER_STORE}) begin
                    assert (older_stalls >= 4 && older_wb == 1 &&
                        (selected == OLDER_LOAD ? loads == 1 && x(7) == 'h12345678 : ram == 'h55))
                    else begin
                        $fatal(1, "%s: older memory operation lost/repeated or overlap absent", selected.name());
                    end
                end
                if (selected == INTERRUPT) begin
                    assert (irq_pending_seen > 0 && datapath_tb.directed.branch_fault_defer.DUT.csrfif.mip_value[MIP_MTIP_BIT])
                    else begin
                        $fatal(1, "Enabled pending IRQ did not overlap MEM fault");
                    end
                end
                $display("CASE: deferred branch fault %s entries=%0d predictions=%0d", selected.name(), entries, predicted_taken);
            endtask

            // With C every target is 2-byte aligned and legal, so the DUT
            // stays in reset.
            initial begin
                if (!C_EXTENSION) begin
                    for (int selected = 0; selected <= int'(YOUNGER_MASK); selected++) begin
                        run(scenario_t'(selected));
                    end
                end
                done = 1'b1;
            end
            initial begin
                #100000;
                if (!done) begin
                    $fatal(1, "branch_fault_defer timeout");
                end
            end
