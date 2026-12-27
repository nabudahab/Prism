// The tile executes self-modifying code over delayed fabric beats. Check dirty-code
// visibility, maintenance and wrong-path cancellation at FENCE.I. A line-allocating data
// cache holds each patch until maintenance; the uncached transport writes it to RAM first.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;
`ifdef PRISM_HAS_DCACHE
            localparam bit ALLOCATING_DATA = 1;
            // Four fence cleans and the terminal WFI scan each spend one more edge
            // on every set beyond the baseline eight-set cache.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? 5 * (dcache_uarch_pkg::NUM_SETS - 8) : 0;
`else
            localparam bit ALLOCATING_DATA = 0;
            localparam int EXTRA_SCAN_EDGES = 0;
`endif
            // With the uncached instruction transport and 9-cycle beats, each taken branch
            // resolves before its wrong-path instructions reach decode, so only an
            // instruction cache exercises decode-stage cancellation.
`ifdef PRISM_HAS_ICACHE
            localparam bit WRONG_PATH_DECODES = 1;
`else
            localparam bit WRONG_PATH_DECODES = 0;
`endif

            logic clk = 0;
            logic n_rst = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            cache_fabric_if bus();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = 1'b0;
            assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
            assign coherent.snoop_address = '0;
            datapath_report_if report();
            logic halted;
            logic flushed;
            core_tile #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk), .n_rst(n_rst), .cache_bus(bus), .coherent(coherent), .report(report),
                .halted(halted), .flushed(flushed),
                .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0));
            word_t rom[128];
            word_t ram[128];
            word_t registers_seen[32];
            int instruction_age = 0;
            int data_age = 0;
            int cycles = 0;
            int fence_retirements = 0;
            int clean_requests = 0;
            int invalidate_requests = 0;
            int writes = 0;
            int fetch_during_clean = 0;
            int retirements = 0;
            int ordinary_fences = 0;
            int wrong_fence_decode = 0;
            int wrong_illegal_decode = 0;
            logic previous_clean = 0;
            logic previous_invalidate = 0;
            word_t held_instruction_address;
            word_t held_data_address;
            logic held_data_read;
            logic held_data_write;
            logic [63:0] held_data_payload;
            logic [7:0] held_data_mask;

            function automatic word_t addi(input int rd,
                input int rs1,
                input int imm);
                return {12'(imm), 5'(rs1), 3'b000, 5'(rd), 7'b0010011};
            endfunction
            function automatic word_t load_upper(input int rd,
                input int value);
                return {20'(value), 5'(rd), 7'b0110111};
            endfunction
            function automatic word_t store(input int rs2,
                input int rs1,
                input int imm);
                return {7'(imm >> 5), 5'(rs2), 5'(rs1), 3'b010, 5'(imm), 7'b0100011};
            endfunction
            function automatic word_t memory_word(input word_t address);
                return address[31] ? ram[address[8:2]] : rom[address[8:2]];
            endfunction
            assign bus.instruction_error = 0;
            assign bus.data_error = 0;
            assign bus.instruction_wait = !n_rst || instruction_age < 9;
            assign bus.data_wait = !n_rst || data_age < 5;

            always_comb begin
                bus.instruction_data = {memory_word(bus.instruction_address + 4),
                    memory_word(bus.instruction_address)};
                bus.data_read_data = {memory_word(bus.data_address + 4),
                    memory_word(bus.data_address)};
            end

            // Latency begins on the first observed request cycle and resets after
            // completion even when the cache immediately presents the next beat.
            always @(posedge clk) begin
                if (!n_rst) begin
                    instruction_age <= 0;
                    data_age <= 0;
                end
                else begin
                    if (!bus.instruction_read || !bus.instruction_wait) begin
                        instruction_age <= 0;
                    end
                    else begin
                        instruction_age <= instruction_age + 1;
                    end

                    if (!(bus.data_read || bus.data_write) || !bus.data_wait) begin
                        data_age <= 0;
                    end
                    else begin
                        data_age <= data_age + 1;
                    end

                    if (bus.instruction_read && bus.instruction_wait) begin
                        if (instruction_age != 0) begin
                            assert (bus.instruction_address == held_instruction_address)
                            else begin
                                $fatal(1, "Instruction refill changed while waiting");
                            end
                        end

                        held_instruction_address <= bus.instruction_address;
                    end
                    if ((bus.data_read || bus.data_write) && bus.data_wait) begin
                        if (data_age != 0) begin
                            assert ({bus.data_address, bus.data_read, bus.data_write,
                                bus.data_write_data, bus.data_mask} ==
                                {held_data_address, held_data_read, held_data_write,
                                held_data_payload, held_data_mask})
                            else begin
                                $fatal(1, "Data request changed while waiting");
                            end
                        end

                        held_data_address <= bus.data_address;
                        held_data_read <= bus.data_read;
                        held_data_write <= bus.data_write;
                        held_data_payload <= bus.data_write_data;
                        held_data_mask <= bus.data_mask;
                    end
                    if (bus.data_write && !bus.data_wait) begin
                        assert (bus.data_address[31])
                        else begin
                            $fatal(1, "Unexpected ROM writeback");
                        end

                        for (int lane = 0; lane < 8; lane++) begin
                            if (bus.data_mask[lane]) begin
                                ram[(bus.data_address[8:0] + lane) >> 2][8*(lane % 4) +: 8]
                                <= bus.data_write_data[8*lane +: 8];
                            end
                        end

                        writes++;
                    end
                    if (DUT.data.clean && !previous_clean) begin
                        clean_requests++;
                        if (clean_requests == 1) begin
                            assert (ram[0] == addi(10, 10, ALLOCATING_DATA ? 1 : 2))
                            else begin
                                $fatal(1, "First patch had the wrong RAM value when maintenance started");
                            end
                        end

                        if (clean_requests == 2) begin
                            assert (ram[0] == addi(10, 10, ALLOCATING_DATA ? 2 : 4))
                            else begin
                                $fatal(1, "Second patch had the wrong RAM value when maintenance started");
                            end
                        end

                        if (clean_requests == 4) begin
                            assert (ram[4] == (ALLOCATING_DATA ? 32'h00000013 : addi(10, 10, 4))) // addi x0,x0,0 while dirty
                            else begin
                                $fatal(1, "Ordinary FENCE store had the wrong RAM value when maintenance started");
                            end
                        end
                    end
                    if (DUT.fetch.invalidate && !previous_invalidate) begin
                        invalidate_requests++;
                    end

                    previous_clean <= DUT.data.clean;
                    previous_invalidate <= DUT.fetch.invalidate;
                    // Only the three instruction fences suppress concurrent fetch.
                    if (DUT.data.clean && clean_requests <= 3) begin
                        assert (!DUT.fetch.read_enable)
                        else begin
                            $fatal(1, "New fetch enabled while cleaning D-cache");
                        end

                        if (bus.instruction_read) begin
                            fetch_during_clean++;
                        end
                    end
                    if (DUT.core.ifid_r.valid && DUT.core.ifid_r.instruction.pc == 52) begin
                        wrong_fence_decode++;
                    end

                    if (DUT.core.ifid_r.valid && DUT.core.ifid_r.instruction.pc == 28) begin
                        wrong_illegal_decode++;
                    end

                    cycles++;
                    assert (cycles < 5000 + EXTRA_SCAN_EDGES)
                    else begin
                        $fatal(1, "FENCE.I execution timeout");
                    end
                end
            end

            // Count each surviving fence/ordinary instruction once at retirement. Poisoned
            // illegal/store/fence PCs must disappear despite having reached decode.
            always @(negedge clk) begin
                if (n_rst) begin
                    #2;
                    if (DUT.core.retired.valid && !DUT.core.retired.trap) begin
                        retirements++;
                        assert (DUT.core.csrFile.state.minstret == 64'(retirements))
                        else begin
                            $fatal(1, "Retirement counter differs from published completion count");
                        end

                        assert (DUT.core.retired.pc != 28 && DUT.core.retired.pc != 32 && DUT.core.retired.pc != 52)
                        else begin
                            $fatal(1, "Younger wrong-path illegal/store/fence retired");
                        end

                        if (DUT.core.retired.rd_write) begin
                            registers_seen[DUT.core.retired.rd] = DUT.core.retired.rd_value;
                        end

                        // Mask opcode and funct3: MISC-MEM funct3 1 is FENCE.I, funct3 0 is FENCE.
                        if ((DUT.core.retired.instruction & 32'h0000707f) == 32'h0000100f) begin
                            fence_retirements++;
                            assert (!DUT.core.retired.rd_write)
                            else begin
                                $fatal(1, "FENCE.I used its reserved destination field");
                            end
                        end
                        if ((DUT.core.retired.instruction & 32'h0000707f) == 32'h0000000f) begin
                            ordinary_fences++;
                        end

                        if (DUT.core.retired.halt) begin
                            assert (registers_seen[10] == 7 && registers_seen[15] == 3)
                            else begin
                                $fatal(1, "Stale code or lost/duplicated resume instruction: x10=%0d x15=%0d",
                                    registers_seen[10], registers_seen[15]);
                            end

                            assert (fence_retirements == 3 && ordinary_fences == 1 && clean_requests == 4 && invalidate_requests == 3 && retirements == 29 &&
                                (!WRONG_PATH_DECODES || wrong_fence_decode > 0 && wrong_illegal_decode > 0))
                            else begin
                                $fatal(1, "Fence lifecycle mismatch: fence_i=%0d clean=%0d invalidate=%0d ordinary=%0d retired=%0d overlap=%0d wrong_fence=%0d illegal=%0d",
                                    fence_retirements, clean_requests, invalidate_requests, ordinary_fences, retirements, fetch_during_clean, wrong_fence_decode, wrong_illegal_decode);
                            end

                            // Only the uncached transport maps the three stores one-to-one
                            // to beats. Check both published words before terminal cleanup.
                            assert ((ALLOCATING_DATA || writes == 3) &&
                                ram[0] == addi(10, 10, 4) && ram[4] == addi(10, 10, 4))
                            else begin
                                $fatal(1, "Stored code not in RAM: writes=%0d", writes);
                            end

                            wait (flushed);
                            $display("CASE: Base FENCE.I stored-code visibility, repeated maintenance, delayed refills (overlap=%0d)", fetch_during_clean);
                            done = 1'b1;
                        end
                    end
                end
            end

            // Warm RAM code returning +1, patch it to +2 then +4 through dirty D-cache
            // stores, and refetch after FENCE.I. The final ordinary FENCE publishes data
            // without requesting instruction invalidation.
            initial begin
                rom = '{default:32'h00000013}; // addi x0,x0,0
                ram = '{default:32'h00000013}; // addi x0,x0,0
                registers_seen = '{default:0};
                ram[0] = addi(10, 10, 1);
                ram[1] = 32'h00008067; // jalr x0,0(x1)
                rom[0] = load_upper(5, 'h80000); // x5 = RAM code address
                rom[1] = 32'h000280e7; // jalr x1,0(x5); warms I-cache with +1
                rom[2] = load_upper(6, 'h00250);
                rom[3] = addi(6, 6, 'h513); // replacement addi x10,x10,2
                rom[4] = store(6, 5, 0);
                rom[5] = 32'h0000100f; // fence.i
                rom[6] = 32'h00000663; // beq x0,x0,+12; taken beq skips younger illegal/store
                rom[7] = 32'h00000000; // illegal zero instruction
                rom[8] = store(0, 5, 0);
                rom[9] = addi(15, 15, 1);
                rom[10] = 32'h000280e7; // jalr x1,0(x5); result becomes 3
                rom[11] = 32'h00000013; // addi x0,x0,0; place branch and wrong fence in one fetch line
                rom[12] = 32'h00000463; // beq x0,x0,+8; taken beq cancels wrong-path fence
                rom[13] = 32'h0000100f; // fence.i
                rom[14] = load_upper(6, 'h00450);
                rom[15] = addi(6, 6, 'h513); // replacement addi x10,x10,4
                rom[16] = store(6, 5, 0);
                rom[17] = 32'h0000100f; // fence.i
                rom[18] = addi(15, 15, 1);
                rom[19] = 32'hffff9f8f; // fence.i with nonzero reserved imm/rs1/rd
                rom[20] = addi(15, 15, 1);
                rom[21] = 32'h000280e7; // jalr x1,0(x5); result becomes 7
                rom[22] = store(6, 5, 16); // independent dirty data for ordinary FENCE
                rom[23] = 32'h0ff0000f; // fence iorw,iorw
                rom[24] = 32'h30405073; // csrwi mie,0
                rom[25] = 32'h10500073; // wfi
                repeat (3) begin
                    @(negedge clk);
                end

                n_rst = 1;
            end
