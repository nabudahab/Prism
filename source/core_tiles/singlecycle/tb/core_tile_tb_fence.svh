// The tile modifies its instruction stream in writable RAM. Check FENCE.I publication,
// refetch and retirement.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 0;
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
            core_tile #(.RESET_PC(memory_map_pkg::RAM_BASE)) DUT(
                .clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),.halted(halted),.flushed(flushed),
                .soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            logic [31:0] memory[0:127];
            assign bus.instruction_wait=0;
            assign bus.instruction_error=0;
            assign bus.instruction_data={memory[bus.instruction_address[8:2]+1],memory[bus.instruction_address[8:2]]};
            assign bus.data_wait=0;
            assign bus.data_error=0;
            assign bus.data_read_data={memory[bus.data_address[8:2]+1],memory[bus.data_address[8:2]]};

            always @(posedge clk) begin
                if(n_rst && bus.data_write) begin
                    for(int lane=0;lane<8;lane++) begin
                        if(bus.data_mask[lane]) begin
                            memory[int'(bus.data_address[8:2])+lane/4][8*(lane%4)+:8]<=bus.data_write_data[8*lane+:8];
                        end
                    end
                end
            end

            function automatic logic[31:0] jal(input int rd,
                    input int offset
                );
                logic [20:0] imm;
                imm=21'(offset);
                return {imm[20],imm[10:1],imm[11],imm[19:12],5'(rd),7'h6f};
            endfunction
            int calls=0;
            int retirements=0;

            always @(negedge clk) begin
                #1;
                if(n_rst && report.retired[0].valid && !report.retired[0].trap) begin
                    retirements++;
                    if(report.retired[0].pc==memory_map_pkg::RAM_BASE+256) begin
                        calls++;
                        if(report.retired[0].rd_value!=32'(calls)) begin
                            $fatal(1,"FENCE.I executed stale code");
                        end
                    end
                end
            end

            initial begin
                for(int i=0;i<128;i++) begin
                    memory[i]=32'h0000006f; // jal x0,0
                end
                memory[0]=32'h800000b7; // lui x1,0x80000
                memory[1]=jal(4,252); // jal x4,+252: warm the function at RAM_BASE+256
                // Build 0x00200293 (addi x5,x0,2) and patch the resident function.
                memory[2]=32'h00200137; // lui x2,0x200
                memory[3]=32'h29310113; // addi x2,x2,0x293
                memory[4]=32'h1020a023; // sw x2,256(x1)
                memory[5]=32'h0000100f; // fence.i
                memory[6]=jal(4,232); // jal x4,+232: call the patched function
                memory[7]=32'h30405073; // csrwi mie,0
                memory[8]=32'h10500073; // wfi
                memory[64]=32'h00100293; // addi x5,x0,1
                memory[65]=32'h00020067; // jalr x0,0(x4)
                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst=1;
                wait(flushed);
                @(negedge clk);
                #2;
                // 0x00200293: addi x5,x0,2
                if(calls!=2 || retirements!=13 || core_tile_tb.directed.fence.DUT.core.csr.state.mcause!=0 || memory[64]!=32'h00200293) begin
                    $fatal(1,"FENCE.I ordering/retirement/flush failed");
                end

                $display("CASE FENCE.I publishes dirty code, invalidates instruction cache and resumes");
                done = 1'b1;
            end

            initial begin
                #100000;
                if (!done) begin
                    $fatal(1,"Timed out");
                end
            end
