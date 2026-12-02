// The tile runs stores and dependent loads against byte-masked RAM. Check loaded values
// and final visibility in RAM.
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
            core_tile DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
            logic [63:0] mem[0:127];
            assign bus.instruction_wait=0;
            assign bus.instruction_error=0;
            assign bus.instruction_data=mem[bus.instruction_address[9:3]];
            assign bus.data_wait=0;
            assign bus.data_error=0;
            assign bus.data_read_data=mem[bus.data_address[9:3]];
            always @(posedge clk) begin
                if (n_rst && bus.data_write) begin
                    for (int i=0;i<8;i++) begin
                        if (bus.data_mask[i]) begin
                            mem[bus.data_address[9:3]][8*i+:8] <= bus.data_write_data[8*i+:8];
                        end
                    end
                end
            end
            int count=0;
            always @(negedge clk) begin
                #1;
                if(n_rst && report.retired[0].valid && !report.retired[0].trap) begin
                    count++;
                    if(count==4 && (!report.retired[0].rd_write || report.retired[0].rd_value != 42)) begin
                        $fatal(1,"Load after store returned %h",report.retired[0].rd_value);
                    end
                end
            end
            initial begin
                for(int i=0;i<128;i++) begin
                    mem[i]=0;
                end

                mem[0]=64'h02a0011310000093 /* low: addi x1,x0,256; high: addi x2,x0,42 */;
                mem[1]=64'h0000a1830020a023 /* low: sw x2,0(x1); high: lw x3,0(x1) */;
                mem[2]=64'h3040507300118213; // low: addi x4,x3,1; high: csrwi mie,0
                mem[3]=64'h0000001310500073; // low: wfi; high: addi x0,x0,0
                repeat(3) begin
                    @(negedge clk);
                end

                n_rst=1;
                wait(flushed);
                @(negedge clk);
                #2;
                if(count != 7 || mem[32][31:0] != 42) begin
                    $fatal(1,"Missing retirement or store: count=%0d data=%h",count,mem[32]);
                end
                $display("CASE singlecycle store, load, dependency and flush");
                done = 1'b1;
            end
            initial begin
                #20000;
                if (!done) begin
                    $fatal(1,"Timed out");
                end
            end
