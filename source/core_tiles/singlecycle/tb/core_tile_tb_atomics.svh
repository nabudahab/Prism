// The tile executes LR/SC and AMOs against two-edge data beats with A enabled. Check
// results, final RAM, a DMA write pending after an AMO read, and the boundary
// of an interrupt raised during that read. The DMA write waits for the AMO's
// line lock and snoops the line as a bus does for a nonallocating write, so a
// data cache's copy of the line reaches RAM and is dropped before the write.
// Run: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb CASE=directed

            bit done = 0;
            logic clk = 0;
            logic n_rst = 0;
            logic halted;
            logic flushed;
            logic external_irq = 0;
            logic irq_raised = 0;
            logic amo_retired = 0;
            logic handler_retired = 0;
            logic lock_held = 0;
            logic dma_pending = 0;
            logic dma_completed = 0;
            coherence_pkg::snoop_command_t dma_snoop = coherence_pkg::SNOOP_NONE; // held until the tile answers
            logic dma_line_locked;
            logic dma_start;
            localparam logic [31:0] DMA_ADDRESS = 32'h80000000;
            localparam logic [31:0] DMA_WORD = 32'h12345678;
            int d_age = 0; // edges the held data beat has waited
            logic [31:0] d_address = 0;
            logic [1:0] d_operation = 0;
            logic d_ready;
            logic [63:0] code[0:63]; // instruction beats at 0x000-0x1ff
            logic [63:0] ram[0:63]; // data beats at 0x80000000-0x800001ff

            // Stop this fixture after its checks while the other cases complete.
            always #5 begin
                if (!done) begin
                    clk = ~clk;
                end
            end
            cache_fabric_if bus();
            datapath_report_if report();
            coherent_bus_if coherent();
            assign coherent.shared = 1'b0;
            assign coherent.upgrade_wait = 1'b0;
            assign coherent.lock_wait = !lock_held;
            assign coherent.snoop_command = dma_snoop;
            assign coherent.snoop_address = DMA_ADDRESS;
            core_tile DUT(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(report),
                .halted(halted),.flushed(flushed),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(external_irq));

            // Each data beat waits two edges, so an AMO holds its instruction
            // across waits for both its read and its write.
            assign d_ready = (bus.data_read || bus.data_write) && bus.data_address == d_address &&
                {bus.data_write, bus.data_read} == d_operation && d_age >= 2;
            assign bus.instruction_wait = 0;
            assign bus.instruction_error = 0;
            assign bus.instruction_data = code[bus.instruction_address[8:3]];
            assign bus.data_wait = !d_ready;
            assign bus.data_error = 0;
            assign bus.data_read_data = bus.data_address[31] ? ram[bus.data_address[8:3]] : code[bus.data_address[8:3]];

            // The DMA snoop starts only between the tile's data transactions
            // and while no lock covers its line.
            assign dma_line_locked = coherent.lock &&
                coherent.lock_address[31:coherence_pkg::LINE_OFFSET_W] == DMA_ADDRESS[31:coherence_pkg::LINE_OFFSET_W];
            assign dma_start = dma_pending && dma_snoop == coherence_pkg::SNOOP_NONE && !dma_line_locked &&
                !bus.data_read && !bus.data_write;

            always @(posedge clk) begin
                if (n_rst) begin
                    // The fabric grants a line lock on an edge, but not
                    // while the DMA snoop is in progress, and blocks the
                    // DMA's write to that line until release.
                    lock_held <= coherent.lock && (lock_held || dma_snoop == coherence_pkg::SNOOP_NONE);

                    // The AMO's read completes at the tile's data channel,
                    // from a data cache's line or from a fabric beat.
                    if (DUT.core.pc == 32'h38 && DUT.data.read_enable && DUT.data.hit) begin
                        dma_pending <= 1'b1;
                    end

                    // A dirty copy reaches RAM before the DMA word replaces
                    // its first word.
                    if (dma_start) begin
                        dma_snoop <= coherence_pkg::SNOOP_INVALIDATE;
                    end
                    else if (dma_snoop != coherence_pkg::SNOOP_NONE && coherent.snoop_response != coherence_pkg::SNOOP_PENDING) begin
                        if (coherent.snoop_response == coherence_pkg::SNOOP_DIRTY) begin
                            for (int i = 0; i < coherence_pkg::LINE_BEATS; i++) begin
                                ram[DMA_ADDRESS[8:3] + i] <= coherent.snoop_line[i];
                            end
                        end
                        ram[DMA_ADDRESS[8:3]][31:0] <= DMA_WORD;
                        dma_snoop <= coherence_pkg::SNOOP_NONE;
                        dma_pending <= 1'b0;
                        dma_completed <= 1'b1;
                    end

                    if (!(bus.data_read || bus.data_write) || d_ready) begin
                        d_age <= 0;
                    end
                    else if (bus.data_address != d_address || {bus.data_write, bus.data_read} != d_operation) begin
                        d_address <= bus.data_address;
                        d_operation <= {bus.data_write, bus.data_read};
                        d_age <= 1;
                    end
                    else begin
                        d_age <= d_age + 1;
                    end

                    if (bus.data_write && d_ready && bus.data_address[31]) begin
                        for (int i = 0; i < 8; i++) begin
                            if (bus.data_mask[i]) begin
                                ram[bus.data_address[8:3]][8*i+:8] <= bus.data_write_data[8*i+:8];
                            end
                        end
                    end

                    // Raise the external interrupt while amoadd.w's read is outstanding;
                    // drop it when the trap is taken.
                    if (!irq_raised && DUT.data.read_enable && DUT.core.pc == 32'h38) begin
                        external_irq <= 1;
                        irq_raised <= 1;
                    end

                    if (DUT.core.csrfif.trap_enter) begin
                        external_irq <= 0;
                    end
                end
            end

            task automatic check_record(input datapath_report_pkg::retirement_t record, input logic [4:0] rd,
                    input logic [31:0] rd_value, input logic [3:0] read_mask, input logic [31:0] read_value,
                    input logic [3:0] write_mask, input logic [31:0] write_value);
                if (record.rd != rd || record.rd_value != rd_value || record.read_mask != read_mask ||
                    record.read_value != read_value || record.write_mask != write_mask ||
                    record.write_value != write_value) begin
                    $fatal(1, "PC %h: rd=x%0d %h read %h/%h write %h/%h", record.pc, record.rd, record.rd_value,
                        record.read_mask, record.read_value, record.write_mask, record.write_value);
                end
            endtask

            always @(negedge clk) begin
                #1;
                if (n_rst && report.retired[0].valid && !report.retired[0].trap) begin
                    case (report.retired[0].pc)
                        32'h14: begin // lr.w x3,(x1)
                            check_record(report.retired[0], 3, 5, 4'hf, 5, 4'h0, 0);
                        end

                        32'h1c: begin // sc.w x5,x4,(x1) succeeds
                            check_record(report.retired[0], 5, 0, 4'h0, 0, 4'hf, 9);
                        end

                        32'h20: begin // sc.w x6,x4,(x1) fails without a reservation
                            check_record(report.retired[0], 6, 1, 4'h0, 0, 4'h0, 0);
                        end

                        32'h38: begin // amoadd.w x9,x7,(x1) retires before the interrupt
                            if (!irq_raised || handler_retired) begin
                                $fatal(1, "AMO retired with irq_raised=%b after the handler=%b", irq_raised,
                                    handler_retired);
                            end

                            check_record(report.retired[0], 9, 9, 4'hf, 9, 4'hf, 12);
                            amo_retired = 1;
                        end

                        32'h180: begin // csrr x10,mcause
                            check_record(report.retired[0], 10, 32'h8000000b, 4'h0, 0, 4'h0, 0);
                            handler_retired = 1;
                        end

                        32'h184: begin // csrr x11,mepc: the trap follows the whole AMO
                            check_record(report.retired[0], 11, 32'h3c, 4'h0, 0, 4'h0, 0);
                        end

                        32'h3c: begin // amoswap.w x12,x2,(x1)
                            if (!handler_retired) begin
                                $fatal(1, "Interrupt handler did not run before amoswap.w");
                            end

                            check_record(report.retired[0], 12, DMA_WORD, 4'hf, DMA_WORD, 4'hf, 5);
                        end

                        default: begin
                            ;
                        end
                    endcase
                end
            end

            initial begin
                if (!core_uarch_pkg::A_EXTENSION) begin
                    $display("CASE atomic tile execution needs A");
                    done = 1;
                end

                for (int i = 0; i < 64; i++) begin
                    code[i] = 64'h0000006f0000006f; // low: jal x0,0; high: jal x0,0
                    ram[i] = 0;
                end
                code[0]=64'h3056907318000693; // low: addi x13,x0,384; high: csrrw x0,mtvec,x13
                code[1]=64'h00500113800000b7; // low: lui x1,0x80000; high: addi x2,x0,5
                code[2]=64'h1000a1af0020a023; // low: sw x2,0(x1); high: lr.w x3,(x1)
                code[3]=64'h1840a2af00900213; // low: addi x4,x0,9; high: sc.w x5,x4,(x1)
                code[4]=64'h003003931840a32f; // low: sc.w x6,x4,(x1); high: addi x7,x0,3
                code[5]=64'h001404137ff00413; // low: addi x8,x0,2047; high: addi x8,x8,1
                code[6]=64'h3004607330441073; // low: csrrw x0,mie,x8; high: csrrsi x0,mstatus,8
                code[7]=64'h0820a62f0070a4af; // low: amoadd.w x9,x7,(x1); high: amoswap.w x12,x2,(x1)
                code[8]=64'h1050007330405073; // low: csrrwi x0,mie,0; high: wfi
                code[48]=64'h341025f334202573; // low: csrrs x10,mcause,x0; high: csrrs x11,mepc,x0
                code[49]=64'h0000001330200073; // low: mret; high: addi x0,x0,0
                repeat (3) begin
                    @(negedge clk);
                end
                n_rst = 1;
                wait (flushed);
                @(negedge clk);
                #2;
                if (!amo_retired || !dma_completed || ram[0][31:0] != 5) begin
                    $fatal(1, "AMO retired=%b, DMA completed=%b, final word %h",
                        amo_retired, dma_completed, ram[0][31:0]);
                end
                $display("CASE LR/SC and AMOs through the tile's data path, with DMA and interrupt held off by an AMO");
                done = 1'b1;
            end

            initial begin
                #50000;
                if (!done) begin
                    $fatal(1, "Timed out pc=%h", core_tile_tb.directed.atomics.DUT.core.pc);
                end
            end
