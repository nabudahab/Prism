// The memory stub delays data by 6 or 11 cycles and the fixture forces irq_hold for four
// cycles. Check multiply writeback, retirement order and cancellation of wrong-path
// effects.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam int DATA_WAIT_CYCLES = case_index == 0 ? 6 : 11;

            localparam int ROM_WORDS = 2048;
            logic clk = 1'b0;
            logic n_rst = 1'b0;
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, 1'b0);
            word_t instructions[ROM_WORDS];
            word_t expected_value[ROM_WORDS];
            int expected_rd[ROM_WORDS];
            int expected_order[ROM_WORDS];
            int retirement_cycle[ROM_WORDS];
            word_t model_registers[32];
            word_t ram[128];
            word_t store_value[ROM_WORDS];
            word_t store_address[ROM_WORDS];
            bit is_store[ROM_WORDS];
            word_t corners[6];
            int pair_start[32];
            int pair_end[32];
            int pair_spacing[32];
            int pair_count = 0;
            int emitted = 0;
            int expected_count = 0;
            int retired_count = 0;
            int cycles = 0;
            int age = 0;
            int stores = 0;
            int held_mul_cycles = 0;
            int held_wb_grants = 0;
            int held_successor_cycles = 0;
            int held_mul_pc;
            int held_mem_pc;
            int held_ex_pc;
            int wrong_path_squashes = 0;
            int wrong_mul_pc;
            int redirect_pc;
            int producer;
            int stream_start;
            int stream_end;
            bit hold_done = 1'b0;
            wire active = data.read_enable || data.write_enable;
            wire delayed = data.address == 32'h104 || data.address == 32'h108;
            word_t prior_address;
            word_t prior_write_data;
            logic [1:0] prior_operation;
            bit waiting = 1'b0;

            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            assign fetch.hit = n_rst && fetch.read_enable;
            assign fetch.access_fault = 1'b0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.read_data = fetch.address < ROM_WORDS * 4
                ? instructions[fetch.address >> 2] : 32'h00000013; // addi x0,x0,0
            assign data.hit = n_rst && active && (!delayed || age >= DATA_WAIT_CYCLES);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = ram[data.address[8:2]];
            assign data.flushed = data.halt;
            assign data.clean_done = data.clean;

            function automatic word_t addi(input int rd, input int rs1, input int immediate);
                return {12'(immediate), 5'(rs1), 3'b000, 5'(rd), 7'b0010011};
            endfunction

            function automatic word_t mul_encoding(input int op, input int rd, input int rs1, input int rs2);
                return {7'b0000001, 5'(rs2), 5'(rs1), 3'(op), 5'(rd), 7'b0110011};
            endfunction

            // Extend before multiplication; MULHSU's unsigned rs2 fits signed 64 bits.
            // The low 64 bits also give MUL's modulo-2^32 result for every signedness.
            function automatic word_t reference_product(input int op, input word_t a, input word_t b);
                logic signed [63:0] a64;
                logic signed [63:0] b64;
                logic [63:0] product;
                a64 = op == 1 || op == 2 ? {{32{a[31]}}, a} : {32'b0, a};
                b64 = op == 1 ? {{32{b[31]}}, b} : {32'b0, b};
                product = a64 * b64;
                return op == 0 ? product[31:0] : product[63:32];
            endfunction

            task automatic emit(input word_t instruction, input int rd, input word_t value);
                assert (emitted < ROM_WORDS)
                else begin
                    $fatal(1, "Instruction ROM overflow");
                end
                instructions[emitted] = instruction;
                expected_rd[emitted] = rd;
                expected_value[emitted] = rd == 0 ? 32'b0 : value;
                expected_order[expected_count] = emitted;
                expected_count++;
                emitted++;
                if (rd != 0) begin
                    model_registers[rd] = value;
                end
            endtask

            task automatic immediate(input int rd, input int rs1, input int value);
                emit(addi(rd, rs1, value), rd, model_registers[rs1] + 32'(value));
            endtask

            task automatic constant(input int rd, input word_t value);
                word_t upper;
                upper = (value + 32'h800) & 32'hfffff000;
                emit({upper[31:12], 5'(rd), 7'b0110111}, rd, upper);
                immediate(rd, rd, int'($signed(value[11:0])));
            endtask

            task automatic multiply(input int op, input int rd, input int rs1, input int rs2);
                emit(mul_encoding(op, rd, rs1, rs2), rd,
                    reference_product(op, model_registers[rs1], model_registers[rs2]));
            endtask

            task automatic load_word(input int rd, input int offset, input word_t value);
                emit({12'(offset), 5'd10, 3'b010, 5'(rd), 7'b0000011}, rd, value);
            endtask

            task automatic store_word(input int rs2, input int offset);
                is_store[emitted] = 1'b1;
                store_value[emitted] = model_registers[rs2];
                store_address[emitted] = model_registers[10] + 32'(offset);
                emit({7'(offset >> 5), 5'(rs2), 5'd10, 3'b010, 5'(offset), 7'b0100011}, 0, '0);
            endtask

            task automatic timing_pair(input int first, input int last, input int spacing);
                pair_start[pair_count] = first;
                pair_end[pair_count] = last;
                pair_spacing[pair_count] = spacing;
                pair_count++;
            endtask

            // Unreachable words occupy ROM space without entering the retirement order.
            task automatic wrong_path(input word_t instruction);
                instructions[emitted] = instruction;
                emitted++;
            endtask

            initial begin : build_program
                if (!EXTENSIONS[12]) begin
                    $display("SKIP: multiply_pipeline: Zmmul is not built");
                    done = 1'b1;
                    disable build_program;
                end
                assert (DATA_WAIT_CYCLES >= 3)
                else begin
                    $fatal(1, "DATA_WAIT_CYCLES must leave at least three held cycles");
                end
                instructions = '{default:32'h00000013}; // addi x0,x0,0
                model_registers = '{default:'0};
                ram = '{default:'0};
                retirement_cycle = '{default:-1};
                corners = '{32'h00000000, 32'h00000001, 32'h80000000,
                    32'hffffffff, 32'h7fffffff, 32'hdeadbeef};
                ram[64] = 32'hfffffffd;
                ram[65] = 32'h12345678;
                ram[66] = 32'h87654321;
                immediate(10, 0, 256);
                // Every ordered corner pair exercises every operation, including both
                // MULHSU operand orders. Each result is checked at retirement.
                for (int a = 0; a < 6; a++) begin
                    for (int b = 0; b < 6; b++) begin
                        constant(1, corners[a]);
                        constant(2, corners[b]);
                        for (int op = 0; op < 4; op++) begin
                            multiply(op, 3 + op, 1, 2);
                        end
                    end
                end
                immediate(1, 0, -7);
                immediate(2, 0, 9);
                producer = emitted;
                multiply(0, 3, 1, 2);
                immediate(4, 0, 17);
                timing_pair(producer, emitted - 1, 1);
                producer = emitted;
                multiply(0, 3, 1, 2);
                immediate(4, 3, 1);
                timing_pair(producer, emitted - 1, 2);
                producer = emitted;
                multiply(1, 3, 1, 2);
                immediate(8, 0, 19);
                immediate(4, 3, 2);
                timing_pair(producer, emitted - 1, 2);
                producer = emitted;
                multiply(2, 3, 1, 2);
                immediate(8, 0, 20);
                immediate(9, 0, 21);
                immediate(4, 3, 3);
                timing_pair(producer, emitted - 1, 3);
                stream_start = emitted;
                // Stream destinations are x3-x9 and x11; x10 holds the data base.
                for (int index = 0; index < 8; index++) begin
                    multiply(index % 4, index < 7 ? 3 + index : 11, 1, 2);
                    if (index > 0) begin
                        timing_pair(emitted - 2, emitted - 1, 1);
                    end
                end
                stream_end = emitted - 1;
                producer = emitted;
                multiply(0, 3, 1, 2);
                store_word(3, 12);
                timing_pair(producer, emitted - 1, 2);
                load_word(4, 12, model_registers[3]);
                producer = emitted;
                load_word(5, 0, ram[64]);
                multiply(3, 6, 5, 2);
                timing_pair(producer, emitted - 1, 2);
                producer = emitted;
                multiply(0, 3, 1, 2);
                multiply(1, 4, 3, 2);
                timing_pair(producer, emitted - 1, 2);
                multiply(0, 0, 1, 2);
                immediate(4, 0, 23);
                // The branch consumes x3=0. Mispredict into the wrong-path
                // instruction from either the target or the fall-through.
                producer = emitted;
                multiply(0, 3, 0, 2);
                redirect_pc = emitted * 4;
                if (PREDICTOR == "always_taken") begin
                    emit(32'h00019463, 0, '0); // bne x3,x0,+8
                    timing_pair(producer, emitted - 1, 2);
                    emit(32'h00c0006f, 0, '0); // jal x0,+12
                end
                else begin
                    emit(32'h00018663, 0, '0); // beq x3,x0,+12
                    timing_pair(producer, emitted - 1, 2);
                end
                wrong_mul_pc = emitted * 4;
                wrong_path(mul_encoding(0, 13, 1, 2));
                wrong_path(addi(13, 0, 99));
                immediate(14, 13, 0);
                // MUL creates the JALR target; sequential poison is not retired.
                immediate(1, 0, (emitted + 5) * 4);
                immediate(2, 0, 1);
                producer = emitted;
                multiply(0, 3, 1, 2);
                emit({12'b0, 5'd3, 3'b000, 5'd0, 7'b1100111}, 0, '0);
                timing_pair(producer, emitted - 1, 2);
                wrong_path(mul_encoding(3, 13, 1, 2));
                immediate(15, 13, 0);
                // x5 forwards from WB on the first held cycle, then WB drains.
                immediate(2, 0, 7);
                immediate(5, 0, 13);
                load_word(6, 4, ram[65]);
                held_mul_pc = emitted * 4;
                multiply(0, 7, 5, 2);
                immediate(8, 7, 1);
                load_word(6, 8, ram[66]);
                multiply(2, 9, 5, 6);
                // The force holds this successor through the older MUL's WB transfer.
                held_mem_pc = emitted * 4;
                multiply(3, 11, 5, 6);
                held_ex_pc = emitted * 4;
                multiply(0, 12, 5, 2);
                store_word(11, 16);
                store_word(12, 20);
                emit(32'h30405073, 0, '0); // csrwi mie,0
                emit(32'h10500073, 0, '0); // wfi
                repeat (3) begin
                    @(negedge clk);
                end
                n_rst = 1'b1;
            end

            initial begin : hold_successor
                wait (n_rst);
                @(negedge clk);
                while (!(DUT.exmem_r.valid && DUT.exmem_r.instruction.pc == 32'(held_mem_pc) &&
                    DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_ex_pc))) begin
                    @(negedge clk);
                end
                force DUT.irq_hold = 1'b1;
                repeat (4) begin
                    @(negedge clk);
                end
                release DUT.irq_hold;
                hold_done = 1'b1;
            end

            always @(posedge clk) begin : memory_and_holds
                word_t captured_product;
                int store_pc;
                if (n_rst) begin
                    if (waiting) begin
                        assert (active && data.address == prior_address &&
                            data.write_data == prior_write_data &&
                            {data.write_enable, data.read_enable} == prior_operation)
                        else begin
                            $fatal(1, "Memory request changed during wait at cycle %0d", cycles);
                        end
                    end
                    waiting = active && !data.hit;
                    prior_address = data.address;
                    prior_write_data = data.write_data;
                    prior_operation = {data.write_enable, data.read_enable};
                    if (!active || data.hit) begin
                        age <= 0;
                    end
                    else begin
                        age <= age + 1;
                    end
                    if (data.hit && data.write_enable) begin
                        store_pc = int'(DUT.exmem_r.instruction.pc >> 2);
                        assert (is_store[store_pc] && data.address == store_address[store_pc] &&
                            data.write_data === store_value[store_pc])
                        else begin
                            $fatal(1, "Store PC=%08x cycle=%0d address=%08x data=%08x expected=%08x",
                                store_pc * 4, cycles, data.address, data.write_data, store_value[store_pc]);
                        end
                        ram[data.address[8:2]] <= data.write_data;
                        stores++;
                    end
                    if (DUT.redirect_ex && DUT.idex_r.instruction.pc == 32'(redirect_pc) &&
                        DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == 32'(wrong_mul_pc)) begin
                        wrong_path_squashes++;
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_mul_pc) && !DUT.ex_ready) begin
                        held_mul_cycles++;
                        if (|DUT.idex_r.forwarding.rs1.writeback) begin
                            held_wb_grants++;
                        end
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_ex_pc) && !DUT.ex_ready) begin
                        held_successor_cycles++;
                    end
                    if (!DUT.exmem_en) begin
                        captured_product = DUT.multiply_result;
                        #1;
                        assert (DUT.multiply_result === captured_product)
                        else begin
                            $fatal(1, "Multiplier capture changed while MEM held at cycle %0d", cycles);
                        end
                    end
                end
            end

            always @(negedge clk) begin : check_retirement
                int index;
                int spacing;
                if (n_rst) begin
                    cycles++;
                    #2;
                    if (DUT.retired.valid && !DUT.retired.trap) begin
                        index = int'(DUT.retired.pc >> 2);
                        assert (retired_count < expected_count && index == expected_order[retired_count])
                        else begin
                            $fatal(1, "Retirement order cycle=%0d entry=%0d PC=%08x expected PC=%08x",
                                cycles, retired_count, DUT.retired.pc, expected_order[retired_count] * 4);
                        end
                        assert (DUT.retired.instruction === instructions[index] &&
                            DUT.retired.rd_write == (expected_rd[index] != 0) &&
                            DUT.retired.rd == 5'(expected_rd[index]) &&
                            DUT.retired.rd_value === expected_value[index])
                        else begin
                            $fatal(1, "Retirement PC=%08x instruction=%08x cycle=%0d rd=%0d value=%08x expected rd=%0d value=%08x",
                                DUT.retired.pc, DUT.retired.instruction, cycles, DUT.retired.rd,
                                DUT.retired.rd_value, expected_rd[index], expected_value[index]);
                        end
                        retirement_cycle[index] = cycles;
                        retired_count++;
                        assert (DUT.csrFile.state.minstret == 64'(retired_count))
                        else begin
                            $fatal(1, "MINSTRET=%0d expected=%0d at PC=%08x",
                                DUT.csrFile.state.minstret, retired_count, DUT.retired.pc);
                        end
                        if (DUT.retired.halt) begin
                            for (int pair_index = 0; pair_index < pair_count; pair_index++) begin
                                spacing = retirement_cycle[pair_end[pair_index]] - retirement_cycle[pair_start[pair_index]];
                                assert (retirement_cycle[pair_start[pair_index]] >= 0 && spacing == pair_spacing[pair_index])
                                else begin
                                    $fatal(1, "Retirement spacing PC=%08x -> %08x got=%0d expected=%0d",
                                        pair_start[pair_index] * 4, pair_end[pair_index] * 4,
                                        spacing, pair_spacing[pair_index]);
                                end
                            end
                            assert (retired_count == expected_count && stores == 3 &&
                                held_mul_cycles >= DATA_WAIT_CYCLES && held_wb_grants > 0 &&
                                held_successor_cycles >= 4 && hold_done && wrong_path_squashes == 1 &&
                                retirement_cycle[wrong_mul_pc >> 2] == -1)
                            else begin
                                $fatal(1, "Coverage missing: retired=%0d/%0d stores=%0d held_mul=%0d wb_grants=%0d held_successor=%0d hold_done=%0d wrong_path_squashes=%0d",
                                    retired_count, expected_count, stores, held_mul_cycles,
                                    held_wb_grants, held_successor_cycles, hold_done, wrong_path_squashes);
                            end
                            $display("TIMING: independent=%0d dependent=%0d distance2=%0d distance3=%0d stream=8 MULs/%0d cycles",
                                retirement_cycle[pair_end[0]] - retirement_cycle[pair_start[0]],
                                retirement_cycle[pair_end[1]] - retirement_cycle[pair_start[1]],
                                retirement_cycle[pair_end[2]] - retirement_cycle[pair_start[2]],
                                retirement_cycle[pair_end[3]] - retirement_cycle[pair_start[3]],
                                retirement_cycle[stream_end] - retirement_cycle[stream_start] + 1);
                            $display("CASE: multiply_pipeline: %0d retirements, 144 corner products, RAW/control/store dependencies, waits, squash and MINSTRET", retired_count);
                            done = 1'b1;
                        end
                    end
                    assert (cycles < 3000)
                    else begin
                        $fatal(1, "multiply_pipeline timeout cycle=%0d retired=%0d/%0d PC=%08x",
                            cycles, retired_count, expected_count, DUT.pc);
                    end
                end
            end
