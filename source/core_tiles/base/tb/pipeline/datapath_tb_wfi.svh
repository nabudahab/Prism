// The datapath runs ten WFI scenarios with delayed data and driven interrupts. Check
// waiting, wakeup, masking, cancellation, MRET and reset.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk=0;
            logic n_rst=0;
            logic timer_irq=0;
            logic soft_irq=0;
            logic external_irq=0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(.clk(clk),.n_rst(n_rst),.icache(fetch),.dcache(data),
                .timer_irq(timer_irq),.soft_irq(soft_irq),.external_irq(external_irq));
            word_t rom[128];
            word_t registers_seen[32];
            int retired_pc[128];
            int trial=0;
            int cycles=0;
            int age=0;
            int writes=0;
            int retirements=0;
            int reported_returns=0;
            int returns=0;
            int wfi_retirements=0;
            int wait_entries=0;
            int traps=0;
            int irqs=0;
            int wait_cycles=0;
            int drain_holds=0;
            word_t memory_word=0;
            wire active=data.read_enable||data.write_enable;
            assign fetch.hit=n_rst&&fetch.read_enable;
            assign fetch.access_fault=0;
            assign fetch.read_data=rom[fetch.address[8:2]];
            assign data.hit=n_rst&&active&&age>=16;
            assign data.access_fault=0;
            assign data.writeback_failed=0;
            assign data.writeback_failed_line=0;
            assign data.lock_wait=1'b0;
            assign data.snooped=1'b0;
            assign data.snooped_address='0;
            assign data.read_data=memory_word;
            assign data.clean_done=data.clean;
            assign fetch.invalidate_done=fetch.invalidate;
            assign data.flushed=data.halt;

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
            // Branch builder: funct3 op 0=BEQ, 1=BNE, 4=BLT; imm is a byte displacement.
            function automatic word_t branch(input int rs1,
                input int rs2,
                input int imm,
                input int op);
                return {1'(imm>>12),6'(imm>>5),5'(rs2),5'(rs1),3'(op),4'(imm>>1),1'(imm>>11),7'h63};
            endfunction

            // Delay each data access until age 16 and count its completion once. WFI must
            // wait for the older store, then stop younger requests without cache maintenance.
            always @(posedge clk) begin
                if(n_rst) begin
                    cycles++;
                    if (DUT.mret_accept) begin
                        returns++;
                    end
                    if(!active||data.hit) begin
                        age<=0;
                    end
                    else begin
                        age<=age+1;
                    end

                    if(data.hit&&data.write_enable) begin
                        assert(data.address=='h200&&data.write_data=='h55)
                        else begin
                            $fatal(1,"Wrong/younger memory side effect");
                        end

                        writes++;
                        memory_word=data.write_data;
                    end
                    // WFI waits in decode while the older request is in MEM.
                    if(DUT.ifid_r.valid&&DUT.ifid_r.instruction.encoding.raw==32'h10500073&&active&&!data.hit) begin // wfi
                        drain_holds++;
                        assert(!DUT.decode_advance&&!DUT.wfi_in_ex&&!data.halt&&!data.clean)
                        else begin
                            $fatal(1,"WFI cancelled older request or started maintenance");
                        end
                    end
                    if(DUT.wfi_start && DUT.csrFile.state.mie != 0) begin
                        wait_entries++;
                        assert(writes==1&&!DUT.idex_r.valid&&!fetch.read_enable)
                        else begin
                            $fatal(1,"WFI overtook older store or admitted younger work");
                        end
                    end
                    if(DUT.wfi_sleeping && DUT.csrFile.state.mie != 0) begin
                        wait_cycles++;
                        assert(!fetch.read_enable&&!data.halt&&!data.clean&&!fetch.invalidate&&
                            !data.read_enable&&!data.write_enable&&registers_seen[10]==(DUT.pc == 32'h30 ? 0 : 1))
                        else begin
                            $fatal(1,"WFI wait has instruction/maintenance effects trial=%0d",trial);
                        end
                    end
                    if(DUT.irq_accept) begin
                        irqs++;
                        assert(wfi_retirements>0&&DUT.irq_pc==(registers_seen[10]==0?'h30:'h38))
                        else begin
                            $fatal(1,"IRQ did not resume after retired WFI trial=%0d pc=%h",trial,DUT.irq_pc);
                        end
                    end
                    assert(cycles<2000)
                    else begin
                        $fatal(1,"WFI timeout trial=%0d pc=%h sleeping=%b",trial,DUT.pc,DUT.wfi_sleeping);
                    end
                end
            end
            // Observe trap causes and clear source levels at the request boundary; keep
            // trial 9 pending for two IRQ entries to exercise return with a live source.
            always @(negedge clk) begin
                if(n_rst) begin
                    if(DUT.trap_request_valid) begin
                        traps++;
                        if(DUT.trap_request_cause[31]) begin
                            assert(DUT.trap_request_cause==(trial==3?32'h80000003:32'h80000007))
                            else begin
                                $fatal(1,"Wrong WFI IRQ cause trial=%0d",trial);
                            end

                            if(trial!=9||irqs>=2) begin
                                timer_irq=0;
                                soft_irq=0;
                                external_irq=0;
                            end
                        end
                        else begin
                            assert(trial inside {5,6}&&DUT.trap_request_cause==2&&
                                DUT.trap_request_pc==(trial==5?'h28:'h30))
                            else begin
                                $fatal(1,"Unexpected synchronous WFI trap trial=%0d cause=%h pc=%h",trial,DUT.trap_request_cause,DUT.trap_request_pc);
                            end
                        end
                    end
                    #2;
                    if(DUT.retired.valid && !DUT.retired.trap) begin
                        retirements++;
                        if(DUT.retired.instruction==32'h30200073) begin // mret
                            reported_returns++;
                        end
                        if(DUT.retired.rd_write) begin
                            registers_seen[DUT.retired.rd]=DUT.retired.rd_value;
                        end

                        if(DUT.retired.pc<'h100) begin
                            retired_pc[DUT.retired.pc>>2]++;
                            assert(retired_pc[DUT.retired.pc>>2]==1)
                            else begin
                                $fatal(1,"Main instruction retired twice @%h",DUT.retired.pc);
                            end
                        end
                        if(DUT.retired.instruction==32'h10500073 && !DUT.retired.halt) begin // resumable wfi
                            wfi_retirements++;
                            assert(!DUT.retired.halt&&!DUT.retired.rd_write&&DUT.retired.pc_after==DUT.retired.pc+4)
                            else begin
                                $fatal(1,"WFI retirement fields");
                            end
                        end
                    end
                    assert(DUT.csrFile.state.minstret==64'(retirements) && reported_returns == returns)
                    else begin
                        $fatal(1,"WFI retirement count mismatch trial=%0d",trial);
                    end
                end
            end

            task automatic reset_scoreboard;
                n_rst=0;
                timer_irq=0;
                soft_irq=0;
                external_irq=0;
                cycles=0;
                age=0;
                writes=0;
                retirements=0;
                reported_returns=0;
                returns=0;
                wfi_retirements=0;
                wait_entries=0;
                traps=0;
                irqs=0;
                wait_cycles=0;
                drain_holds=0;
                registers_seen='{default:0};
                retired_pc='{default:0};
                memory_word=0;
                repeat(3) begin
                    @(negedge clk);
                end
                #1;
                n_rst=1;
            endtask
            initial begin
                // Trial key (the program normally executes two WFI instructions):
                // 0: enabled timer wakes each quiet wait and traps before the next instruction.
                // 1: timer is locally masked; software wakes without a trap while global MIE=0.
                // 2: timer already pending at WFI with global MIE=0; completion skips sleeping.
                // 3: an older CSR clears timer enable; software subsequently wakes and traps.
                // 4: an older redirect cancels the first WFI.
                // 5: an older illegal instruction traps before the first WFI; the handler skips it.
                // 6: a younger illegal instruction is discarded during WFI and traps after wake.
                // 7: reset releases a sleeping WFI; rerun the program with a reset scoreboard.
                // 8: an enabled timer already pending at WFI causes immediate wake and entry.
                // 9: timer held through the first return causes an extra entry before progress.
                for(trial=0;trial<10;trial++) begin
                    n_rst=0;
                    rom='{default:32'h13}; // addi x0,x0,0
                    rom[0]=addi(1,0,'h100);
                    rom[1]=csr('h305,0,1,1); // csrrw x0,mtvec,x1
                    // mie=0x888 enables software/timer/external bits 3/7/11.
                    rom[2]=32'h00001137; // lui x2,0x1
                    rom[3]=addi(2,2,-'h778); // mie = 0x888
                    if(trial==1) begin
                        rom[3]=addi(2,0,8); // timer masked, software enabled
                    end

                    rom[4]=csr('h304,0,2,1); // csrrw x0,mie,x2
                    rom[5]=csr('h300,0,trial inside {1,2,6}?0:8,6); // csrrsi x0,mstatus,8 (0 in trials 1, 2, 6)
                    rom[6]=addi(5,0,'h200);
                    rom[7]=addi(6,0,'h55);
                    rom[8]=addi(7,0,128);
                    // Trials 3-5: sw x6,0(x5), an older store before the CSR/branch/fault; else addi x0,x0,0.
                    rom[9]=(trial inside {3,4,5})?32'h0062a023:32'h13;
                    // Trial 3: csrrc x0,mie,x7. Trial 4 redirects past WFI. Trial 5: illegal zero word.
                    // Trial 4 uses beq x0,x0,+8 unless always-taken predicts it.
                    // Other trials use sw x6,0(x5) immediately before WFI.
                    rom[10]=trial==3?csr('h304,0,7,3):trial==4?branch(0,0,8,0):trial==5?0:32'h0062a023;
                    if (trial == 4 && PREDICTOR == "always_taken") begin
                        rom[10] = 32'h03000067; // jalr x0,48(x0) speculates through the first WFI
                    end
                    rom[11]=32'h10500073; // wfi
                    rom[12]=trial==6?0:addi(10,10,1); // trial 6: illegal zero instruction
                    rom[13]=32'h10500073; // wfi
                    rom[14]=addi(11,11,1);
                    rom[15]=32'h30405073; // csrwi mie,0
                    rom[16]=32'h10500073; // wfi
                    // Handler reads mcause/mepc and counts entries. BLT on the signed mcause
                    // separates interrupts (bit 31 set) from faults; faults advance mepc by 8.
                    rom['h100>>2]=csr('h342,12,0,2); // csrrs x12,mcause,x0
                    rom['h104>>2]=csr('h341,13,0,2); // csrrs x13,mepc,x0
                    rom['h108>>2]=addi(14,14,1);
                    rom['h10c>>2]=branch(12,0,12,4); // blt x12,x0,+12
                    rom['h110>>2]=addi(13,13,8);
                    rom['h114>>2]=csr('h341,0,13,1); // csrrw x0,mepc,x13
                    rom['h118>>2]=32'h30200073; // mret
                    reset_scoreboard();
                    if(trial inside {2,3,8}) begin
                        wait(DUT.wfi_in_ex);
                        @(negedge clk);
                        timer_irq=1;
                    end
                    if(trial==7) begin
                        wait(DUT.wfi_sleeping);
                        repeat(6) begin
                            @(negedge clk);
                        end

                        n_rst=0;
                        #1;
                        assert(!DUT.wfi_sleeping&&!data.halt)
                        else begin
                            $fatal(1,"Reset did not release WFI");
                        end

                        reset_scoreboard();
                    end
                    if(trial==2) begin
                        wait(wfi_retirements==1);
                        @(negedge clk);
                        timer_irq=0;
                    end
                    // Each sleeping WFI gets a source after a quiet interval. Masked
                    // sources must not wake; globally disabled sources wake without traps.
                    while(!data.halt) begin
                        @(negedge clk);
                        #3;
                        if(DUT.wfi_sleeping && DUT.csrFile.state.mie != 0) begin
                            int entries_before;
                            logic [63:0] start_cycles;
                            entries_before=wait_entries;
                            start_cycles=DUT.csrFile.state.mcycle;
                            if(trial==1) begin
                                timer_irq=1;
                            end

                            repeat(12) begin
                                @(negedge clk);
                                #3;
                                assert(DUT.wfi_sleeping&&wait_entries==entries_before&&!data.halt)
                                else begin
                                    $fatal(1,"Disabled source woke WFI trial=%0d",trial);
                                end
                            end
                            assert(DUT.csrFile.state.mcycle>start_cycles)
                            else begin
                                $fatal(1,"WFI stopped core clock/counters");
                            end

                            if(trial inside {1,3}) begin
                                soft_irq=1;
                            end
                            else begin
                                timer_irq=1;
                            end

                            wait(!DUT.wfi_sleeping);
                            if(trial inside {1,2,6}) begin
                                @(negedge clk);
                                timer_irq=0;
                                soft_irq=0;
                            end
                        end
                    end
                    @(negedge clk);
                    #3;
                    assert(writes==1&&registers_seen[11]==1&&registers_seen[10]==(trial==6?0:1)&&
                        wfi_retirements==((trial inside {4,5,6})?1:2)&&((trial inside {3,4,5})||drain_holds>0)&&
                        irqs==((trial inside {1,2,6})?0:((trial inside {4,5})?1:(trial==9?3:2)))&&
                        traps==irqs+((trial inside {5,6})?1:0))
                    else begin
                        $fatal(1,"WFI result trial=%0d wfi=%0d IRQ=%0d traps=%0d holds=%0d x10=%0d x11=%0d",trial,wfi_retirements,irqs,traps,drain_holds,registers_seen[10],registers_seen[11]);
                    end

                    $display("CASE: WFI native trial %0d waits=%0d retired=%0d IRQ=%0d",trial,wait_entries,wfi_retirements,irqs);
                end
                done = 1'b1;
            end
            initial begin
                #200000;
                if (!done) begin
                    $fatal(1,"WFI native global timeout");
                end
            end
