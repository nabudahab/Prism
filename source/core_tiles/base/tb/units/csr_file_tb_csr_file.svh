// Drive CSR reads, writes and interrupt inputs at the Base CSR file. Check MISA against
// the integer profile, counters and their INSTRET/INSTRETH aliases, interrupt
// eligibility, deferred MWBERR records and MWBERR OVERFLOW from a second lost line
// while VALID is set or on the hold's release edge; a single deferred loss records
// without OVERFLOW. A low-half counter write on its carry edge leaves the high half unchanged.
// MCYCLE pauses while mcycle_hold is high.
// Each software-writable CSR takes only writes to its own address, and a write
// request without enable changes no CSR or counter increment.
// Run: make sim source/core_tiles/base/core.toml BENCH=csr_file_tb

        bit done = 1'b0;

        logic clk=0;
        logic n_rst=0;
        always #5 begin
            if (!done) begin
                clk = !clk;
            end
        end
        csr_file_if bus();
        csr_file #(.EXTENSIONS(EXTENSIONS)) DUT(clk,n_rst,bus);
        task automatic write_csr(input csridx_t address,
            input word_t value,
            input logic retiring = 1'b0);
            @(negedge clk);
            #1;
            csr_file_tb.csr_file.bus.write_request='{enable:1'b1,address:address,value:value};
            csr_file_tb.csr_file.bus.retired = retiring;
            @(posedge clk);
            #1;
            csr_file_tb.csr_file.bus.write_request.enable=0;
            csr_file_tb.csr_file.bus.retired = 1'b0;
        endtask
        // One D-cache write-back failure, registered for the next rising edge.
        task automatic lose_line(input word_t line);
            @(negedge clk);
            #1;
            csr_file_tb.csr_file.bus.writeback_error = 1'b1;
            csr_file_tb.csr_file.bus.writeback_error_line = line;
            @(posedge clk);
            #1;
            csr_file_tb.csr_file.bus.writeback_error = 1'b0;
        endtask
        task automatic read_check(input csridx_t address,
            input word_t expected);
            csr_file_tb.csr_file.bus.read_request='{enable:1'b1,address:address};
            #1;
            assert(csr_file_tb.csr_file.bus.read_response==expected)
            else begin
                $fatal(1,"CSR %x got %x expected %x",address,csr_file_tb.csr_file.bus.read_response,expected);
            end
        endtask
        // Compare against committed state after NBA updates, independently of
        // the next-state expression that feeds the summary register. A same-edge
        // CSR write or hardware event must be visible without a cycle of delay.
        always @(posedge clk) begin
            #1;
            assert (bus.interrupt_pending === (bus.mstatus_value[MSTATUS_MIE_BIT] &&
                |(bus.mie_value & bus.mip_value & MIE_MACHINE_MASK)))
            else begin
                $fatal(1, "Interrupt summary disagrees with committed CSR state");
            end
        end

        // Software-writable CSRs whose stored value does not change on its own.
        localparam csridx_t WRITABLE[7] = '{CSR_MSTATUS, CSR_MIE, CSR_MTVEC, CSR_MSCRATCH,
            CSR_MEPC, CSR_MCAUSE, CSR_MTVAL};

        // WARL result of a software write of value to address.
        function automatic word_t warl(input csridx_t address,
            input word_t value);
            case (address)
                CSR_MSTATUS: begin
                    return (value & 32'h88) | MSTATUS_MPP_MASK; // MIE, MPIE; MPP fixed
                end

                CSR_MIE: begin
                    return value & MIE_MACHINE_MASK;
                end

                CSR_MTVEC: begin
                    return value & ~32'h3; // direct mode
                end

                CSR_MEPC: begin
                    return value & ~(C_EXTENSION ? 32'h1 : 32'h3);
                end

                default: begin
                    return value;
                end
            endcase
        endfunction

        // Hold a write request with enable low across one rising edge.
        task automatic disabled_write(input csridx_t address,
            input word_t value);
            @(negedge clk);
            #1;
            csr_file_tb.csr_file.bus.write_request = '{enable: 1'b0, address: address, value: value};
            @(posedge clk);
            #1;
        endtask

        task automatic check_write_decode;
            // Clear every writable CSR, write one, and check that only it changed.
            foreach (WRITABLE[target]) begin
                foreach (WRITABLE[i]) begin
                    write_csr(WRITABLE[i], '0);
                end
                write_csr(WRITABLE[target], 32'hffffffff);
                foreach (WRITABLE[i]) begin
                    read_check(WRITABLE[i], warl(WRITABLE[i], i == target ? 32'hffffffff : '0));
                end
            end

            // A request without enable leaves each CSR at both extremes.
            foreach (WRITABLE[i]) begin
                write_csr(WRITABLE[i], '0);
                disabled_write(WRITABLE[i], 32'hffffffff);
                read_check(WRITABLE[i], warl(WRITABLE[i], '0));
                write_csr(WRITABLE[i], 32'hffffffff);
                disabled_write(WRITABLE[i], '0);
                read_check(WRITABLE[i], warl(WRITABLE[i], 32'hffffffff));
            end

            // Disabled counter requests neither replace a half nor suppress
            // the cycle increment; retired stays low for minstret.
            write_csr(CSR_MCYCLE, 32'h100);
            disabled_write(CSR_MCYCLE, '0);
            read_check(CSR_MCYCLE, 32'h101);
            write_csr(CSR_MCYCLEH, 32'h7);
            disabled_write(CSR_MCYCLEH, '0);
            read_check(CSR_MCYCLEH, 32'h7);
            write_csr(CSR_MINSTRET, 32'h5);
            disabled_write(CSR_MINSTRET, '0);
            read_check(CSR_MINSTRET, 32'h5);
            write_csr(CSR_MINSTRETH, 32'h3);
            disabled_write(CSR_MINSTRETH, '0);
            read_check(CSR_MINSTRETH, 32'h3);
            foreach (WRITABLE[i]) begin
                write_csr(WRITABLE[i], '0);
            end
        endtask

        function automatic word_t interrupt_bits(input int bits);
            return (word_t'(bits[0]) << MIP_MSIP_BIT) |
                (word_t'(bits[1]) << MIP_MTIP_BIT) |
                (word_t'(bits[2]) << MIP_MEIP_BIT) |
                (word_t'(bits[3]) << MIP_WBEIP_BIT);
        endfunction

        task automatic check_interrupt_summary;
            // Each combination replaces the stored sources, including the
            // MWBERR alias. Clear and record on one edge tests record priority.
            for (int global_enable = 0; global_enable < 2; global_enable++) begin
                for (int enables = 0; enables < 16; enables++) begin
                    write_csr(CSR_MIE, interrupt_bits(enables));
                    write_csr(CSR_MSTATUS, word_t'(global_enable) << MSTATUS_MIE_BIT);
                    for (int pending = 0; pending < 16; pending++) begin
                        @(negedge clk);
                        #1;
                        csr_file_tb.csr_file.bus.irq_pending = interrupt_bits(pending);
                        csr_file_tb.csr_file.bus.write_request = '{enable: 1'b1, address: CSR_MWBERR, value: '0};
                        csr_file_tb.csr_file.bus.writeback_error = pending[3];
                        csr_file_tb.csr_file.bus.writeback_error_line = 32'h4000_1000;
                        // Input changes cannot affect the committed summary
                        // before CSR capture, even with a live pending source.
                        #1;
                        assert (csr_file_tb.csr_file.bus.interrupt_pending === (csr_file_tb.csr_file.bus.mstatus_value[MSTATUS_MIE_BIT] &&
                            |(csr_file_tb.csr_file.bus.mie_value & csr_file_tb.csr_file.bus.mip_value & MIE_MACHINE_MASK)))
                        else begin
                            $fatal(1, "Interrupt summary changed before CSR capture");
                        end
                        @(posedge clk);
                        #2;
                        assert (csr_file_tb.csr_file.bus.interrupt_pending == ((global_enable != 0) && ((enables & pending) != 0)))
                        else begin
                            $fatal(1, "Interrupt eligibility global=%0d enables=%h pending=%h",
                                global_enable, enables, pending);
                        end
                        csr_file_tb.csr_file.bus.write_request.enable = 1'b0;
                        csr_file_tb.csr_file.bus.writeback_error = 1'b0;
                    end
                end
            end

            // A pending source survives entry; MRET re-enables it on its CSR
            // edge. With both events, the composed software MIE value wins.
            for (int events = 1; events < 4; events++) begin
                @(negedge clk);
                #1;
                csr_file_tb.csr_file.bus.write_request = '{enable: 1'b1, address: CSR_MSTATUS, value: 32'h88};
                csr_file_tb.csr_file.bus.trap_enter = events[0];
                csr_file_tb.csr_file.bus.mret = events[1];
                @(posedge clk);
                #2;
                assert (csr_file_tb.csr_file.bus.interrupt_pending == events[1])
                else begin
                    $fatal(1, "Interrupt eligibility missed trap/MRET composition events=%0d", events);
                end
                csr_file_tb.csr_file.bus.write_request.enable = 1'b0;
                csr_file_tb.csr_file.bus.trap_enter = 1'b0;
                csr_file_tb.csr_file.bus.mret = 1'b0;
            end

            // A held write-back error has no visible pending bit until the hold
            // releases. Its deferred record must enable entry on that same edge.
            write_csr(CSR_MWBERR, '0);
            write_csr(CSR_MIE, MIE_WBEIE_MASK);
            @(negedge clk);
            #1;
            csr_file_tb.csr_file.bus.writeback_error_hold = 1'b1;
            csr_file_tb.csr_file.bus.writeback_error = 1'b1;
            @(posedge clk);
            #2;
            assert (!csr_file_tb.csr_file.bus.interrupt_pending)
            else begin
                $fatal(1, "Deferred write-back error became eligible during hold");
            end
            @(negedge clk);
            #1;
            csr_file_tb.csr_file.bus.writeback_error_hold = 1'b0;
            csr_file_tb.csr_file.bus.writeback_error = 1'b0;
            @(posedge clk);
            #2;
            assert (csr_file_tb.csr_file.bus.interrupt_pending && csr_file_tb.csr_file.bus.mip_value[MIP_WBEIP_BIT])
            else begin
                $fatal(1, "Deferred write-back error missed release edge");
            end
        endtask

        initial begin
            bus.read_request='0;
            bus.write_request='0;
            bus.trap_enter=0;
            bus.mret=0;
            bus.trap_pc=0;
            bus.trap_cause=0;
            bus.trap_value=0;
            bus.retired=0;
            bus.events = '0;
            bus.irq_pending=0;
            bus.writeback_error=0;
            bus.writeback_error_line=0;
            bus.writeback_error_hold=0;
            bus.mcycle_hold=0;
            repeat(2) begin
                @(posedge clk);
            end
            n_rst=1;
            read_check(CSR_MISA, {2'b01, 4'b0, EXTENSIONS});
            // MISA names the integer base that sizes the register file, and C.
            assert (EXTENSIONS[4] == E_EXTENSION && EXTENSIONS[8] == !E_EXTENSION &&
                EXTENSIONS[2] == C_EXTENSION)
            else begin
                $fatal(1, "MISA C/I/E bits disagree with C_EXTENSION=%0d E_EXTENSION=%0d",
                    C_EXTENSION, E_EXTENSION);
            end
            assert (csr_implemented(CSR_CONTROL_TRANSFERS) == EVENT_COUNTERS &&
                csr_implemented(CSR_REDIRECTS) == EVENT_COUNTERS &&
                csr_implemented(CSR_FETCH_WAITS) == EVENT_COUNTERS &&
                csr_implemented(CSR_DATA_WAITS) == EVENT_COUNTERS)
            else begin
                $fatal(1, "Event CSR availability disagrees with EVENT_COUNTERS");
            end
            @(negedge clk);
            bus.events = '1;
            @(negedge clk);
            bus.events.redirect = 1'b0;
            bus.events.data_wait = 1'b0;
            @(negedge clk);
            bus.events.transfer = 1'b0;
            @(negedge clk);
            bus.events = '0;
            write_csr(CSR_REDIRECTS, '1);
            read_check(CSR_CONTROL_TRANSFERS, EVENT_COUNTERS ? 2 : 0);
            read_check(CSR_REDIRECTS, EVENT_COUNTERS ? 1 : 0);
            read_check(CSR_FETCH_WAITS, EVENT_COUNTERS ? 3 : 0);
            read_check(CSR_DATA_WAITS, EVENT_COUNTERS ? 1 : 0);
            // Scratch writes preserve all 32 bits; MEPC clears bit 0, and bit 1 without C.
            write_csr(CSR_MSCRATCH,32'h12345678);
            read_check(CSR_MSCRATCH,32'h12345678);
            write_csr(CSR_MEPC,32'h1003);
            read_check(CSR_MEPC,C_EXTENSION ? 32'h1002 : 32'h1000);
            // Exercise carry from low to high and full 64-bit wrap while software writes
            // suppress the cycle increment on the edge that replaces either half.
            write_csr(CSR_MCYCLEH,32'h12345678);
            write_csr(CSR_MCYCLE,32'hffffffff);
            read_check(CSR_MCYCLE,32'hffffffff);
            read_check(CSR_MCYCLEH,32'h12345678);
            @(posedge clk);
            #1;
            read_check(CSR_MCYCLE,0);
            read_check(CSR_MCYCLEH,32'h12345679);
            write_csr(CSR_MCYCLEH,32'hffffffff);
            write_csr(CSR_MCYCLE,32'hffffffff);
            @(posedge clk);
            #1;
            read_check(CSR_MCYCLE,0);
            read_check(CSR_MCYCLEH,0);
            // A low-half write on the edge where MCYCLE would carry replaces that
            // increment, so MCYCLEH keeps its value.
            write_csr(CSR_MCYCLEH,32'h00abcdef);
            write_csr(CSR_MCYCLE,32'hffffffff);
            write_csr(CSR_MCYCLE,32'h00001234);
            read_check(CSR_MCYCLE,32'h00001234);
            read_check(CSR_MCYCLEH,32'h00abcdef);
            // Retirement is externally supplied: check single-event increments, carry
            // and wrap separately from the free-running cycle counter.
            write_csr(CSR_MINSTRET,10);
            read_check(CSR_MINSTRET,10);
            @(negedge clk);
            bus.retired=1;
            @(posedge clk);
            #1;
            bus.retired=0;
            read_check(CSR_MINSTRET,11);
            write_csr(CSR_MINSTRETH,32'h12345678);
            write_csr(CSR_MINSTRET,32'hffffffff);
            @(negedge clk);
            #1;
            bus.retired=1;
            @(posedge clk);
            #1;
            bus.retired=0;
            read_check(CSR_MINSTRET,0);
            read_check(CSR_MINSTRETH,32'h12345679);
            write_csr(CSR_MINSTRETH,32'hffffffff);
            write_csr(CSR_MINSTRET,32'hffffffff);
            @(negedge clk);
            #1;
            bus.retired=1;
            @(posedge clk);
            #1;
            bus.retired=0;
            read_check(CSR_MINSTRET,0);
            read_check(CSR_MINSTRETH,0);
            // A retiring MINSTRET write at the low half's carry replaces the
            // retirement increment, so MINSTRETH keeps its value.
            write_csr(CSR_MINSTRETH, 32'h00fedcba);
            write_csr(CSR_MINSTRET, 32'hffffffff);
            write_csr(CSR_MINSTRET, 32'd3, 1'b1);
            read_check(CSR_MINSTRET, 32'd3);
            read_check(CSR_MINSTRETH, 32'h00fedcba);
            // The user aliases INSTRET (0xC02) and INSTRETH (0xC82) read the
            // low and high halves while they differ.
            read_check(12'hC02, 32'd3);
            read_check(12'hC82, 32'h00fedcba);
            write_csr(CSR_MINSTRETH, 32'd0);
            // A counter writer suppresses its own event. A later WB MRET counts
            // once through the same retirement input, including low-half carry.
            write_csr(CSR_MINSTRET, 32'd7, 1'b1);
            @(negedge clk);
            #1;
            bus.retired = 1'b1;
            bus.mret = 1'b1;
            @(posedge clk);
            #1;
            bus.retired = 1'b0;
            bus.mret = 1'b0;
            read_check(CSR_MINSTRET, 32'd8);
            read_check(CSR_MINSTRETH, 32'd0);
            write_csr(CSR_MINSTRET, 32'hffffffff);
            write_csr(CSR_MINSTRETH, 32'd9, 1'b1);
            @(negedge clk);
            #1;
            bus.retired = 1'b1;
            bus.mret = 1'b1;
            @(posedge clk);
            #1;
            bus.retired = 1'b0;
            bus.mret = 1'b0;
            read_check(CSR_MINSTRET, 32'd0);
            read_check(CSR_MINSTRETH, 32'd10);
            check_interrupt_summary();
            // A record keeps the first LINE; a second loss while VALID is set
            // adds OVERFLOW. Clearing leaves LINE.
            write_csr(CSR_MWBERR, '0);
            lose_line(32'h4000_2040);
            read_check(CSR_MWBERR, 32'h4000_2041);
            lose_line(32'h4000_3080);
            read_check(CSR_MWBERR, 32'h4000_2043);
            write_csr(CSR_MWBERR, '0);
            read_check(CSR_MWBERR, 32'h4000_2040);
            // A loss on the edge that releases a deferred record adds OVERFLOW
            // to that record; the next record after a clear starts fresh.
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b1;
            bus.writeback_error = 1'b1;
            bus.writeback_error_line = 32'h4000_5100;
            @(posedge clk);
            #1;
            bus.writeback_error = 1'b0;
            read_check(CSR_MWBERR, 32'h4000_2040);
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b0;
            bus.writeback_error = 1'b1;
            bus.writeback_error_line = 32'h4000_6200;
            @(posedge clk);
            #1;
            bus.writeback_error = 1'b0;
            read_check(CSR_MWBERR, 32'h4000_5103);
            write_csr(CSR_MWBERR, '0);
            lose_line(32'h4000_7300);
            read_check(CSR_MWBERR, 32'h4000_7301);
            write_csr(CSR_MWBERR, '0);
            // One loss deferred across a multi-edge hold, released with no
            // further loss and VALID clear, records VALID without OVERFLOW.
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b1;
            bus.writeback_error = 1'b1;
            bus.writeback_error_line = 32'h4000_8400;
            @(posedge clk);
            #1;
            bus.writeback_error = 1'b0;
            repeat (2) begin
                @(posedge clk);
            end
            #1;
            read_check(CSR_MWBERR, 32'h4000_7300);
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b0;
            @(posedge clk);
            #1;
            read_check(CSR_MWBERR, 32'h4000_8401);
            // A deferred loss released while VALID is set is a second loss:
            // OVERFLOW sets and LINE keeps the first record.
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b1;
            bus.writeback_error = 1'b1;
            bus.writeback_error_line = 32'h4000_9500;
            @(posedge clk);
            #1;
            bus.writeback_error = 1'b0;
            @(negedge clk);
            #1;
            bus.writeback_error_hold = 1'b0;
            @(posedge clk);
            #1;
            read_check(CSR_MWBERR, 32'h4000_8403);
            write_csr(CSR_MWBERR, '0);
            check_write_decode();
            // The low half stays at its last value while mcycle_hold is high.
            write_csr(CSR_MCYCLEH, 32'h7);
            write_csr(CSR_MCYCLE, 32'hffffffff);
            bus.mcycle_hold = 1'b1;
            repeat (3) begin
                @(posedge clk);
            end
            #1;
            read_check(CSR_MCYCLE, 32'hffffffff);
            read_check(CSR_MCYCLEH, 32'h7);
            bus.mcycle_hold = 1'b0;
            @(posedge clk);
            #1;
            read_check(CSR_MCYCLE, '0);
            read_check(CSR_MCYCLEH, 32'h8);
            $display("CSR_CASE|complete|Base CSR read/write, WARL, counter carry/wrap, retirement, 512 interrupt combinations, write decode");
            done = 1'b1;
        end
