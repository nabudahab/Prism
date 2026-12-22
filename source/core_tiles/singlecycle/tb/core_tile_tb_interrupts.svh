// Drive IRQs against delayed tile fetch and data beats. Check precise traps, WFI and MRET
// with register storage initialized under reset.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 0;
            logic clk=0;
            logic n_rst=0;
            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            logic soft_irq=0;
            logic timer_irq=0;
            logic external_irq=0;
            logic halted;
            logic flushed;
            cache_fabric_if bus();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = 1'b0;
            assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
            assign coherent.snoop_address = '0;
            datapath_report_if report();
            core_tile #(.HART_ID(7)) DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.soft_irq(soft_irq),.timer_irq(timer_irq),.external_irq(external_irq));
            logic [31:0] code[0:255];
            logic [63:0] data[0:31];
            logic ibusy=0; // model owns a captured instruction request until response
            logic dbusy=0; // model owns a captured data request until response
            logic dread;
            logic dwrite;
            logic [31:0] ia; // captured fetch beat address
            logic [31:0] da; // captured data beat address
            logic [63:0] dw; // captured store payload, checked throughout backpressure
            logic [7:0] dm; // captured store byte mask
            int icount=0; // remaining instruction-response delay
            int dcount=0; // remaining data-response delay
            int stores=0;
            int reads=0;
            int retirements=0;
            int report_count=0;
            int traps=0;
            bit inject_error=0;
            // Captured fetches complete three edges later; data completes eight
            // edges later. The agents check held fields throughout each wait.
            assign bus.instruction_wait=!(ibusy && icount==0);
            assign bus.instruction_error=0;
            assign bus.instruction_data={code[ia[9:2]+1],code[ia[9:2]]};
            assign bus.data_wait=!(dbusy && dcount==0);
            assign bus.data_error=inject_error;
            assign bus.data_read_data=data[da[7:3]];
            always @(posedge clk) begin
                if(!n_rst) begin
                    ibusy<=0;
                    dbusy<=0;
                    icount<=0;
                    dcount<=0;
                    stores<=0;
                    reads<=0;
                end
                else begin
                    if(!ibusy && bus.instruction_read) begin
                        ibusy<=1;
                        ia<=bus.instruction_address;
                        icount<=2;
                    end
                    else begin
                        if(ibusy) begin
                            if(!bus.instruction_read || ia!=bus.instruction_address) begin
                                $fatal(1,"Fetch withdrawn under stall");
                            end
                            if(icount!=0) begin
                                icount<=icount-1;
                            end
                            else begin
                                ibusy<=0;
                            end
                        end
                    end
                    if(!dbusy && (bus.data_read || bus.data_write)) begin
                        dbusy<=1;
                        da<=bus.data_address;
                        dw<=bus.data_write_data;
                        dm<=bus.data_mask;
                        dread<=bus.data_read;
                        dwrite<=bus.data_write;
                        dcount<=7;
                    end
                    else begin
                        if(dbusy) begin
                            if({dread,dwrite,da,dw,dm} !== {bus.data_read,bus.data_write,bus.data_address,bus.data_write_data,bus.data_mask}) begin
                                $fatal(1,"Data request changed under stall");
                            end
                            if(dcount!=0) begin
                                dcount<=dcount-1;
                            end
                            else begin
                                dbusy<=0;
                                if(!inject_error) begin
                                    if(dread) begin
                                        reads<=reads+1;
                                    end
                                    if(dwrite) begin
                                        stores<=stores+1;
                                        for(int i=0;i<8;i++) begin
                                            if(dm[i]) begin
                                                data[da[7:3]][i*8+:8]<=dw[i*8+:8];
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            always @(negedge clk) begin
                #1;
                if (n_rst && report.retired[0].valid) begin
                    if (report.retired[0].order != 64'(report_count)) begin
                        $fatal(1, "Repeated or missing report");
                    end
                    report_count++;
                    if (!report.retired[0].trap) begin
                        retirements++;
                    end
                end
            end
            function automatic logic[31:0] addi(input int rd,
                input int rs,
                input int imm);
                return {12'(imm),5'(rs),3'b0,5'(rd),7'h13};
            endfunction
            // csr funct 1/2/6 encodes CSRRW/CSRRS/CSRRSI; addresses below use
            // mstatus=0x300, mie=0x304, mtvec=0x305, mepc=0x341, mcause=0x342, mtval=0x343.
            function automatic logic[31:0] csr(input int rd,
                input int addr,
                input int rs,
                input int funct=1);
                return {12'(addr),5'(rs),3'(funct),5'(rd),7'h73};
            endfunction
            function automatic logic[31:0] beq(input int rs1,
                input int rs2,
                input int offset);
                logic [12:0] imm;
                imm=13'(offset);
                return {imm[12],imm[10:5],5'(rs2),5'(rs1),3'b0,imm[4:1],imm[11],7'h63};
            endfunction
            task automatic initialize;
                @(negedge clk);
                n_rst=0;
                // Seed writable registers while reset holds the core.
                for (int index = 1; index < core_uarch_pkg::REGISTER_COUNT; index++) begin
                    core_tile_tb.directed.interrupts.DUT.core.registerFile.single_write_bank.copy[0].words.storage[index] = '0;
                end
                soft_irq=0;
                timer_irq=0;
                external_irq=0;
                inject_error=0;
                retirements=0;
                report_count = 0;
                for(int i=0;i<256;i++) begin
                    code[i]=32'h00000013; // addi x0,x0,0
                end

                for(int i=0;i<32;i++) begin
                    data[i]=0;
                end

                code[8]=32'h30405073; // csrwi mie,0
                code[9]=32'h10500073; // wfi

                // Common handler at 0x80 snapshots precise state and returns.
                code[32]=csr(10,'h341,0,2); // csrr x10,mepc
                code[33]=csr(11,'h342,0,2); // csrr x11,mcause
                code[34]=csr(12,'h343,0,2); // csrr x12,mtval
                code[35]=csr(13,'h300,0,2); // csrr x13,mstatus
                code[36]=32'h30200073 /* mret */;
                // Prologue: direct mtvec at 0x80, mie.MSIE, then mstatus.MIE. x1 is the
                // data address used by the memory cases (data[] index 0).
                code[0]=32'h400000b7 /* lui x1,0x40000 */;
                code[1]=addi(2,0,'h80);
                code[2]=csr(0,'h305,2); // csrw mtvec,x2
                code[3]=addi(3,0,8);
                code[4]=csr(0,'h304,3); // csrw mie,x3
                code[5]=csr(0,'h300,8,6); // csrsi mstatus,8
                repeat(3) begin
                    @(negedge clk);
                end
            endtask
            task automatic run;
                @(negedge clk);
                n_rst=1;
            endtask
            task automatic finish_case(input string name);
                wait(flushed);
                @(negedge clk);
                #2;
                if(!flushed || core_tile_tb.directed.interrupts.DUT.core.csr.state.minstret!=64'(retirements)) begin
                    $fatal(1,"Retirement counter mismatch %0d/%0d",core_tile_tb.directed.interrupts.DUT.core.csr.state.minstret,retirements);
                end
                $display("CASE %s",name);
            endtask
            initial begin
                // IRQ arriving during a load: load commits exactly once, no younger op
                // executes before handler entry. MRET restores the interrupted boundary.
                initialize();
                code[6]=32'h0000a283 /* lw x5,0(x1) */;
                code[7]=addi(6,6,1);
                code[8]=csr(15,'h300,0,2); // csrr x15,mstatus after MRET
                code[9]=32'h30405073; // csrwi mie,0
                code[10]=32'h10500073; // wfi
                data[0]=64'hdeadbeef;
                run();
                wait(dbusy);
                @(negedge clk);
                soft_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000003 /* machine software IRQ */);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=28 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[5]!=32'hdeadbeef || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=0 || reads!=1) begin
                    $fatal(1,"Imprecise load IRQ");
                end
                @(negedge clk);
                soft_irq=0;
                finish_case("load stall IRQ and MRET");
                if(core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[10]!=28 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[11]!=32'h80000003 /* machine software IRQ */ || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[12]!=0 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[13]!=32'h1880 /* MPP=M, MPIE=1, MIE=0 */ || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=1 ||
                    core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[15]!=32'h1888 /* MRET restored MIE=1 */) begin
                    $fatal(1,"Trap stack/return mismatch");
                end

                // Store side effect completes once, even if IRQ becomes pending midway.
                initialize();
                code[6]=32'h0030a023 /* sw x3,0(x1) */;
                code[7]=addi(6,6,1);
                run();
                wait(dbusy);
                @(negedge clk);
                soft_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000003 /* machine software IRQ */);
                #1;
                if(stores!=1 || core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=28 || data[0][31:0]!=8 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=0) begin
                    $fatal(1,"Imprecise store IRQ");
                end
                @(negedge clk);
                soft_irq=0;
                finish_case("store stall IRQ has no replay");
                if(stores!=1) begin
                    $fatal(1,"Store replayed");
                end

                // The faulting memory instruction never retires and takes precedence
                // over a pending interrupt. Handler skips it, then MRET enables IRQ.
                initialize();
                code[1]=addi(2,0,'h81); // vectored mtvec; exceptions still enter at 0x80
                code[6]=32'h0000a283 /* lw x5,0(x1) */;
                code[7]=addi(6,6,1);
                code[36]=csr(14,'h341,0,2); // csrr x14,mepc
                code[37]=addi(14,14,4);
                code[38]=csr(0,'h341,14); // csrw mepc,x14
                code[39]=32'h30200073 /* mret */;
                run();
                wait(dbusy);
                @(negedge clk);
                soft_irq=1;
                inject_error=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==5);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=24 || core_tile_tb.directed.interrupts.DUT.core.csr.state.mtval!='h40000000 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[5]!=0 || reads!=0) begin
                    $fatal(1,"Fault vs interrupt ordering");
                end
                @(negedge clk);
                soft_irq=0;
                inject_error=0;
                finish_case("data fault precedes IRQ and suppresses writeback");

                // WFI wakes on a locally enabled interrupt even with global MIE clear.
                initialize();
                code[5]=32'h10500073 /* wfi */;
                code[6]=addi(6,6,1);
                run();
                wait(report.retired[0].valid && !report.retired[0].trap && report.retired[0].instruction==32'h10500073); // wfi
                repeat(10) begin
                    @(negedge clk);
                end

                if(core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=0) begin
                    $fatal(1,"WFI did not wait");
                end
                soft_irq=1;
                finish_case("WFI local wake with global interrupt masked");
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause!=0 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=1) begin
                    $fatal(1,"Masked IRQ trapped");
                end

                // Vectored mode and simultaneous IRQ priority: external, software, timer.
                initialize();
                code[1]=addi(2,0,'h81);
                code[3]=addi(3,0,-1912); // 0xfffff888 -> mie WARL 0x888
                code[6]=32'h10500073 /* wfi */;
                code[7]=addi(6,6,1);
                code[43]=32'h0000006f /* jal x0,0 */; // 0x80 + 4*11: external vector self-loop
                run();
                wait(report.retired[0].valid && !report.retired[0].trap && report.retired[0].instruction==32'h10500073); // wfi
                @(negedge clk);
                soft_irq=1;
                timer_irq=1;
                external_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h8000000b /* machine external IRQ */);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=28 || core_tile_tb.directed.interrupts.DUT.core.pc!='hac) begin
                    $fatal(1,"Vectored external priority");
                end
                @(negedge clk);
                external_irq=0;
                soft_irq=0;
                timer_irq=0;
                $display("CASE vectored interrupt priority");

                // Timer cause and global re-evaluation after MRET.
                initialize();
                code[3]=addi(3,0,128);
                code[6]=32'h10500073 /* wfi */;
                run();
                wait(report.retired[0].valid && !report.retired[0].trap && report.retired[0].instruction==32'h10500073); // wfi
                @(negedge clk);
                timer_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000007 /* machine timer IRQ */);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=28) begin
                    $fatal(1,"Timer mepc");
                end
                @(negedge clk);
                timer_irq=0;
                finish_case("timer interrupt");

                // Pending during fetch cannot withdraw that fetch: the fetched ALU
                // instruction completes once, followed by entry at its successor.
                initialize();
                code[6]=addi(5,5,1);
                code[7]=addi(6,6,1);
                run();
                wait(ibusy && ia==24);
                @(negedge clk);
                soft_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000003 /* machine software IRQ */);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=28 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[5]!=1 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=0) begin
                    $fatal(1,"Fetch IRQ boundary");
                end
                @(negedge clk);
                soft_irq=0;
                finish_case("fetch stall IRQ");

                // Trap CSR software context save allows nested interrupt return. mie
                // enables MSIE and MTIE (136 = 0x88). The first entry saves mepc and
                // mstatus, sets MIE and takes the timer IRQ at 0x98; the second entry
                // (x15 == 2) branches to the inner handler at 0xc0. x8/x9 keep
                // the outer context while the inner entry records mepc/mcause in x10/x11.
                initialize();
                code[3]=addi(3,0,136);
                code[6]=32'h10500073 /* wfi */;
                code[7]=addi(6,6,1);
                code[32]=addi(15,15,1);
                code[33]=addi(14,0,2);
                code[34]=beq(15,14,56); // beq x15,x14,+56: 0x88 to 0xc0
                code[35]=csr(8,'h341,0,2); // csrr x8,mepc
                code[36]=csr(9,'h300,0,2); // csrr x9,mstatus
                code[37]=csr(0,'h300,8,6); // csrsi mstatus,8
                code[38]=addi(7,7,1);
                code[39]=csr(0,'h341,8); // csrw mepc,x8
                code[40]=csr(0,'h300,9); // csrw mstatus,x9
                code[41]=32'h30200073 /* mret */;
                code[48]=csr(10,'h341,0,2); // csrr x10,mepc
                code[49]=csr(11,'h342,0,2); // csrr x11,mcause
                code[50]=32'h30200073 /* mret */;
                run();
                wait(report.retired[0].valid && !report.retired[0].trap && report.retired[0].instruction==32'h10500073); // wfi
                @(negedge clk);
                soft_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000003 /* machine software IRQ */);
                @(negedge clk);
                soft_irq=0;
                timer_irq=1;
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==32'h80000007 /* machine timer IRQ */);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!='h98 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[8]!=28 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[7]!=0) begin
                    $fatal(1,"Nested entry");
                end
                @(negedge clk);
                timer_irq=0;
                finish_case("nested interrupts with software context restore");
                if(core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[15]!=2 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[7]!=1 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[6]!=1 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[10]!='h98 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[11]!=32'h80000007 /* machine timer IRQ */) begin
                    $fatal(1,"Nested return");
                end

                // A memory encoding outside the selected ISA traps as illegal (mcause 2)
                // before any data request and suppresses rd writeback: an AMO without
                // A, the RV64 LD with it.
                initialize();
                if (core_uarch_pkg::A_EXTENSION) begin
                    code[6]=32'h0000b283 /* ld x5,0(x1) */;
                end
                else begin
                    code[6]=32'h0030a2af /* amoadd.w x5,x3,(x1) */;
                end
                code[36]=csr(14,'h341,0,2); // csrr x14,mepc
                code[37]=addi(14,14,4);
                code[38]=csr(0,'h341,14); // csrw mepc,x14
                code[39]=32'h30200073 /* mret */;
                run();
                wait(core_tile_tb.directed.interrupts.DUT.core.csr.state.mcause==2);
                #1;
                if(core_tile_tb.directed.interrupts.DUT.core.csr.state.mepc!=24 || core_tile_tb.directed.interrupts.DUT.core.registerFile.regs[5]!=0 || reads!=0 || stores!=0) begin
                    $fatal(1,"Unsupported atomic had an architectural side effect");
                end
                finish_case("unsupported extension traps before data access");
                $display("CASE singlecycle precise interrupt suite");
                done = 1'b1;
            end
            initial begin
                #1000000;
                if (!done) begin
                    $fatal(1,"Interrupt suite timed out pc=%h active=%0d",core_tile_tb.directed.interrupts.DUT.core.pc,core_tile_tb.directed.interrupts.DUT.core.instruction_active);
                end
            end
