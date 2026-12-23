// Drive software MSTATUS writes together with trap entry and MRET. Check the combined
// state after the edge for each write lane.
// Run: make sim source/core_tiles/base/core.toml BENCH=csr_file_tb

        bit done = 1'b0;

        logic clk = 0;
        logic n_rst = 0;
        always #5 begin
            if (!done) begin
                clk = !clk;
            end
        end
        csr_file_if bus();
        csr_file DUT(clk, n_rst, bus);
        localparam int LANES = 1;
        csr_write_t [LANES-1:0] writes;
        // With LANES = 1 the packed array assigns directly to Base's scalar request.
        assign bus.write_request = writes;
        initial begin
            word_t expected;
            bus.read_request = '0;
            writes = '0;
            bus.retired = '0;
            bus.events = '0;
            bus.irq_pending = '0;
            bus.writeback_error = 0;
            bus.writeback_error_line = '0;
            bus.writeback_error_hold = 0;
            bus.mcycle_hold = 0;
            bus.trap_enter = 0;
            bus.mret = 0;
            bus.trap_pc = 0;
            bus.trap_cause = 0;
            bus.trap_value = 0;
            repeat (2) begin
                @(negedge clk);
            end

            #1;
            n_rst = 1;
            // mask selects enabled writers; data[0]/[1] select MIE/MPIE.
            // event_bits: 0=software only, 1=trap, 2=MRET, 3=trap followed by MRET.
            // Each trial seeds MIE=1/MPP=M, then applies software before hardware events.
            for (int mask = 0; mask < (1 << LANES); mask++) begin
                for (int data = 0; data < 4; data++) begin
                    for (int event_bits = 0; event_bits < 4; event_bits++) begin
                        @(negedge clk);
                        #1;
                        bus.trap_enter = 0;
                        bus.mret = 0;
                        writes = '0;
                        writes[0] = '{enable: 1'b1, address: CSR_MSTATUS, value: MSTATUS_MPP_MASK | MSTATUS_MIE_MASK};
                        @(posedge clk);
                        #1;
                        expected = MSTATUS_MPP_MASK | MSTATUS_MIE_MASK;
                        @(negedge clk);
                        #1;
                        for (int lane = 0; lane < LANES; lane++) begin
                            word_t value;
                            value = ((data + lane) & 1 ? MSTATUS_MIE_MASK : 0) |
                            ((data + lane) & 2 ? MSTATUS_MPIE_MASK : 0);
                            writes[lane] = '{enable: 1'(mask >> lane), address: CSR_MSTATUS, value: value};
                            if ((mask >> lane) & 1) begin
                                expected = value | MSTATUS_MPP_MASK;
                            end
                        end
                        bus.trap_enter = event_bits[0];
                        bus.mret = event_bits[1];
                        if (event_bits[0]) begin
                            expected[MSTATUS_MPIE_BIT] = expected[MSTATUS_MIE_BIT];
                            expected[MSTATUS_MIE_BIT] = 0;
                        end
                        if (event_bits[1]) begin
                            expected[MSTATUS_MIE_BIT] = expected[MSTATUS_MPIE_BIT];
                            expected[MSTATUS_MPIE_BIT] = 1;
                        end
                        @(posedge clk);
                        #1;
                        assert (bus.mstatus_value == expected)
                            else begin
                                $fatal(1, "MSTATUS ordering mask=%h data=%h event=%h got=%h expected=%h",
                            mask, data, event_bits, bus.mstatus_value, expected);
                            end
                    end
                end
            end

            $display("CASE: MSTATUS software lane priority and simultaneous trap/MRET ordering (%0d lanes)", LANES);
            done = 1'b1;
        end
