// Two datapaths run divide and remainder sequences with data waits of 40 and 48 cycles.
// Check arithmetic, fused results, interrupt ordering and retirement.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;
            localparam int DATA_WAIT_CYCLES = case_index == 0 ? 40 : 48;

            localparam int ROM_WORDS = 2048;
            localparam int DIV_BITS = core_uarch_pkg::DIV_BITS;
            localparam int MAX_DIVIDE_CYCLES = 1 + (32 + DIV_BITS - 1) / DIV_BITS;
            // Eight drain cycles separate EX occupants after the longest divide.
            localparam int BUBBLE_FETCH_CYCLES = MAX_DIVIDE_CYCLES + 8;
            // Return the successor before the full-length divide releases EX.
            localparam int EMPTY_DECODE_FETCH_CYCLES = MAX_DIVIDE_CYCLES - 1 < 5
                ? MAX_DIVIDE_CYCLES - 1 : 5;
            logic clk = 1'b0;
            logic n_rst = 1'b0;
            icache_if fetch();
            dcache_if data();
            logic external_irq = 1'b0;
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, external_irq);
            word_t instructions[ROM_WORDS];
            word_t expected_value[ROM_WORDS];
            int expected_ex_cycles[ROM_WORDS];
            int ex_entry_cycle[ROM_WORDS];
            bit release_checked[ROM_WORDS];
            int expected_rd[ROM_WORDS];
            int expected_order[ROM_WORDS];
            int retirement_cycle[ROM_WORDS];
            word_t model_registers[32];
            word_t ram[128];
            word_t store_value[ROM_WORDS];
            word_t store_address[ROM_WORDS];
            bit is_store[ROM_WORDS];
            word_t corners[6];
            int pair_start[128];
            int pair_end[128];
            int pair_spacing[128];
            int pair_count = 0;
            int emitted = 0;
            int expected_count = 0;
            int retired_count = 0;
            int cycles = 0;
            int age = 0;
            int stores = 0;
            int held_div_cycles = 0;
            int held_wb_grants = 0;
            int held_successor_cycles = 0;
            int held_div_pc;
            int held_ex_pc;
            int wrong_path_squashes = 0;
            int wrong_div_pc;
            int redirect_pc;
            int producer;
            int stream_start;
            int stream_end;
            bit [1:0] hold_done = '0;
            int traps = 0;
            int returns = 0;
            int reported_returns = 0;
            int interrupted_entries[2] = '{default:0};
            int interrupt_pc[2];
            int isolate_div_pc;
            int isolate_captures = 0;
            int zero_wait_pc;
            int zero_completed_waits = 0;
            int latency_checks = 0;
            int completed_waits = 0;
            int younger_waits = 0;
            int empty_decode_div_pc;
            int fetch_age = 0;
            int bubble_pair_pc;
            int bubble_fetch_age = 0;
            int fused_releases = 0;
            int pair_mem_waits = 0;
            int interrupt_pair_waits = 0;
            int mem_pair_pc;
            int empty_decode_captures = 0;
            int rising_cycles = 0;
            int mid_iteration_irqs = 0;
            int capture_cycle_irqs = 0;
            int resumed_entry_cycle[2] = '{default:0};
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
            assign fetch.hit = n_rst && fetch.read_enable &&
                !(fetch.address == 32'(empty_decode_div_pc + 4) && fetch_age < EMPTY_DECODE_FETCH_CYCLES) &&
                !(fetch.address == 32'(bubble_pair_pc) && bubble_fetch_age < BUBBLE_FETCH_CYCLES);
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

            function automatic word_t div_encoding(input int op, input int rd, input int rs1, input int rs2);
                return {7'b0000001, 5'(rs2), 5'(rs1), 3'(op + 4), 5'(rd), 7'b0110011};
            endfunction

            function automatic word_t reference_divide(input int op, input word_t a, input word_t b);
                if (b == '0) begin
                    return op >= 2 ? a : 32'hffffffff;
                end
                if ((op == 0 || op == 2) && a == 32'h80000000 && b == 32'hffffffff) begin
                    return op == 2 ? 32'h0 : 32'h80000000;
                end
                case (op)
                    0: begin
                        return $signed(a) / $signed(b);
                    end

                    1: begin
                        return a / b;
                    end

                    2: begin
                        return $signed(a) % $signed(b);
                    end

                    3: begin
                        return a % b;
                    end

                    default: begin
                        $fatal(1, "Invalid division operation");
                        return 'x;
                    end
                endcase
            endfunction

            // Capture counts as one EX cycle. Negative signed operands use the same
            // conservative length bound as the divider's parallel group counter.
            function automatic int divide_cycles(input int op, input word_t a, input word_t b);
                word_t length_bound;
                int length;
                length_bound = (!(op & 1) && a[31]) ? {~a[30:0], 1'b1} : a;
                length = 0;
                for (int bit_index = 0; bit_index < 32; bit_index++) begin
                    if (length_bound[bit_index]) begin
                        length = bit_index + 1;
                    end
                end
                if (b == '0 || length == 0) begin
                    return 2;
                end
                return 1 + (length + DIV_BITS - 1) / DIV_BITS;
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
                // Round the LUI value up when ADDI's signed 12-bit low part is negative.
                upper = (value + 32'h800) & 32'hfffff000;
                emit({upper[31:12], 5'(rd), 7'b0110111}, rd, upper);
                immediate(rd, rd, int'($signed(value[11:0])));
            endtask

            task automatic divide(input int op, input int rd, input int rs1, input int rs2);
                word_t previous_instruction;
                bit reuse_expected;
                previous_instruction = emitted > 0 ? instructions[emitted - 1] : '0;
                reuse_expected = previous_instruction[31:25] == 7'b0000001 &&
                    previous_instruction[6:0] == 7'b0110011 && previous_instruction[14] &&
                    previous_instruction[12] == 1'(op) &&
                    previous_instruction[19:15] == 5'(rs1) && previous_instruction[24:20] == 5'(rs2) &&
                    previous_instruction[11:7] != 5'(rs1) && previous_instruction[11:7] != 5'(rs2) &&
                    emitted * 4 != bubble_pair_pc;
                expected_ex_cycles[emitted] = reuse_expected ? 1 :
                    divide_cycles(op, model_registers[rs1], model_registers[rs2]);
                emit(div_encoding(op, rd, rs1, rs2), rd,
                    reference_divide(op, model_registers[rs1], model_registers[rs2]));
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
                    $display("SKIP: divide_pipeline: division is not built");
                    done = 1'b1;
                    disable build_program;
                end
                // Leave three cycles beyond the longest divide for older-stage drain.
                assert (DATA_WAIT_CYCLES > divide_cycles(1, 32'hffffffff, 32'd1) + 3)
                else begin
                    $fatal(1, "DATA_WAIT_CYCLES must exceed divider execution latency");
                end
                instructions = '{default:32'h00000013}; // addi x0,x0,0
                model_registers = '{default:'0};
                ram = '{default:'0};
                retirement_cycle = '{default:-1};
                corners = '{32'h00000000, 32'h00000001, 32'h80000000,
                    32'hffffffff, 32'h7fffffff, 32'h80000001};
                // Words 64-66 are bytes 0x100-0x108 from the x10 base; the data stub
                // delays 0x104 and 0x108.
                ram[64] = 32'hfffffffd;
                ram[65] = 32'h12345678;
                ram[66] = 32'h87654321;
                // Commit interrupt setup before any arithmetic under test.
                constant(3, 32'h1800);
                emit(32'h30519073, 0, '0); // csrw mtvec,x3
                // MIE.MEIE (bit 11) enables the external interrupt source.
                constant(3, 32'h800);
                emit(32'h30419073, 0, '0); // csrw mie,x3
                emit(32'h30046073, 0, '0); // csrsi mstatus,8
                immediate(10, 0, 256);
                // Every ordered corner pair checks all four operations, including
                // zero divisors and signed overflow. Results are checked at retirement.
                for (int a = 0; a < 6; a++) begin
                    for (int b = 0; b < 6; b++) begin
                        constant(1, corners[a]);
                        constant(2, corners[b]);
                        for (int op = 0; op < 4; op++) begin
                            divide(op, 3 + op, 1, 2);
                        end
                    end
                end
                // The short fetch miss fills decode before this full-length divide releases.
                constant(1, 32'h80000001);
                immediate(2, 0, 9);
                producer = emitted;
                empty_decode_div_pc = emitted * 4;
                divide(0, 3, 1, 2);
                immediate(4, 0, 17);
                timing_pair(producer, emitted - 1, 1);
                producer = emitted;
                divide(0, 3, 1, 2);
                immediate(4, 3, 1);
                timing_pair(producer, emitted - 1, 2);
                producer = emitted;
                divide(1, 3, 1, 2);
                immediate(8, 0, 19);
                immediate(4, 3, 2);
                timing_pair(producer, emitted - 1, 2);
                producer = emitted;
                divide(2, 3, 1, 2);
                immediate(8, 0, 20);
                immediate(9, 0, 21);
                immediate(4, 3, 3);
                timing_pair(producer, emitted - 1, 3);
                stream_start = emitted;
                // Stream destinations are x3-x9 and x11; x10 holds the data base.
                for (int index = 0; index < 8; index++) begin
                    divide(index % 4, index < 7 ? 3 + index : 11, 1, 2);
                    if (index > 0) begin
                        timing_pair(emitted - 2, emitted - 1, expected_ex_cycles[emitted - 1]);
                    end
                end
                stream_end = emitted - 1;
                producer = emitted;
                divide(0, 3, 1, 2);
                store_word(3, 12);
                timing_pair(producer, emitted - 1, 2);
                load_word(4, 12, model_registers[3]);
                producer = emitted;
                load_word(5, 0, ram[64]);
                divide(3, 6, 5, 2);
                timing_pair(producer, emitted - 1, expected_ex_cycles[emitted - 1] + 1);
                producer = emitted;
                divide(0, 3, 1, 2);
                divide(1, 4, 3, 2);
                timing_pair(producer, emitted - 1, expected_ex_cycles[emitted - 1] + 1);
                divide(0, 0, 1, 2);
                immediate(4, 0, 23);
                // The branch consumes x3=0. Mispredict into the wrong-path
                // instruction from either the target or the fall-through.
                producer = emitted;
                divide(0, 3, 0, 2);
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
                wrong_div_pc = emitted * 4;
                wrong_path(div_encoding(0, 13, 1, 2));
                wrong_path(addi(13, 0, 99));
                immediate(14, 13, 0);
                // DIV creates the JALR target; sequential poison is not retired.
                immediate(1, 0, (emitted + 5) * 4);
                immediate(2, 0, 1);
                producer = emitted;
                divide(0, 3, 1, 2);
                emit({12'b0, 5'd3, 3'b000, 5'd0, 7'b1100111}, 0, '0); // jalr x0,0(x3)
                timing_pair(producer, emitted - 1, 2);
                wrong_path(div_encoding(3, 13, 1, 2));
                immediate(15, 13, 0);
                // A forwarded zero divisor transfers one edge after capture. An
                // independent successor follows immediately; a dependent
                // successor waits for WB.
                immediate(1, 0, -7);
                immediate(2, 0, 0);
                producer = emitted;
                divide(0, 3, 1, 2);
                immediate(4, 0, 17);
                timing_pair(producer, emitted - 1, 1);
                producer = emitted;
                divide(2, 3, 1, 2);
                immediate(4, 3, 1);
                timing_pair(producer, emitted - 1, 2);
                immediate(2, 0, 9);
                immediate(1, 0, 7);
                divide(0, 3, 1, 2);
                divide(1, 4, 0, 2);
                // Trial 0: negative dividend with a positive divisor.
                // Trial 1: signed overflow (minimum signed word divided by minus one).
                // Trial 2: negative dividend divided by zero.
                // Trial 3: zero dividend with a nonzero divisor.
                for (int trial = 0; trial < 4; trial++) begin
                    constant(1, trial == 0 ? 32'hffffff9b : trial == 1 ? 32'h80000000 : trial == 2 ? 32'hffffff9b : 32'h0);
                    constant(2, trial == 0 ? 32'd7 : trial == 1 ? 32'hffffffff : trial == 2 ? 32'h0 : 32'd7);
                    for (int order_index = 0; order_index < 4; order_index++) begin
                        producer = emitted;
                        divide(order_index, 3, 1, 2);
                        divide(order_index ^ 2, 4, 1, 2);
                        timing_pair(producer, emitted - 1, 1);
                        divide(order_index, 5, 1, 2);
                        divide(order_index, 6, 1, 2);
                    end
                end
                // The next divide captures different signedness while the preceding
                // divide owns MEM and supplies its writeback value.
                immediate(1, 0, -101);
                immediate(2, 0, 7);
                isolate_div_pc = emitted * 4;
                divide(0, 3, 1, 2);
                divide(3, 4, 1, 2);
                // div x1 and div x2 write a source of the next divide, forcing a
                // dependency bubble and a fresh capture; div x2 itself fuses with the
                // rem before it.
                immediate(1, 0, -101);
                immediate(2, 0, 7);
                divide(0, 1, 1, 2);
                divide(2, 3, 1, 2);
                divide(0, 2, 1, 2);
                divide(2, 3, 1, 2);
                // The first divide fuses with the rem above; then signedness (DIV to
                // REMU), source order (REM x2,x1 to DIV x1,x2) and an intervening ADDI
                // each break reuse.
                divide(0, 3, 1, 2);
                divide(3, 4, 1, 2);
                divide(2, 5, 2, 1);
                divide(0, 3, 1, 2);
                immediate(8, 0, 1);
                divide(2, 4, 1, 2);
                // The long fetch miss exceeds the selected divide latency plus stage drain.
                // The second adjacent divide reaches ID after EX has drained.
                divide(0, 3, 1, 2);
                bubble_pair_pc = emitted * 4;
                divide(2, 4, 1, 2);
                // An older load stalls the first divide with its reuse successor in ID.
                load_word(6, 4, ram[65]);
                mem_pair_pc = emitted * 4;
                divide(0, 3, 1, 2);
                divide(2, 4, 1, 2);
                // A completed zero-divisor result waits in DONE behind the older load.
                load_word(6, 4, ram[65]);
                zero_wait_pc = emitted * 4;
                divide(3, 7, 1, 0);
                immediate(8, 7, 1);
                // x5 forwards from WB on the first held cycle, then WB drains.
                immediate(2, 0, 7);
                constant(5, 32'h8000000d);
                load_word(6, 4, ram[65]);
                held_div_pc = emitted * 4;
                divide(0, 7, 5, 2);
                immediate(8, 7, 1);
                load_word(6, 8, ram[66]);
                divide(2, 9, 5, 6);
                divide(3, 11, 5, 6);
                held_ex_pc = emitted * 4;
                interrupt_pc[0] = held_ex_pc;
                // The interrupt handler retires before the interrupted divide restarts.
                // Both handlers count in x8, which the program last writes before the
                // first interrupt.
                begin
                    int resume_emitted;
                    resume_emitted = emitted;
                    emitted = 'h1800 >> 2;
                    immediate(8, 8, 1);
                    emit(32'h30200073, 0, '0); // mret
                    emitted = resume_emitted;
                end
                // Signed x5 = 0x8000000d has a 32-bit length bound, so the interrupted
                // DIV runs all ceil(32/DIV_BITS) groups.
                divide(0, 12, 5, 2);
                divide(2, 14, 5, 2);
                // A second vector gives each handler invocation a distinct scoreboard PC.
                constant(3, 32'h1840);
                emit(32'h30519073, 0, '0); // csrw mtvec,x3
                constant(5, 32'h12345); // 17-bit dividend leaves ceil(17/DIV_BITS) groups.
                interrupt_pc[1] = emitted * 4;
                begin
                    int resume_emitted;
                    resume_emitted = emitted;
                    emitted = 'h1840 >> 2;
                    immediate(8, 8, 1);
                    emit(32'h30200073, 0, '0); // mret
                    emitted = resume_emitted;
                end
                divide(0, 13, 5, 2);
                divide(2, 15, 5, 2);
                store_word(11, 16);
                store_word(12, 20);
                emit(32'h30405073, 0, '0); // csrwi mie,0
                emit(32'h10500073, 0, '0); // wfi
                repeat (3) begin
                    @(negedge clk);
                end
                n_rst = 1'b1;
            end

                if (EXTENSIONS[12]) begin : interrupt_stimulus
                    initial begin : interrupt_divide
                        wait (n_rst);
                        // Trial 0 restarts a full-length dividend; trial 1 restarts 17 bits.
                        // Wait for an unfinished BUSY iteration when one exists. A one-step
                        // divide is held only during capture, which is its cancellation point.
                        for (int trial = 0; trial < 2; trial++) begin
                            wait (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(interrupt_pc[trial]));
                            if (expected_ex_cycles[interrupt_pc[trial] >> 2] > 2) begin
                                wait (DUT.divide.divider_inst.state == DUT.divide.divider_inst.DIV_BUSY &&
                                    !DUT.divide.divider_inst.last_step);
                                mid_iteration_irqs++;
                            end
                            else begin
                                capture_cycle_irqs++;
                            end
                            @(negedge clk);
                            #1;
                            assert (DUT.divide_hold)
                            else begin
                                $fatal(1, "Interrupt trial %0d missed the working divide", trial);
                            end
                            external_irq = 1'b1;
                            wait (DUT.trap_request_valid);
                            @(posedge clk);
                            #2;
                            assert (DUT.csrFile.state.mepc == 32'(interrupt_pc[trial]) &&
                                DUT.csrFile.state.mcause == 32'h8000000b) // interrupt bit + machine external cause 11
                            else begin
                                $fatal(1, "Wrong interrupted divide context in trial %0d", trial);
                            end
                            external_irq = 1'b0;
                            hold_done[trial] = 1'b1;
                        end
                    end
                end


                if (EXTENSIONS[12]) begin : divide_capture_monitor
                    always @(posedge clk) begin
                        if (n_rst && DUT.exmem_r.valid && DUT.exmem_r.instruction.pc == 32'(isolate_div_pc) &&
                            DUT.divide.divif.request &&
                            DUT.divide.divider_inst.state == DUT.divide.divider_inst.DIV_IDLE) begin
                            isolate_captures++;
                        end
                    end
                end

            // Sample before the edge and compare after the packet boundary updates.
            always @(posedge clk) begin : check_divide_transfer
                logic [32:0] transfer_result;
                if (n_rst && DUT.ex_fire && DUT.idex_r.control.writeback.source == DIV_OUT) begin
                    transfer_result = {DUT.exmem_n.result.divide_negate, DUT.exmem_n.result.divide_magnitude};
                    #1;
                    assert ({DUT.exmem_r.result.divide_negate, DUT.exmem_r.result.divide_magnitude} === transfer_result)
                    else begin
                        $fatal(1, "EX/MEM divide payload differs from the transfer fields");
                    end
                end
            end

            // A held MEM packet owns its result across younger capture and iteration.
            always @(posedge clk) begin : check_held_mem_divide
                logic [32:0] held_result;
                if (n_rst && DUT.exmem_r.valid && DUT.exmem_r.control.writeback.source == DIV_OUT &&
                    !DUT.exmem_en) begin
                    held_result = {DUT.exmem_r.result.divide_negate, DUT.exmem_r.result.divide_magnitude};
                    #1;
                    assert ({DUT.exmem_r.result.divide_negate, DUT.exmem_r.result.divide_magnitude} === held_result)
                    else begin
                        $fatal(1, "Held MEM divide result changes across an EX edge");
                    end
                end
            end

            // Sample the MEM value before the boundary can replace its occupant.
            always @(posedge clk) begin : check_mem_divide_result
                word_t result;
                result = DUT.exmem_r.result.divide_negate
                    ? -DUT.exmem_r.result.divide_magnitude : DUT.exmem_r.result.divide_magnitude;
                if (n_rst && DUT.exmem_r.valid && DUT.exmem_r.control.writeback.source == DIV_OUT &&
                    DUT.exmem_r.registers.rd != 0) begin
                    assert (result === expected_value[DUT.exmem_r.instruction.pc >> 2])
                    else begin
                        $fatal(1, "MEM divide result PC=%08x got=%08x expected=%08x",
                            DUT.exmem_r.instruction.pc, result,
                            expected_value[DUT.exmem_r.instruction.pc >> 2]);
                    end
                end
            end

            always @(posedge clk) begin : memory_and_holds
                int store_pc;
                int div_index;
                int elapsed;
                if (n_rst) begin
                    rising_cycles++;
                    if (DUT.mret_accept) begin
                        returns++;
                    end
                    if (fetch.address == 32'(bubble_pair_pc) && bubble_fetch_age < BUBBLE_FETCH_CYCLES) begin
                        bubble_fetch_age <= bubble_fetch_age + 1;
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(mem_pair_pc) &&
                        !DUT.mem_ready && DUT.ifid_r.valid &&
                        DUT.ifid_r.instruction.pc == 32'(mem_pair_pc + 4)) begin
                        pair_mem_waits++;
                    end
                    if (DUT.irq_hold && DUT.ifid_r.valid &&
                        DUT.ifid_r.instruction.pc == DUT.idex_r.instruction.pc + 4 &&
                        DUT.ifid_r.instruction.encoding.raw[14:12] == 3'b110) begin
                        interrupt_pair_waits++;
                    end
                    if (fetch.address == 32'(empty_decode_div_pc + 4) && fetch_age < EMPTY_DECODE_FETCH_CYCLES) begin
                        fetch_age <= fetch_age + 1;
                    end
                    if (DUT.divide_hold && !DUT.ifid_r.valid && DUT.ifid_en) begin
                        empty_decode_captures++;
                    end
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
                        DUT.ifid_r.valid && DUT.ifid_r.instruction.pc == 32'(wrong_div_pc)) begin
                        wrong_path_squashes++;
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_div_pc) && !DUT.ex_ready) begin
                        held_div_cycles++;
                        if (|DUT.idex_r.forwarding.rs1.writeback) begin
                            held_wb_grants++;
                        end
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_ex_pc) && !DUT.ex_ready) begin
                        held_successor_cycles++;
                    end
                    if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(held_div_pc) &&
                        !DUT.divide_hold && !DUT.mem_ready) begin
                        completed_waits++;
                    end
                    if (DUT.divide_hold && DUT.ifid_r.valid) begin
                        younger_waits++;
                    end
                    // Check release against capture age even when MEM or IRQ holds EX.
                    // Re-entry overwrites the age, so a restart must capture and skip again.
                    if (DUT.idex_r.valid && DUT.idex_r.control.writeback.source == DIV_OUT) begin
                        div_index = int'(DUT.idex_r.instruction.pc >> 2);
                        elapsed = rising_cycles - ex_entry_cycle[div_index];
                        assert (DUT.divide_hold == (elapsed < expected_ex_cycles[div_index]))
                        else begin
                            $fatal(1, "Divide release PC=%08x age=%0d expected EX cycles=%0d hold=%0b",
                                div_index * 4, elapsed, expected_ex_cycles[div_index], DUT.divide_hold);
                        end
                        if (!DUT.divide_hold && !release_checked[div_index]) begin
                            release_checked[div_index] = 1'b1;
                            latency_checks++;
                            if (DUT.idex_r.control.divide_reuse) begin
                                fused_releases++;
                            end
                        end
                        if (DUT.idex_r.instruction.pc == 32'(zero_wait_pc) &&
                            !DUT.divide_hold && !DUT.mem_ready && elapsed > 1) begin
                            zero_completed_waits++;
                        end
                    end
                    for (int trial = 0; trial < 2; trial++) begin
                        if (DUT.idex_r.valid && DUT.idex_r.instruction.pc == 32'(interrupt_pc[trial]) && DUT.ex_fire) begin
                            assert (interrupted_entries[trial] == 2 &&
                                rising_cycles - resumed_entry_cycle[trial] == expected_ex_cycles[interrupt_pc[trial] >> 2])
                            else begin
                                $fatal(1, "Resumed divide trial=%0d expected=%0d EX cycles, got=%0d",
                                    trial, expected_ex_cycles[interrupt_pc[trial] >> 2],
                                    rising_cycles - resumed_entry_cycle[trial]);
                            end
                        end
                    end
                    if (DUT.idex_en && DUT.idex_n.valid && DUT.idex_n.control.writeback.source == DIV_OUT) begin
                        div_index = int'(DUT.idex_n.instruction.pc >> 2);
                        ex_entry_cycle[div_index] = rising_cycles;
                        release_checked[div_index] = 1'b0;
                        for (int trial = 0; trial < 2; trial++) begin
                            if (DUT.idex_n.instruction.pc == 32'(interrupt_pc[trial])) begin
                                interrupted_entries[trial]++;
                                if (interrupted_entries[trial] == 2) begin
                                    resumed_entry_cycle[trial] = rising_cycles;
                                end
                            end
                        end
                    end
                    if (DUT.irq_accept) begin
                        traps++;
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
                        if (DUT.retired.instruction == 32'h30200073) begin
                            reported_returns++;
                        end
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
                                held_div_cycles >= DATA_WAIT_CYCLES && held_wb_grants > 0 &&
                                held_successor_cycles >= expected_ex_cycles[held_ex_pc >> 2] && (&hold_done) && wrong_path_squashes == 1 &&
                                traps == 2 && returns == 2 && reported_returns == 2 &&
                                mid_iteration_irqs == int'(expected_ex_cycles[interrupt_pc[0] >> 2] > 2) +
                                    int'(expected_ex_cycles[interrupt_pc[1] >> 2] > 2) &&
                                mid_iteration_irqs + capture_cycle_irqs == 2 &&
                                interrupted_entries[0] == 2 && interrupted_entries[1] == 2 &&
                                zero_completed_waits > 0 && fused_releases >= 48 && isolate_captures == 1 &&
                                pair_mem_waits > 0 && interrupt_pair_waits > 0 && bubble_fetch_age == BUBBLE_FETCH_CYCLES &&
                                completed_waits > 0 && younger_waits > 0 && empty_decode_captures > 0 &&
                                retirement_cycle[wrong_div_pc >> 2] == -1)
                            else begin
                                $fatal(1, "Coverage missing: retired=%0d/%0d stores=%0d held_div=%0d wb_grants=%0d held_successor=%0d hold_done=%0d wrong_path_squashes=%0d",
                                    retired_count, expected_count, stores, held_div_cycles,
                                    held_wb_grants, held_successor_cycles, hold_done, wrong_path_squashes);
                            end
                            $display("TIMING: independent=%0d dependent=%0d distance2=%0d distance3=%0d stream=8 DIVs/%0d cycles",
                                retirement_cycle[pair_end[0]] - retirement_cycle[pair_start[0]],
                                retirement_cycle[pair_end[1]] - retirement_cycle[pair_start[1]],
                                retirement_cycle[pair_end[2]] - retirement_cycle[pair_start[2]],
                                retirement_cycle[pair_end[3]] - retirement_cycle[pair_start[3]],
                                retirement_cycle[stream_end] - retirement_cycle[stream_start] + 1);
                            $display("COVERAGE: completed_waits=%0d zero_completed_waits=%0d younger_waits=%0d empty_decode_captures=%0d interrupted_entries=%0d/%0d traps=%0d returns=%0d latency_checks=%0d",
                                completed_waits, zero_completed_waits, younger_waits, empty_decode_captures,
                                interrupted_entries[0], interrupted_entries[1], traps, returns, latency_checks);
                            $display("INTERRUPTS: DIV_BITS=%0d mid_iteration=%0d capture_cycle=%0d",
                                DIV_BITS, mid_iteration_irqs, capture_cycle_irqs);
                            $display("FUSION: releases=%0d MEM pair waits=%0d interrupt ID waits=%0d bubble fetch=%0d",
                                fused_releases, pair_mem_waits, interrupt_pair_waits, bubble_fetch_age);
                            $display("CASE: divide_pipeline: %0d retirements, 144 corner divisions, RAW/control/store dependencies, waits, squash and MINSTRET", retired_count);
                            done = 1'b1;
                        end
                    end
                    assert (cycles < 15000)
                    else begin
                        $fatal(1, "divide_pipeline timeout cycle=%0d retired=%0d/%0d PC=%08x",
                            cycles, retired_count, expected_count, DUT.pc);
                    end
                end
            end
