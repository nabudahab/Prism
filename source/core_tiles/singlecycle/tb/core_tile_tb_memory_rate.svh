// A tile executes a dependent LW, ADDI, SW and JAL loop against zero-wait memory. Check
// values and execution rate after warmup.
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
            logic [31:0] code[0:7];
            logic [31:0] value=10;
            core_tile DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            assign bus.instruction_wait=0;
            assign bus.instruction_error=0;
            assign bus.instruction_data={code[{bus.instruction_address[4:3],1'b1}],code[{bus.instruction_address[4:3],1'b0}]};
            assign bus.data_wait=0;
            assign bus.data_error=0;
            assign bus.data_read_data=bus.data_address==32'h80000000 ? {32'b0,value} : 0;

            always @(posedge clk) begin
                if (n_rst && bus.data_write && bus.data_address == 32'h80000000) begin
                    for (int lane = 0; lane < 4; lane++) begin
                        if (bus.data_mask[lane]) begin
                            value[lane*8+:8] <= bus.data_write_data[lane*8+:8];
                        end
                    end
                end
            end

            int count=0;
            int cycles=0;
            int last=0;
            int loop_count;
            int expected_gap;

            always @(negedge clk) begin
                #1;
                if(n_rst) begin
                    cycles++;
                    if(report.retired[0].valid && !report.retired[0].trap) begin
                        expected_gap = (count > 0 && ((count-1)%4 == 0 || (count-1)%4 == 2)) ? 2 : 1;
                        if(count >= 16 && cycles!=last+expected_gap) begin
                            $fatal(1,"Ready instruction gap=%0d, expected %0d",cycles-last,expected_gap);
                        end

                        loop_count=count-1;
                        if(count==0) begin
                            if(report.retired[0].rd_value!=32'h80000000) begin
                                $fatal(1,"Wrong RAM base");
                            end
                        end
                        else begin
                            if(report.retired[0].pc!=32'(4+(loop_count%4)*4)) begin
                                $fatal(1,"Wrong instruction sequence");
                            end

                            if(loop_count%4 < 2 && (!report.retired[0].rd_write || report.retired[0].rd_value!=32'(10+loop_count/4+loop_count%4))) begin
                                $fatal(1,"Load/ALU dependency failed at instruction %0d",count);
                            end

                            if(loop_count%4==2 && report.retired[0].write_value!=32'(11+loop_count/4)) begin
                                $fatal(1,"Store dependency failed");
                            end
                        end

                        count++;
                        last=cycles;
                        if(count==64) begin
                            $display("CASE dependent LW/ADDI/SW/JAL with one-edge data preparation (%s)","core tile");
                            done = 1'b1;
                        end
                    end
                end
            end

            // With caches selected, the loop warms both instruction lines and
            // the data line during the first 16 retirements.
            initial begin
                for (int i=0;i<8;i++) begin
                    code[i]=32'h00000013; // addi x0,x0,0
                end
                code[0]=32'h80000137; // lui x2,0x80000
                code[1]=32'h00012083; // lw x1,0(x2)
                code[2]=32'h00108093; // addi x1,x1,1
                code[3]=32'h00112023; // sw x1,0(x2)
                code[4]=32'hff5ff06f; // jal x0,-12
                repeat (3) begin
                    @(negedge clk);
                end
                #2;
                n_rst=1;
            end

            initial begin
                #10000;
                if (!done) begin
                    $fatal(1,"Timed out");
                end
            end
