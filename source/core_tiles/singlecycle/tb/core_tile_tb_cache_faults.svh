// Inject tile fabric beat errors with register storage initialized under reset. Check
// traps, lost-line records and error interrupts. With a data cache, the refill and
// eviction checks need two ways of 16-byte lines and print SKIP for other geometries.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 0;
        `ifdef PRISM_HAS_DCACHE
            localparam int LINE_BYTES = 1 << (dcache_uarch_pkg::DBLK_W + dcache_uarch_pkg::DBYT_W);
            localparam int SET_STRIDE = dcache_uarch_pkg::NUM_SETS * LINE_BYTES;
            localparam bit LINE_GEOMETRY = LINE_BYTES == 16 && dcache_uarch_pkg::DWAYS == 2; // the fixture's beat and eviction addresses
        `else
            localparam int SET_STRIDE = 0;
        `endif
            logic clk=0;
            logic n_rst=0;
            logic halted;
            logic flushed;

            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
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
            core_tile DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            logic [31:0] code[0:63];
            logic fail_write=0;
            logic fail_all_writes=0; // every write beat fails, at any address
            logic enabled=0;
            logic [31:0] fail_address;
            assign bus.instruction_wait=0;
            assign bus.instruction_error=0;
            assign bus.instruction_data={code[bus.instruction_address[7:2]+1],code[bus.instruction_address[7:2]]};
            assign bus.data_wait=0;
            assign bus.data_error=enabled && (fail_all_writes ? bus.data_write :
                bus.data_address==fail_address && (fail_write ? bus.data_write : bus.data_read));
            assign bus.data_read_data=0;
            int retirements=0;
            int completed_stores=0;

            always @(posedge clk) begin
                if (n_rst && core_tile_tb.directed.cache_faults.DUT.data.write_enable && core_tile_tb.directed.cache_faults.DUT.data.hit) begin
                    completed_stores++;
                end
            end

            always @(negedge clk) begin
                #1;
                if(n_rst && report.retired[0].valid && !report.retired[0].trap) begin
                    retirements++;
                end
            end

            task automatic check_fault(input logic [31:0] op,
                    input logic [31:0] cause,
                    input logic [31:0] backend_address,
                    input bit store_beat=0
                );
                @(negedge clk);
                n_rst=0;
                // Seed writable registers while reset holds the core.
                for (int index = 1; index < core_uarch_pkg::REGISTER_COUNT; index++) begin
                    core_tile_tb.directed.cache_faults.DUT.core.registerFile.single_write_bank.copy[0].words.storage[index] = '0;
                end
                enabled=1;
                fail_all_writes=0;
                fail_write=store_beat;
                fail_address=backend_address;
                retirements=0;
                completed_stores=0;
                for(int i=0;i<64;i++) begin
                    code[i]=32'h0000006f; // jal x0,0
                end
                code[0]=32'h800000b7; // lui x1,0x80000
                code[1]=32'h08000113; // addi x2,x0,128
                code[2]=32'h30511073; // csrw mtvec,x2
                code[3]=op;
                code[4]=32'h00130313; // addi x6,x6,1: only a completed store reaches this
                code[5]=32'h30405073; // csrwi mie,0
                code[6]=32'h10500073; // wfi
                code[32]=32'h30405073; // csrwi mie,0
                code[33]=32'h10500073; // wfi

                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst=1;
                wait(flushed);
                @(negedge clk);
                #2;
                if (completed_stores == 0) begin
                    assert (core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause == cause &&
                        core_tile_tb.directed.cache_faults.DUT.core.csr.state.mepc == 12 && core_tile_tb.directed.cache_faults.DUT.core.csr.state.mtval == 32'h80000000 &&
                        core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[5] == 0 && core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[6] == 0 &&
                        retirements == 5)
                    else begin
                        $fatal(1, "Imprecise memory failure: cause=%h mepc=%h mtval=%h retired=%0d",
                            core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause, core_tile_tb.directed.cache_faults.DUT.core.csr.state.mepc,
                            core_tile_tb.directed.cache_faults.DUT.core.csr.state.mtval, retirements);
                    end
                    $display("FAULT policy: precise cause %0d", cause);
                end
                else begin
                    // 0x0000a023: sw x0,0(x1); its queued completion precedes the error report.
                    assert (op == 32'h0000a023 && completed_stores == 1 &&
                        core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause == 0 && core_tile_tb.directed.cache_faults.DUT.core.csr.state.mwberr == 32'h80000001 &&
                        core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[5] == 0 && core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[6] == 1 &&
                        retirements == 7)
                    else begin
                        $fatal(1, "Queued store failure: cause=%h mwberr=%h x6=%0d retired=%0d stores=%0d",
                            core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause, core_tile_tb.directed.cache_faults.DUT.core.csr.state.mwberr,
                            core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[6], retirements, completed_stores);
                    end
                    $display("STORE policy: queued completion and deferred lost line");
                end
                enabled=0;
            endtask

            // Persistent write errors must still allow terminal cleanup. IRQ
            // variants enable mie bit 16 and MIE; the handler reads and clears MWBERR.
            // EVICT: a third same-set line displaces a dirty victim.
            // EVICT_IRQ: victim loss interrupts after the current access retires.
            // FENCE_I: instruction synchronization loses a dirty line.
            // FENCE_I_IRQ: the loss interrupts after FENCE.I retires.
            // OVERFLOW: two lost lines set the overflow bit in MWBERR.
            // WFI_FLUSH: terminal cleanup loses the dirty line and completes.
            typedef enum {EVICT, EVICT_IRQ, FENCE_I, FENCE_I_IRQ, OVERFLOW, WFI_FLUSH} lost_line_t;

            task automatic check_lost_line(input lost_line_t scenario,
                    input logic [31:0] backend_address,
                    input int expected_retirements
                );
                int i;
                bit irq;
                logic [31:0] expected_record;
                irq=scenario==EVICT_IRQ || scenario==FENCE_I_IRQ;
                // MWBERR: LINE 0x80000000 with VALID, plus OVERFLOW when two lines are lost.
                expected_record=scenario==OVERFLOW ? 32'h80000003 : 32'h80000001;
                @(negedge clk);
                n_rst=0;
                // Seed writable registers while reset holds the core.
                for (int index = 1; index < core_uarch_pkg::REGISTER_COUNT; index++) begin
                    core_tile_tb.directed.cache_faults.DUT.core.registerFile.single_write_bank.copy[0].words.storage[index] = '0;
                end
                enabled=1;
                fail_all_writes=scenario==OVERFLOW || scenario==WFI_FLUSH;
                fail_write=1;
                fail_address=backend_address;
                retirements=0;
                completed_stores=0;
                for(int j=0;j<64;j++) begin
                    code[j]=32'h0000006f; // jal x0,0
                end
                code[0]=32'h800000b7; // lui x1,0x80000
                code[1]=32'h08000113; // addi x2,x0,128
                code[2]=32'h30511073; // csrw mtvec,x2
                code[3]=32'h02a00193; // addi x3,x0,42
                i=4;
                if(irq) begin
                    code[i++]=32'h00010237; // lui x4,0x10: mie bit 16
                    code[i++]=32'h30421073; // csrw mie,x4
                    code[i++]=32'h30046073; // csrsi mstatus,8: MIE
                end

                case(scenario)
                    EVICT, EVICT_IRQ: begin
                        // Capacity-stride addresses fill both ways of set zero;
                        // the third line evicts the line at 0x80000000.
                        code[i++]=32'h0030a023; // sw x3,0(x1)
                        code[i++]=32'h0030a023 | (32'(SET_STRIDE & 12'hfe0) << 20); // sw x3,SET_STRIDE(x1)
                        code[i++]=32'h0000a283 | (32'(2 * SET_STRIDE) << 20); // lw x5,2*SET_STRIDE(x1): victim write-back fails
                        code[i++]=32'h00130313; // addi x6,x6,1
                    end

                    FENCE_I, FENCE_I_IRQ: begin
                        code[i++]=32'h0030a023; // sw x3,0(x1)
                        code[i++]=32'h0000100f; // fence.i: flush write-back fails
                        code[i++]=32'h00130313; // addi x6,x6,1
                    end

                    OVERFLOW: begin
                        code[i++]=32'h0030a023; // sw x3,0(x1): set 0, scanned first
                        code[i++]=32'h0030a823; // sw x3,16(x1): set 1
                        code[i++]=32'h0000100f; // fence.i: both write-backs fail
                        code[i++]=32'h00130313; // addi x6,x6,1
                    end

                    default: begin
                        code[i++]=32'h0030a023; // sw x3,0(x1): simulation cleanup fails
                    end
                endcase
                code[i]=32'h30405073; // csrwi mie,0
                code[i+1]=32'h10500073; // wfi
                code[32]=32'h7c0023f3; // handler: csrr x7,mwberr
                code[33]=32'h7c01f073; // csrci mwberr,3
                code[34]=32'h30200073; // mret

                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst=1;
                wait(flushed);
                @(negedge clk);
                #2;
                if(irq) begin
                    // The interrupt arrives after the access or FENCE.I retires, so
                    // mepc names the following addi.
                    // 0x80000010: interrupt 16 (IRQ_WRITEBACK_ERROR)
                    if(core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause!=32'h80000010 || core_tile_tb.directed.cache_faults.DUT.core.csr.state.mepc!=4*(i-1) ||
                        core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[7]!=expected_record ||
                        core_tile_tb.directed.cache_faults.DUT.core.csr.state.mwberr[1:0]!=0) begin
                        $fatal(1,"Write-back error interrupt: mcause=%h mepc=%h record=%h",
                            core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause,core_tile_tb.directed.cache_faults.DUT.core.csr.state.mepc,core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[7]);
                    end
                end
                else if(core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause!=0 || core_tile_tb.directed.cache_faults.DUT.core.csr.state.mwberr!=expected_record) begin
                    $fatal(1,"Write-back error record: mcause=%h mwberr=%h",
                        core_tile_tb.directed.cache_faults.DUT.core.csr.state.mcause,core_tile_tb.directed.cache_faults.DUT.core.csr.state.mwberr);
                end

                if(core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[6]!=(scenario==WFI_FLUSH ? 0 : 1) ||
                    retirements!=expected_retirements) begin
                    $fatal(1,"Lost line stopped the program: x6=%0d retirements=%0d",
                        core_tile_tb.directed.cache_faults.DUT.core.registerFile.regs[6],retirements);
                end
            endtask

            initial begin
        `ifdef PRISM_HAS_DCACHE
                assert (!LINE_GEOMETRY ||
                    SET_STRIDE >= 64 && 2 * SET_STRIDE < 2048 && 3 * SET_STRIDE <= `PRISM_RAM_BYTES &&
                    memory_map_pkg::RAM_BASE == 32'h80000000)
                else begin
                    $fatal(1, "Singlecycle fault fixture needs 4..32 sets and signed 12-bit eviction offsets");
                end
                assert ((SET_STRIDE / LINE_BYTES) % dcache_uarch_pkg::NUM_SETS == 0 &&
                    SET_STRIDE != 2 * SET_STRIDE)
                else begin
                    $fatal(1, "Eviction lines must share a set with distinct tags");
                end
        `endif
                // lw x5,0(x1): fail the first read beat (or cacheless load beat).
                check_fault(32'h0000a283,5,32'h80000000);
        `ifdef PRISM_HAS_DCACHE
                if (!LINE_GEOMETRY) begin
                    $display("SKIP: cache_faults refill and eviction checks: need two ways of 16-byte lines, not %0d of %0d bytes",
                        dcache_uarch_pkg::DWAYS, LINE_BYTES);
                end
                else begin
                    // Fail the upper refill beat; the half-filled line must stay invalid.
                    check_fault(32'h0000a283,5,32'h80000008); // lw x5,0(x1)
                    // sw x0,0(x1): write-allocate fails on either refill beat.
                    check_fault(32'h0000a023,7,32'h80000000);
                    check_fault(32'h0000a023,7,32'h80000008);
                    // A failed eviction drops its victim on either beat; the load completes.
                    check_lost_line(EVICT,32'h80000000,10);
                    check_lost_line(EVICT,32'h80000008,10);
                    check_lost_line(EVICT_IRQ,32'h80000000,16);
                    check_lost_line(FENCE_I,32'h80000000,9);
                    check_lost_line(FENCE_I_IRQ,32'h80000008,15);
                    check_lost_line(OVERFLOW,0,10);
                    check_lost_line(WFI_FLUSH,0,7);
                end
        `else
                // sw x0,0(x1): fail the cacheless store beat itself.
                check_fault(32'h0000a023,7,32'h80000000,1);
        `endif
                $display("CASE precise or queued data-backend faults and lost write-back lines");
                done = 1'b1;
            end

            initial begin
                #100000;
                if (!done) begin
                    $fatal(1,"Timed out pc=%h",core_tile_tb.directed.cache_faults.DUT.core.pc);
                end
            end
