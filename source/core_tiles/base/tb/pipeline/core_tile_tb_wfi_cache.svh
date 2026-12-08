// Two tiles execute WFI after a store, with I/D waits of 5/11 or 11/3 cycles. With a
// line-allocating data cache, check dirty-line preservation during a wait and writeback on
// terminal cleanup; with the uncached transport, check that the store reaches RAM before the
// wait and that waiting and cleanup issue no data beats. A selected instruction cache keeps
// its resident lines during the wait.
// Run: make sim source/core_tiles/base/core.toml BENCH=core_tile_tb CASE=directed

            bit done = 1'b0;
            localparam int INSTRUCTION_WAIT = case_index == 0 ? 5 : 11;
            localparam int DATA_WAIT = case_index == 0 ? 11 : 3;
            logic clk=0;
            logic n_rst=0;
            logic timer_irq=0;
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
            core_tile #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.timer_irq(timer_irq),.soft_irq(1'b0),.external_irq(1'b0));
            word_t rom[128];
            word_t ram[64];
            word_t registers_seen[32];
            int instruction_age=0;
            int data_age=0;
            int writes=0;
            int retirements=0;
            int reported_returns=0;
            int wfi_retirements=0;
            int returns=0;
            int irqs=0;
            int cycles=0;
`ifdef PRISM_HAS_ICACHE
            localparam int ICACHE_LINES = icache_uarch_pkg::IWAYS << icache_uarch_pkg::IIDX_W; // way-major line numbers
            logic [ICACHE_LINES-1:0] cache_valid_before;
`endif
            logic [63:0] count_before;
            logic store_in_cache; // The store before WFI has reached its destination and the data side is idle.
`ifdef PRISM_HAS_DCACHE
            localparam bit ALLOCATING_DATA = 1;
            // The cycle limits cover a terminal scan of eight sets; the scan spends one
            // more edge on each further set.
            localparam int EXTRA_SCAN_EDGES = dcache_uarch_pkg::NUM_SETS > 8 ? dcache_uarch_pkg::NUM_SETS - 8 : 0;
            localparam int LINE_BEATS = dcache_uarch_pkg::DLINE_BYTES / 8; // 64-bit beats in a data-cache line
            assign store_in_cache = dcache_uarch_pkg::frame_modified(DUT.data_cache.cache[0].frames[0]) &&
                DUT.data_cache.state == dcache_uarch_pkg::DCACHE_IDLE;
`else
            localparam bit ALLOCATING_DATA = 0;
            localparam int EXTRA_SCAN_EDGES = 0;
            localparam int LINE_BEATS = 1;
            assign store_in_cache = ram[0] == 'h55;
`endif
            localparam int STORE_WRITES = ALLOCATING_DATA ? 0 : 1; // data beats written before terminal cleanup
            assign bus.instruction_wait=!n_rst||instruction_age<INSTRUCTION_WAIT;
            assign bus.instruction_error=0;
            assign bus.instruction_data={rom[(bus.instruction_address+4)>>2],rom[bus.instruction_address>>2]};
            assign bus.data_wait=!n_rst||data_age<DATA_WAIT;
            assign bus.data_error=0;
            assign bus.data_read_data={ram[bus.data_address[7:2]+1],ram[bus.data_address[7:2]]};
            function automatic word_t addi(input int rd,
                input int rs,
                input int imm);
                return {12'(imm),5'(rs),3'b000,5'(rd),7'h13};
            endfunction
            // CSR builder: op 1=CSRRW, 2=CSRRS, 3=CSRRC; 5/6/7 use immediate zimm.
            // Addresses used here: 0x300 mstatus, 0x304 mie, 0x305 mtvec,
            // 0x341 mepc, 0x342 mcause, 0x344 mip.
            function automatic word_t csr(input int address,
                input int rd,
                input int rs,
                input int op);
                return {12'(address),5'(rs),3'(op),5'(rd),7'h73};
            endfunction
            // Delay I/D beats independently and update backing RAM only on accepted writes.
            // Before terminal WFI, only the uncached transport's own store beat may write RAM;
            // a dirty writeback there would violate WFI's cache preservation.
            always @(posedge clk) begin
                if(n_rst) begin
                    cycles++;
                    if (DUT.core.mret_accept) begin
                        returns++;
                    end
                    if(!bus.instruction_read||!bus.instruction_wait) begin
                        instruction_age<=0;
                    end
                    else begin
                        instruction_age<=instruction_age+1;
                    end

                    if(!(bus.data_read||bus.data_write)||!bus.data_wait) begin
                        data_age<=0;
                    end
                    else begin
                        data_age<=data_age+1;
                    end

                    if(bus.data_write&&!bus.data_wait) begin
                        assert(halted||writes<STORE_WRITES)
                        else begin
                            $fatal(1,"WFI unexpectedly wrote dirty cache to RAM");
                        end

                        writes++;
                        for(int lane=0;lane<8;lane++) begin
                            if(bus.data_mask[lane]) begin
                                ram[(bus.data_address[7:0]+lane)>>2][8*(lane%4)+:8]<=bus.data_write_data[8*lane+:8];
                            end
                        end
                    end
                    if(DUT.core.wfi_sleeping && DUT.core.csrFile.state.mie != 0) begin
                        assert(!halted&&!flushed&&!DUT.data.clean&&!DUT.fetch.invalidate&&
                            !DUT.fetch.read_enable&&ram[0]==(ALLOCATING_DATA?0:'h55))
                        else begin
                            $fatal(1,"WFI changed cache/SoC halt/RAM contract");
                        end

                        if(store_in_cache) begin
                            assert(!bus.data_read&&!bus.data_write)
                            else begin
                                $fatal(1,"WFI started data traffic after the store reached the cache");
                            end
                        end
                    end
                    if(DUT.core.irq_accept) begin
                        assert(DUT.core.irq_pc=='h28&&DUT.core.irq_cause==32'h80000007&&wfi_retirements==1)
                        else begin
                            $fatal(1,"Real-cache WFI resume/retirement mismatch");
                        end

                        irqs++;
                    end
                    assert(cycles<3000+EXTRA_SCAN_EDGES)
                    else begin
                        $fatal(1,"Real-cache WFI timeout");
                    end
                end
            end
            always @(negedge clk) begin
                if(n_rst) begin
                    if(DUT.core.trap_request_valid) begin
                        assert(DUT.core.trap_request_cause==32'h80000007)
                        else begin
                            $fatal(1,"Unexpected WFI exception");
                        end

                        timer_irq=0;
                    end
                    #2;
                    if(report.retired[0].valid && !report.retired[0].trap) begin
                        retirements++;
                        if(report.retired[0].instruction==32'h30200073) begin // mret
                            reported_returns++;
                        end
                        if(report.retired[0].rd_write) begin
                            registers_seen[report.retired[0].rd]=report.retired[0].rd_value;
                        end

                        if(report.retired[0].instruction==32'h10500073 && !report.retired[0].halt) begin // resumable wfi
                            wfi_retirements++;
                            assert(!report.retired[0].halt&&report.retired[0].pc_after=='h28)
                            else begin
                                $fatal(1,"WFI passive retirement fields");
                            end
                        end
                    end
                    assert(DUT.core.csrFile.state.minstret==64'(retirements) && reported_returns == returns)
                    else begin
                        $fatal(1,"Real-cache WFI retirement counter");
                    end
                end
            end
            initial begin
                rom='{default:32'h13}; // addi x0,x0,0
                ram='{default:0};
                registers_seen='{default:0};
                rom[0]=addi(1,0,'h100);
                rom[1]=csr('h305,0,1,1); // csrrw x0,mtvec,x1
                rom[2]=addi(2,0,128);
                rom[3]=csr('h304,0,2,1); // csrrw x0,mie,x2
                rom[4]=csr('h300,0,8,6); // csrrsi x0,mstatus,8
                rom[5]=32'h800002b7; // lui x5,0x80000
                rom[6]=addi(6,0,'h55);
                rom[7]=addi(7,0,7);
                rom[8]=32'h0062a023; // sw x6,0(x5)
                rom[9]=32'h10500073; // wfi
                rom[10]=32'h0002a503; // lw x10,0(x5): first instruction after wake reads the stored value
                rom[11]=addi(11,11,1);
                rom[12]=32'h30405073; // csrwi mie,0
                rom[13]=32'h10500073; // wfi
                rom['h100>>2]=csr('h341,13,0,2); // csrrs x13,mepc,x0
                rom['h104>>2]=addi(12,12,1);
                rom['h108>>2]=32'h30200073; // mret
                repeat(3) begin
                    @(negedge clk);
                end
                #1;
                n_rst=1;
                // Snapshot resident I-cache validity after drain, then hold sleep for 20 cycles.
                // The stored data and retirement count must stay intact until timer wake.
                wait(DUT.core.wfi_sleeping&&store_in_cache);
                repeat(3) begin
                    @(negedge clk);
                end

`ifdef PRISM_HAS_ICACHE
                for(int line=0;line<ICACHE_LINES;line++) begin
                    cache_valid_before[line]=DUT.instruction_cache.line_valid[line >> icache_uarch_pkg::IIDX_W][line % (1 << icache_uarch_pkg::IIDX_W)];
                end
`endif

                count_before=DUT.core.csrFile.state.minstret;
                repeat(20) begin
                    @(negedge clk);
                    #3;
                    assert(DUT.core.wfi_sleeping&&store_in_cache&&writes==STORE_WRITES&&
                        DUT.core.csrFile.state.minstret==count_before)
                    else begin
                        $fatal(1,"Stored data or retirement changed during WFI");
                    end

`ifdef PRISM_HAS_ICACHE
                    for(int line=0;line<ICACHE_LINES;line++) begin
                        if(cache_valid_before[line]) begin
                            assert(DUT.instruction_cache.line_valid[line >> icache_uarch_pkg::IIDX_W][line % (1 << icache_uarch_pkg::IIDX_W)])
                            else begin
                                $fatal(1,"WFI invalidated I-cache");
                            end
                        end
                    end
`endif
                end
                timer_irq=1;
                wait(halted);
                wait(flushed);
                @(negedge clk);
                #3;
                // A cached run writes each beat of the dirty line during terminal cleanup.
                assert(ram[0]=='h55&&writes==LINE_BEATS&&registers_seen[10]=='h55&&registers_seen[11]==1&&
                    registers_seen[12]==1&&registers_seen[13]=='h28&&wfi_retirements==1&&returns==1&&irqs==1)
                else begin
                    $fatal(1,"Real-cache WFI result/completion regression");
                end

                $display("CASE: WFI preserves stored data and RAM, wakes with exact MRET resume, retires once; terminal WFI cleans up at end I=%0d D=%0d",INSTRUCTION_WAIT,DATA_WAIT);
                done = 1'b1;
            end
            initial begin
                #(100000+10*longint'(EXTRA_SCAN_EDGES)); // 10 ns per edge
                if (!done) begin
                    $fatal(1,"Real-cache WFI global timeout");
                end
            end
