// The Singlecycle datapath receives immediate fetch responses and injected errors.
// Check register retention during reset, the clock edge before the first fetch,
// precise traps, MRET, the selected ISA's treatment of atomics and synchronous
// trap entry at MTVEC BASE in both modes.
// Run: make sim verification/configs/singlecycle.toml BENCH=datapath_tb CASE=directed

            bit done = 0;
            logic clk=0;
            logic n_rst=0;
            logic halted;
            logic invalidate;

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
            logic [31:0] code[0:127];
            logic fetch_error=0;
            logic data_error=0;
            int traps=0;
            int accesses=0;
            bit trap_entered=0; // a trap edge has passed; its first fetch is not yet checked
            // Each trial faults PC 8; the handler at 0x100 saves cause/value/PC,
            // skips the faulting instruction and returns to its successor.
            assign fetch.hit=fetch.read_enable && !(fetch_error && fetch.address==8);
            assign fetch.access_fault=fetch.read_enable && fetch_error && fetch.address==8;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.read_data=code[fetch.address[8:2]];
            assign data.hit=(data.read_enable || data.write_enable) && !data_error;
            assign data.access_fault=(data.read_enable || data.write_enable) && data_error;
            assign data.read_data=32'hdeadbeef;
            assign data.flushed=1;
            assign data.clean_done = data.clean;
            assign data.writeback_failed=0;
            assign data.writeback_failed_line=0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;

            always @(posedge clk) begin
                if(n_rst) begin
                    if(datapath_tb.directed.traps.DUT.csrfif.trap_enter) begin
                        traps++;
                        trap_entered=1;
                    end

                    if(data.read_enable || data.write_enable) begin
                        accesses++;
                    end
                end
            end

            always @(negedge clk) begin
                #1;
                if(n_rst && report.retired[0].valid && !report.retired[0].trap && report.retired[0].pc==8) begin
                    $fatal(1,"Faulting instruction retired");
                end
            end

            // Every trial takes a synchronous exception, so vectored mode still
            // enters at BASE 0x100; only interrupts add 4*cause.
            always @(negedge clk) begin
                #1;
                if(n_rst && trap_entered && fetch.read_enable) begin
                    trap_entered=0;
                    if(fetch.address!=32'h100) begin
                        $fatal(1,"Synchronous exception entered at %h instead of MTVEC BASE 100 (mtvec=%h)",
                            fetch.address,datapath_tb.directed.traps.DUT.csrfif.mtvec);
                    end
                end
            end

            task automatic check_fault(input logic [31:0] instruction,
                    input logic [31:0] cause,
                    input logic [31:0] tval,
                    input bit ifault=0,
                    input bit dfault=0,
                    input bit vectored_mode=0
                );
                logic [31:0] x1_before;
                logic [31:0] x5_before; // reset keeps registers, so x5 counts across trials
                @(negedge clk);
                x1_before = datapath_tb.directed.traps.DUT.registerFile.regs[1];
                n_rst=0;
                fetch_error=ifault;
                data_error=dfault;
                traps=0;
                accesses=0;
                trap_entered=0;
                for(int i=0;i<128;i++) begin
                    code[i]=32'h0000006f; // jal x0,0
                end
                if(vectored_mode) begin
                    code[0]=32'h10100093; // addi x1,x0,257: BASE 0x100, MODE 1 (vectored)
                end
                else begin
                    code[0]=32'h10000093; // addi x1,x0,256: BASE 0x100, MODE 0 (direct)
                end
                code[1]=32'h30509073; // csrw mtvec,x1
                code[2]=instruction; // selected faulting opcode, or ignored data on fetch fault
                code[3]=32'h00128293; // addi x5,x5,1
                code[4]=32'h30405073; // csrwi mie,0
                code[5]=32'h10500073; // wfi
                code[64]=32'h34202573; // csrr x10,mcause
                code[65]=32'h343025f3; // csrr x11,mtval
                code[66]=32'h34102673; // csrr x12,mepc
                code[67]=32'h00460693; // addi x13,x12,4
                code[68]=32'h34169073; // csrw mepc,x13
                code[69]=32'h30200073; // mret
                repeat (3) begin
                    @(negedge clk);
                end
                // The instruction at the reset PC writes x1 on its first retirement.
                if (datapath_tb.directed.traps.DUT.registerFile.regs[1] !== x1_before) begin
                    $fatal(1, "Reset changed x1 from %h to %h", x1_before, datapath_tb.directed.traps.DUT.registerFile.regs[1]);
                end
                x5_before=datapath_tb.directed.traps.DUT.registerFile.regs[5];
                #2;
                n_rst=1;
                #1;
                if (datapath_tb.directed.traps.fetch.read_enable) begin
                    $fatal(1, "Fetch starts before the first clock edge after reset");
                end
                wait(halted);
                @(negedge clk);
                #2;
                if(traps!=1 || datapath_tb.directed.traps.DUT.registerFile.regs[10]!=cause || datapath_tb.directed.traps.DUT.registerFile.regs[11]!=tval || datapath_tb.directed.traps.DUT.registerFile.regs[12]!=8) begin
                    $fatal(1,"Trap %h: count=%0d cause=%h tval=%h epc=%h",instruction,traps,datapath_tb.directed.traps.DUT.registerFile.regs[10],datapath_tb.directed.traps.DUT.registerFile.regs[11],datapath_tb.directed.traps.DUT.registerFile.regs[12]);
                end

                if(datapath_tb.directed.traps.DUT.registerFile.regs[3]!=0 || datapath_tb.directed.traps.DUT.registerFile.regs[5]!=x5_before+1) begin
                    $fatal(1,"Imprecise destination/younger state");
                end

                if(accesses!=(dfault ? 1 : 0)) begin
                    $fatal(1,"Fault issued unexpected data accesses");
                end
            endtask

            initial begin
                // Synchronous system instructions and misaligned control-flow targets.
                check_fault(32'h00000073,11,0); // ecall
                check_fault(32'h00100073,3,8);  // ebreak
                // Without C (IALIGN=32), 2-byte-aligned targets are misaligned.
                if (!core_uarch_pkg::C_EXTENSION) begin
                    check_fault(32'h002001ef,0,10); // jal x3,+2: target 10 is misaligned
                    check_fault(32'h00a001e7,0,10); // jalr x3,10(x0): bit 0 clears, 10 stays misaligned
                    check_fault(32'h00000163,0,10); // beq x0,x0,+2: taken to 10
                end
                // Alignment is checked before either data request can issue.
                check_fault(32'h00102183,4,1);  // lw x3,1(x0)
                check_fault(32'h00002123,6,2);  // sw x0,2(x0)
                // Reserved encodings, extensions this decoder rejects and illegal CSR accesses.
                check_fault(32'h0000007f,2,32'h0000007f); // .word 0x7f (illegal)
                check_fault(32'hffffffff,2,32'hffffffff); // .word 0xffffffff (illegal)
                check_fault(32'h02001193,2,32'h02001193); // slli x3,x0,32: shamt[5] is reserved in RV32
                check_fault(32'h00003183,2,32'h00003183); // load funct3 3 (ld)
                check_fault(32'h00003023,2,32'h00003023); // store funct3 3 (sd)
                check_fault(32'h020001b3,2,32'h020001b3); // mul x3,x0,x0
                if (!core_uarch_pkg::A_EXTENSION) begin
                    check_fault(32'h000021af,2,32'h000021af); // amoadd.w x3,x0,(x0)
                    check_fault(32'h100021af,2,32'h100021af); // lr.w x3,(x0)
                    check_fault(32'h180021af,2,32'h180021af); // sc.w x3,x0,(x0)
                end
                check_fault(32'h777021f3,2,32'h777021f3); // csrrs x3,0x777,x0: unimplemented CSR
                check_fault(32'hf1401073,2,32'hf1401073); // csrrw x0,mhartid,x0: read-only CSR
                // Vectored MTVEC: synchronous exceptions with nonzero causes enter at BASE.
                check_fault(32'h00000073,11,0,0,0,1);         // ecall
                check_fault(32'h00100073,3,8,0,0,1);          // ebreak
                check_fault(32'h0000007f,2,32'h0000007f,0,0,1); // .word 0x7f (illegal)
                check_fault(32'h10002183,5,256,0,1,1);        // lw x3,256(x0): load access fault
                // Injected backend faults complete the request and suppress retirement.
                check_fault(32'h00100193,1,8,1,0);      // addi x3,x0,1: fetch at PC 8 faults
                check_fault(32'h10002183,5,256,0,1);    // lw x3,256(x0)
                check_fault(32'h10002023,7,256,0,1);    // sw x0,256(x0)
                if (core_uarch_pkg::A_EXTENSION) begin
                    if (memory_map_pkg::is_reservable(32'h0)) begin
                        // An AMO's faulting read reports the store cause.
                        check_fault(32'h000021af,7,0,0,1);  // amoadd.w x3,x0,(x0)
                    end
                    else begin
                        // Atomics outside installed RAM fault before any request.
                        check_fault(32'h100021af,5,0);  // lr.w x3,(x0)
                        check_fault(32'h180021af,7,0);  // sc.w x3,x0,(x0)
                        check_fault(32'h000021af,7,0);  // amoadd.w x3,x0,(x0)
                    end
                end
                $display("CASE RV32I ECALL/EBREAK, strict decode, alignment, access faults, vectored-mode exception entry and precise MRET");
                done = 1'b1;
            end

            initial begin
                #100000;
                if (!done) begin
                    $fatal(1,"Timed out");
                end
            end
