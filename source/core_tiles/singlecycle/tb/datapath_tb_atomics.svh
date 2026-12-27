// Run LR, SC and every AMO with zero-wait memory under A. Model a DMA write
// while an SC waits for its line lock and after an AMO read completes. Check
// that LR, SC and an AMO past installed RAM fault before any access. Check
// memory effects, retirement, faults and the configured reservation size.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed

            typedef riscv_pkg::word_t word_t;
            // DATA is the first 4 KiB page in installed RAM and OUTSIDE the
            // first page past it, so one LUI loads either.
            localparam word_t DATA = (memory_map_pkg::RAM_BASE + 32'hfff) & ~32'hfff;
            // DATA is page aligned. A reservation larger than one word covers
            // DATA+4, where SC stores x7 and AMOADD then adds x7 again.
            localparam bit ADJACENT_RESERVED = core_uarch_pkg::RESERVATION_BYTES > 4;
            localparam word_t AFTER_SC = ADJACENT_RESERVED ? 32'd3 : 32'd0;
            localparam word_t AFTER_AMO = AFTER_SC + 32'd3;
            localparam word_t OUTSIDE = (memory_map_pkg::RAM_BASE + `PRISM_RAM_BYTES + 32'hfff) & ~32'hfff;
            localparam word_t LUI_X1_DATA = {DATA[31:12], 12'h0b7}; // lui x1,DATA[31:12]
            localparam word_t LUI_X9_OUTSIDE = {OUTSIDE[31:12], 12'h4b7}; // lui x9,OUTSIDE[31:12]
            localparam int TRAPS = 11;
            localparam word_t TRAP_PCS[TRAPS] = '{32'h58, 32'h8c, 32'h90, 32'h94, 32'h9c, 32'ha4, 32'ha8, 32'hb4,
                32'hd4, 32'hd8, 32'hdc};
            localparam word_t TRAP_CAUSES[TRAPS] = '{32'd11, 32'd4, 32'd6, 32'd6, 32'd7, 32'd5, 32'd7, 32'd7,
                32'd5, 32'd7, 32'd7};
            localparam word_t TRAP_VALUES[TRAPS] = '{32'h0, DATA + 32'h2, DATA + 32'h2, DATA + 32'h2,
                DATA + 32'hf0, DATA + 32'hf4, DATA + 32'hf4, DATA + 32'hf0, OUTSIDE, OUTSIDE, OUTSIDE};
            localparam word_t SC_INVALIDATED_PC = 32'hbc; // SC after the DMA write takes the line.
            localparam word_t DMA_WORD = 32'h12345678; // Value written by the other requester.
            localparam word_t DMA_AMO_PC = 32'hc8; // AMO raced by a pending DMA write.
            localparam word_t END_PC = 32'he4; // jal x0,0 that ends the program
            bit done = 0;
            logic clk = 0;
            logic n_rst = 0;
            logic halted;
            logic invalidate;
            logic [31:0] code[0:127];
            word_t memory[0:63]; // data bytes DATA to DATA+0xff
            logic access_done;
            logic access_is_atomic;
            logic access_is_amo;
            logic retiring;
            logic lock_granted;
            logic locked_write_done;
            logic dma_completed;
            logic amo_dma_pending;
            logic amo_dma_completed;
            logic amo_dma_write;
            word_t pc;

            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath_report_if report();
            datapath DUT(.clk(clk),.n_rst(n_rst),.fetch(fetch),.data(data),.report(report),
                .halted(halted),.invalidate_instruction(invalidate),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));

            // Zero-wait memory. Reads of DATA+0xf4 and writes of DATA+0xf0
            // complete with access_fault, so an AMO can fault in either access.
            logic data_fault;
            assign data_fault = (data.read_enable && data.address == DATA + 32'hf4) ||
                (data.write_enable && data.address == DATA + 32'hf0);
            assign fetch.hit = fetch.read_enable;
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.read_data = code[fetch.address[8:2]];
            assign data.hit = (data.read_enable || data.write_enable) && !data_fault;
            assign data.access_fault = (data.read_enable || data.write_enable) && data_fault;
            // read_data is meaningful only with a read hit; writes return a marker.
            assign data.read_data = data.read_enable ? memory[data.address[7:2]] : 32'hdeadbeef;
            assign data.flushed = 1;
            assign data.clean_done = data.clean;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = !lock_granted || locked_write_done;
            assign amo_dma_write = amo_dma_pending && !(data.lock && lock_granted);
            assign data.snooped = n_rst && ((pc == SC_INVALIDATED_PC && data.lock && !dma_completed) ||
                amo_dma_write);
            assign data.snooped_address = DATA;
            assign access_done = data.hit || data.access_fault;
            assign pc = DUT.pc;
            assign access_is_atomic = code[pc[8:2]][6:0] == 7'h2f;
            assign access_is_amo = access_is_atomic && code[pc[8:2]][31:27] != 5'h02 &&
                code[pc[8:2]][31:27] != 5'h03;
            assign retiring = n_rst && report.retired[0].valid && !report.retired[0].trap;

            // Expected effects keyed by PC; every instruction runs once.
            typedef struct {
                word_t address;
                logic [4:0] rd; // 0 when rd is not written
                word_t rd_value;
                word_t read_value;
                word_t write_value;
                int reads; // completed read accesses, faulted or not
                int writes; // completed write accesses, faulted or not
                bit read_effect;
                bit write_effect;
            } expectation_t;
            expectation_t expected[int];
            int reads[int];
            int writes[int];
            int retired[int];
            word_t trap_pc[$];
            word_t trap_cause[$];
            word_t trap_value[$];

            task automatic expect_memory(input int at, input word_t address, input logic [4:0] rd,
                    input word_t rd_value, input bit read_effect, input word_t read_value,
                    input bit write_effect, input word_t write_value, input int access_reads,
                    input int access_writes);
                expected[at] = '{address, rd, rd_value, read_value, write_value, access_reads,
                    access_writes, read_effect, write_effect};
            endtask

            always @(posedge clk) begin
                if (!n_rst) begin
                    lock_granted <= 1'b0;
                    locked_write_done <= 1'b0;
                    dma_completed <= 1'b0;
                    amo_dma_pending <= 1'b0;
                    amo_dma_completed <= 1'b0;
                end
                else begin
                    // The DMA write owns this line before the pending lock is granted.
                    lock_granted <= data.lock && !data.snooped;
                    locked_write_done <= data.lock && data.write_enable && data.hit;
                    if (pc == DMA_AMO_PC && data.read_enable && data.hit) begin
                        amo_dma_pending <= 1'b1;
                    end

                    if (amo_dma_write) begin
                        memory[0] <= DMA_WORD;
                        amo_dma_pending <= 1'b0;
                        amo_dma_completed <= 1'b1;
                    end
                    else if (data.snooped) begin
                        memory[0] <= DMA_WORD;
                        dma_completed <= 1'b1;
                    end
                end

                if (n_rst && access_is_amo && (data.read_enable || data.write_enable) &&
                    !(data.lock && !data.lock_wait)) begin
                    $fatal(1, "PC %h: AMO access before the cache grants its lock", pc);
                end

                if (n_rst && access_done) begin
                    if (data.read_enable) begin
                        reads[pc] = reads.exists(pc) ? reads[pc] + 1 : 1;
                    end

                    if (data.write_enable) begin
                        if (data.lock && data.lock_wait) begin
                            $fatal(1, "PC %h: write before the cache grants its lock", pc);
                        end

                        // An AMO's write follows its own completed read.
                        if (access_is_amo &&
                            (!reads.exists(pc) || reads[pc] != 1)) begin
                            $fatal(1, "PC %h: AMO write before its read", pc);
                        end

                        writes[pc] = writes.exists(pc) ? writes[pc] + 1 : 1;
                        if (data.hit) begin
                            memory[data.address[7:2]] <= data.write_data;
                        end
                    end
                end

                if (n_rst && DUT.csrfif.trap_enter) begin
                    trap_pc.push_back(pc);
                    trap_cause.push_back(DUT.csrfif.trap_cause);
                    trap_value.push_back(DUT.csrfif.trap_value);
                end
            end

            always @(negedge clk) begin
                #1;
                if (retiring) begin
                    datapath_report_pkg::retirement_t record;
                    int at;
                    record = report.retired[0];
                    at = int'(record.pc);
                    retired[at] = 1;
                    if (expected.exists(at)) begin
                        if (record.rd_write != (expected[at].rd != 0) || record.rd != expected[at].rd ||
                            record.rd_value != (expected[at].rd != 0 ? expected[at].rd_value : 0) ||
                            !record.memory_completed || record.memory_address != expected[at].address ||
                            record.read_mask != (expected[at].read_effect ? 4'hf : 4'h0) ||
                            record.write_mask != (expected[at].write_effect ? 4'hf : 4'h0) ||
                            record.read_value != expected[at].read_value ||
                            record.write_value != expected[at].write_value) begin
                            $fatal(1, "PC %h record rd=x%0d %h address %h read %h/%h write %h/%h", at,
                                record.rd, record.rd_value, record.memory_address, record.read_mask,
                                record.read_value, record.write_mask, record.write_value);
                        end
                    end

                    if (at == END_PC) begin
                        foreach (expected[key]) begin
                            if (!retired.exists(key) && expected[key].rd != 5'd31) begin
                                $fatal(1, "PC %h did not retire", key);
                            end

                            if ((reads.exists(key) ? reads[key] : 0) != expected[key].reads ||
                                (writes.exists(key) ? writes[key] : 0) != expected[key].writes) begin
                                $fatal(1, "PC %h issued %0d reads and %0d writes", key,
                                    reads.exists(key) ? reads[key] : 0, writes.exists(key) ? writes[key] : 0);
                            end
                        end

                        if (trap_pc.size() != TRAPS) begin
                            $fatal(1, "%0d traps, expected %0d", trap_pc.size(), TRAPS);
                        end

                        for (int i = 0; i < TRAPS; i++) begin
                            if (trap_pc[i] != TRAP_PCS[i] || trap_cause[i] != TRAP_CAUSES[i] ||
                                trap_value[i] != TRAP_VALUES[i]) begin
                                $fatal(1, "Trap %0d at %h cause %0d value %h", i, trap_pc[i], trap_cause[i],
                                    trap_value[i]);
                            end
                        end

                        if (!amo_dma_completed || memory[0] != DMA_WORD) begin
                            $fatal(1, "DMA after AMO read: completed=%b final word %h expected %h",
                                amo_dma_completed, memory[0], DMA_WORD);
                        end

                        if (!dma_completed || memory[1] != AFTER_AMO || memory[60] != 0 ||
                            DUT.registerFile.regs[5] != 3 || DUT.registerFile.regs[6] != 1) begin
                            $fatal(1, "Final words %h/%h/%h x5=%h x6=%h", memory[0], memory[1], memory[60],
                                DUT.registerFile.regs[5], DUT.registerFile.regs[6]);
                        end

                        $display("CASE LR/SC reservation, DMA overlap, AMO read-modify-write and atomic traps");
                        done = 1;
                    end
                end
            end

            initial begin
                if (!core_uarch_pkg::A_EXTENSION) begin
                    $display("CASE atomic execution needs A; traps checks the illegal-instruction trap");
                    done = 1;
                end
                else if (!memory_map_pkg::is_reservable(DATA + 32'hfc) || memory_map_pkg::is_reservable(OUTSIDE)) begin
                    $display("CASE atomic execution needs a 4 KiB-aligned 256-byte block in installed RAM");
                    done = 1;
                end

                for (int i=0;i<128;i++) begin
                    code[i]=32'h0000006f; // jal x0,0
                end
                for (int i=0;i<64;i++) begin
                    memory[i]=0;
                end
                code[0]=32'h18000693; // addi x13,x0,384
                code[1]=32'h30569073; // csrrw x0,mtvec,x13
                code[2]=LUI_X1_DATA; // lui x1,DATA[31:12]
                code[3]=32'h00500113; // addi x2,x0,5
                code[4]=32'h0020a023; // sw x2,0(x1)
                code[5]=32'h1000a1af; // lr.w x3,(x1)
                code[6]=32'h00700213; // addi x4,x0,7
                code[7]=32'h1840a2af; // sc.w x5,x4,(x1)
                code[8]=32'h1840a32f; // sc.w x6,x4,(x1)
                code[9]=32'h00300393; // addi x7,x0,3
                code[10]=32'h0070a42f; // amoadd.w x8,x7,(x1)
                code[11]=32'h0820a4af; // amoswap.w x9,x2,(x1)
                code[12]=32'hffe00513; // addi x10,x0,-2
                code[13]=32'h80a0a5af; // amomin.w x11,x10,(x1)
                code[14]=32'he020a62f; // amomaxu.w x12,x2,(x1)
                code[15]=32'ha020a72f; // amomax.w x14,x2,(x1)
                code[16]=32'hc0a0a7af; // amominu.w x15,x10,(x1)
                code[17]=32'h2070a1af; // amoxor.w x3,x7,(x1)
                code[18]=32'h6070a1af; // amoand.w x3,x7,(x1)
                code[19]=32'h4040a1af; // amoor.w x3,x4,(x1)
                code[20]=32'h1000a2af; // lr.w x5,(x1)
                code[21]=32'h0020a023; // sw x2,0(x1)
                code[22]=32'h00000073; // ecall
                code[23]=32'h1870a32f; // sc.w x6,x7,(x1)
                code[24]=32'h1000a2af; // lr.w x5,(x1)
                code[25]=32'h00408493; // addi x9,x1,4
                code[26]=32'h1874a32f; // sc.w x6,x7,(x9)
                code[27]=32'h1870a32f; // sc.w x6,x7,(x1)
                code[28]=32'h1000a0af; // lr.w x1,(x1)
                code[29]=LUI_X1_DATA; // lui x1,DATA[31:12]
                code[30]=32'h1820a0af; // sc.w x1,x2,(x1)
                code[31]=LUI_X1_DATA; // lui x1,DATA[31:12]
                code[32]=32'h0074a02f; // amoadd.w x0,x7,(x9)
                code[33]=32'h0004a583; // lw x11,0(x9)
                code[34]=32'h00208493; // addi x9,x1,2
                code[35]=32'h1004a2af; // lr.w x5,(x9)
                code[36]=32'h1874a32f; // sc.w x6,x7,(x9)
                code[37]=32'h0074a32f; // amoadd.w x6,x7,(x9)
                code[38]=32'h0f008493; // addi x9,x1,240
                code[39]=32'h0874a32f; // amoswap.w x6,x7,(x9)
                code[40]=32'h0f408493; // addi x9,x1,244
                code[41]=32'h1004a32f; // lr.w x6,(x9)
                code[42]=32'h4074a32f; // amoor.w x6,x7,(x9)
                code[43] = 32'h0f008493; // addi x9,x1,240
                code[44] = 32'h1004a1af; // lr.w x3,(x9)
                code[45] = 32'h1824a1af; // sc.w x3,x2,(x9)
                code[46] = 32'h1000a1af; // lr.w x3,(x1)
                code[47] = 32'h1870a1af; // sc.w x3,x7,(x1)
                code[48] = 32'h1000a1af; // lr.w x3,(x1)
                code[49] = 32'h1820a1af; // sc.w x3,x2,(x1)
                code[50] = 32'h0070a42f; // amoadd.w x8,x7,(x1)
                code[51] = LUI_X9_OUTSIDE; // lui x9,OUTSIDE[31:12]
                code[52] = 32'h1000a52f; // lr.w x10,(x1)
                code[53] = 32'h1004a2af; // lr.w x5,(x9)
                code[54] = 32'h1874a32f; // sc.w x6,x7,(x9)
                code[55] = 32'h4004a02f; // amoor.w x0,x0,(x9)
                code[56] = 32'h18a0a5af; // sc.w x11,x10,(x1)
                code[57] = 32'h0000006f; // jal x0,0
                code[96]=32'h341026f3; // csrrs x13,mepc,x0
                code[97]=32'h00468693; // addi x13,x13,4
                code[98]=32'h34169073; // csrrw x0,mepc,x13
                code[99]=32'h30200073; // mret
                // Faulting instructions have no record; rd 31 marks expectations
                // that check only their accesses.
                expect_memory(32'h10, DATA, 0, 0, 0, 0, 1, 5, 0, 1); // sw: ordinary store
                expect_memory(32'h14, DATA, 3, 5, 1, 5, 0, 0, 1, 0); // lr.w reserves DATA
                expect_memory(32'h1c, DATA, 5, 0, 0, 0, 1, 7, 0, 1); // sc.w succeeds
                expect_memory(32'h20, DATA, 6, 1, 0, 0, 0, 0, 0, 0); // sc.w after sc.w fails without an access
                expect_memory(32'h28, DATA, 8, 7, 1, 7, 1, 10, 1, 1); // amoadd.w
                expect_memory(32'h2c, DATA, 9, 10, 1, 10, 1, 5, 1, 1); // amoswap.w
                expect_memory(32'h34, DATA, 11, 5, 1, 5, 1, 32'hfffffffe, 1, 1); // amomin.w 5,-2
                expect_memory(32'h38, DATA, 12, 32'hfffffffe, 1, 32'hfffffffe, 1, 32'hfffffffe, 1, 1); // amomaxu.w
                expect_memory(32'h3c, DATA, 14, 32'hfffffffe, 1, 32'hfffffffe, 1, 5, 1, 1); // amomax.w -2,5
                expect_memory(32'h40, DATA, 15, 5, 1, 5, 1, 5, 1, 1); // amominu.w 5,0xfffffffe
                expect_memory(32'h44, DATA, 3, 5, 1, 5, 1, 6, 1, 1); // amoxor.w 5^3
                expect_memory(32'h48, DATA, 3, 6, 1, 6, 1, 2, 1, 1); // amoand.w 6&3
                expect_memory(32'h4c, DATA, 3, 2, 1, 2, 1, 7, 1, 1); // amoor.w 2|7
                expect_memory(32'h54, DATA, 0, 0, 0, 0, 1, 5, 0, 1); // sw to the reserved word keeps the reservation
                expect_memory(32'h5c, DATA, 6, 0, 0, 0, 1, 3, 0, 1); // sc.w succeeds after the store and an ECALL trap
                // sc.w x6,x7,(x9) consumes the reservation on either outcome.
                if (ADJACENT_RESERVED) begin
                    expect_memory(32'h68, DATA + 32'h4, 6, 0, 0, 0, 1, AFTER_SC, 0, 1);
                end
                else begin
                    expect_memory(32'h68, DATA + 32'h4, 6, 1, 0, 0, 0, 0, 0, 0);
                end
                expect_memory(32'h6c, DATA, 6, 1, 0, 0, 0, 0, 0, 0); // sc.w after the clearing sc.w fails
                expect_memory(32'h70, DATA, 1, 3, 1, 3, 0, 0, 1, 0); // lr.w x1,(x1) reserves the old x1 address
                expect_memory(32'h78, DATA, 1, 0, 0, 0, 1, 5, 0, 1); // sc.w x1,x2,(x1) succeeds
                expect_memory(32'h80, DATA + 32'h4, 0, 0, 1, AFTER_SC, 1, AFTER_AMO, 1, 1); // amoadd.w to x0 still writes memory
                expect_memory(32'h84, DATA + 32'h4, 11, AFTER_AMO, 1, AFTER_AMO, 0, 0, 1, 0); // lw sees the AMO result
                expect_memory(32'h8c, DATA + 32'h2, 31, 0, 0, 0, 0, 0, 0, 0); // misaligned lr.w traps before any access
                expect_memory(32'h90, DATA + 32'h2, 31, 0, 0, 0, 0, 0, 0, 0); // misaligned sc.w traps without a reservation
                expect_memory(32'h94, DATA + 32'h2, 31, 0, 0, 0, 0, 0, 0, 0); // misaligned amoadd.w
                expect_memory(32'h9c, DATA + 32'hf0, 31, 0, 0, 0, 0, 0, 1, 1); // amoswap.w write fault after its read
                expect_memory(32'ha4, DATA + 32'hf4, 31, 0, 0, 0, 0, 0, 1, 0); // lr.w read fault
                expect_memory(32'ha8, DATA + 32'hf4, 31, 0, 0, 0, 0, 0, 1, 0); // amoor.w read fault
                expect_memory(32'hb0, DATA + 32'hf0, 3, 0, 1, 0, 0, 0, 1, 0); // lr.w can read the fault-test word
                expect_memory(32'hb4, DATA + 32'hf0, 31, 0, 0, 0, 0, 0, 0, 1); // locked sc.w traps on the write
                expect_memory(32'hb8, DATA, 3, 5, 1, 5, 0, 0, 1, 0); // lr.w before DMA
                expect_memory(SC_INVALIDATED_PC, DATA, 3, 1, 0, 0, 0, 0, 0, 0); // sc.w loses its reservation
                expect_memory(32'hc0, DATA, 3, DMA_WORD, 1, DMA_WORD, 0, 0, 1, 0); // retry lr.w sees DMA data
                expect_memory(32'hc4, DATA, 3, 0, 0, 0, 1, 5, 0, 1); // retry sc.w succeeds
                expect_memory(DMA_AMO_PC, DATA, 8, 5, 1, 5, 1, 8, 1, 1); // AMO precedes the DMA write
                expect_memory(32'hd0, DATA, 10, DMA_WORD, 1, DMA_WORD, 0, 0, 1, 0); // lr.w reserves DATA
                expect_memory(32'hd4, OUTSIDE, 31, 0, 0, 0, 0, 0, 0, 0); // lr.w past installed RAM traps before any access
                expect_memory(32'hd8, OUTSIDE, 31, 0, 0, 0, 0, 0, 0, 0); // sc.w past installed RAM traps before any access
                expect_memory(32'hdc, OUTSIDE, 31, 0, 0, 0, 0, 0, 0, 0); // amoor.w past installed RAM traps before any access
                expect_memory(32'he0, DATA, 11, 0, 0, 0, 1, DMA_WORD, 0, 1); // sc.w: the faults kept the reservation
                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst = 1;
            end

            initial begin
                #20000;
                if (!done) begin
                    $fatal(1, "Timed out");
                end
            end
