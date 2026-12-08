// Drive 8-, 9- and 10-bit DATA transfers with dividers 1, 2 and 5 and a MISO reply model.
// Check frame timing, lanes and received values.
// Run: make sim source/soc/peripherals/spi/component.toml BENCH=spi_tb

        logic done = 1'b0;
        logic clk=0;
        logic n_rst=0;
        always #5 clk=!clk;
        mmio_if bus();
        logic miso=0;
        logic mosi;
        logic sck;
        logic cs_n;
        logic irq;
        logic [3:0] qspi_dq_out;
        logic [3:0] qspi_dq_oe;
        logic tx_request;
        logic rx_request;
        bit checking=0;
        int expected_bits;
        int sampled_bits;
        int falling_edges;
        int expected_divider;
        int starts=0;
        logic [9:0] expected_tx;
        logic [9:0] reply;
        time last_edge;
        assign frames.bus.clk=clk;
        assign frames.bus.n_rst=n_rst;
        spi dut(.bus(bus),.miso(miso),.mosi(mosi),.sck(sck),.cs_n(cs_n),.irq(irq),
            .qspi_dq_in(4'b0),.qspi_dq_out(qspi_dq_out),.qspi_dq_oe(qspi_dq_oe),
            .tx_request(tx_request),.rx_request(rx_request));

        // DMA request levels follow STATUS: TX while idle, RX while an idle
        // controller holds a completed frame.
        always @(negedge clk) begin
            if(n_rst) begin
                assert(tx_request===!dut.busy && rx_request===(dut.rx_valid && !dut.busy))
                else begin
                    $fatal(1,"SPI DMA request levels tx=%b rx=%b",tx_request,rx_request);
                end
            end
        end

        // Accepted DATA writes, rather than request presentation, start frames.
        always @(posedge clk) begin
            if(n_rst && frames.bus.valid && frames.bus.ready && !frames.bus.error &&
                frames.bus.write && frames.bus.address==TEST_BASE && frames.bus.byte_enable[0]) begin
                assert(checking)
                else begin
                    $fatal(1,"Unexpected frame start");
                end
                starts++;
                last_edge=$time;
            end
        end
        // A half-period is DIVIDER clk cycles of 10 ns.
        always @(posedge sck) begin
            if(n_rst) begin
                assert(checking && !cs_n && sampled_bits<expected_bits)
                else begin
                    $fatal(1,"Unexpected SCK sample/CS");
                end
                assert($time-last_edge==10*expected_divider)
                else begin
                    $fatal(1,"SPI rising-edge half period");
                end
                assert(mosi===expected_tx[expected_bits-1-sampled_bits])
                else begin
                    $fatal(1,"MOSI bit %0d of %0d",sampled_bits,expected_bits);
                end
                sampled_bits++;
                last_edge=$time;
            end
        end
        always @(negedge sck) begin
            if(n_rst && checking) begin
                assert($time-last_edge==10*expected_divider)
                else begin
                    $fatal(1,"SPI falling-edge half period");
                end
                falling_edges++;
                assert(falling_edges<=expected_bits)
                else begin
                    $fatal(1,"Extra SPI bit");
                end
                if(sampled_bits<expected_bits) begin
                    miso=reply[expected_bits-1-sampled_bits];
                end
                else begin
                    miso=0;
                end
                last_edge=$time;
            end
        end

        `define SPI_TRIAL_BUS frames.bus
        `include "spi_trial_access.svh"
        `undef SPI_TRIAL_BUS
        task automatic begin_frame(input int width,
            input logic [9:0] tx,
            input logic [9:0] rx,
            input int divider);
            assert(!checking && !sck)
            else begin
                $fatal(1,"Frame model already active");
            end
            expected_bits=width;
            expected_tx=tx;
            reply=rx;
            expected_divider=divider;
            sampled_bits=0;
            falling_edges=0;
            miso=rx[width-1];
            checking=1;
        endtask
        task automatic collect_frame(output logic [31:0] got);
            access(0,0,0,got);
            assert(sampled_bits==expected_bits && falling_edges==expected_bits && !sck)
            else begin
                $fatal(1,"Wrong number of SPI clocks: %0d/%0d expected %0d",
                sampled_bits,falling_edges,expected_bits);
            end
            assert(got==({22'b0,reply} & ((32'd1<<expected_bits)-1)))
            else begin
                $fatal(1,"SPI RX %x for %0d-bit frame",got,expected_bits);
            end
            assert(!irq)
            else begin
                $fatal(1,"DATA read did not acknowledge completion");
            end
            checking=0;
        endtask

        initial begin
            logic [31:0] got;
            logic [63:0] beat;
            logic [9:0] tx_patterns[3]='{10'h3ff,10'h100,10'h0a5};
            logic [9:0] rx_patterns[3]='{10'h201,10'h3ff,10'h15a};
            int dividers[3]='{1,2,5};
            int saved_starts;
            frames.bus.valid=0;
            frames.bus.write=0;
            frames.bus.address=0;
            frames.bus.write_data=0;
            frames.bus.byte_enable=0;
            repeat(3) begin
                @(negedge clk);
            end

            n_rst=1;
            access(0,24,0,got);
            assert(got==8)
            else begin
                $fatal(1,"Default frame length");
            end
            access(0,8,0,got);
            assert(got==2 && cs_n && !sck && !irq)
            else begin
                $fatal(1,"Reset SPI state");
            end

            // Distinct TX/RX patterns exercise MSB-first order and zero extension
            // at every supported length and several clock-divider values.
            for(int width=8;width<=10;width++) begin
                access(1,24,32'(width),got);
                foreach(dividers[d]) begin
                    access(1,8,32'(dividers[d]),got);
                    foreach(tx_patterns[p]) begin
                        begin_frame(width,tx_patterns[p],rx_patterns[p],dividers[d]);
                        access(1,0,{22'b0,tx_patterns[p]},got);
                        collect_frame(got);
                        assert(cs_n)
                        else begin
                            $fatal(1,"CS not released after frame");
                        end
                    end
                end
            end

            // CONFIG writes require the low byte; unsupported lengths retain the
            // previous value. Reserved bits read zero and do not obstruct it.
            access(1,24,32'hfffffff9,got);
            access(0,24,0,got);
            assert(got==9)
            else begin
                $fatal(1,"CONFIG reserved bits");
            end
            foreach(dividers[d]) begin
                access(1,24,32'(dividers[d]),got);
                access(0,24,0,got);
                assert(got==9)
                else begin
                    $fatal(1,"Unsupported CONFIG changed length");
                end
            end
            access(1,24,7,got);
            access(1,24,11,got);
            access(1,24,15,got);
            access(1,24,0,got);
            access(1,24,10,got,4'h2);
            access(0,24,0,got);
            assert(got==9)
            else begin
                $fatal(1,"Masked/invalid CONFIG write");
            end

            // Upper-byte-only DATA writes do not start a frame. For 9/10 bits,
            // a low-byte write starts a frame with zero in the missing high bits.
            saved_starts=starts;
            access(1,0,32'h300,got,4'h2);
            assert(starts==saved_starts && cs_n)
            else begin
                $fatal(1,"High-only DATA started frame");
            end
            access(1,8,2,got);
            for(int width=9;width<=10;width++) begin
                access(1,24,32'(width),got);
                begin_frame(width,10'h05a,10'h3a5,2);
                access(1,0,32'h35a,got,4'h1);
                collect_frame(got);
                begin_frame(width,10'h3a6,10'h2d3,2);
                access(1,0,32'hfffffba6,got,4'h3);
                collect_frame(got);
            end

            // Reconfiguration is visible immediately but cannot shorten the live
            // ten-bit frame. Its completed receive word retains all ten bits.
            access(1,8,5,got);
            access(1,24,10,got);
            begin_frame(10,10'h301,10'h2a5,5);
            access(1,0,32'h301,got);
            access(1,24,8,got);
            access(0,24,0,got);
            assert(got==8)
            else begin
                $fatal(1,"Busy CONFIG readback");
            end
            collect_frame(got);
            begin_frame(8,10'h0c3,10'h05a,5);
            access(1,0,32'h3c3,got);
            collect_frame(got);

            // A held DATA write waits for the first frame and starts exactly one
            // successor, using CONFIG as it stands at that second completion edge.
            access(1,24,8,got);
            access(1,8,2,got);
            begin_frame(8,10'h05a,10'h033,2);
            access(1,0,32'h5a,got);
            access(1,24,9,got);
            saved_starts=starts;
            fork
                begin
                    logic [31:0] ignored;
                    access(1,0,32'h1a6,ignored);
                    // From the next clock edge, the fields name a CONFIG write
                    // without valid.
                    frames.bus.address=TEST_BASE+24;
                    frames.bus.byte_enable=8'h0f;
                    frames.bus.write_data=64'd10;
                end
                begin
                    wait(falling_edges==8);
                    @(negedge clk);
                    checking=0;
                    begin_frame(9,10'h1a6,10'h155,2);
                end

            join
            assert(starts==saved_starts+1)
            else begin
                $fatal(1,"Blocked DATA write duplicated");
            end
            access(0,24,0,got);
            assert(got==9)
            else begin
                $fatal(1,"Idle fields wrote CONFIG %0d after a blocked DATA write",got);
            end
            collect_frame(got);

            // Hold CS across different frame lengths, then clear HOLD while busy:
            // the pin must remain asserted until that frame's final falling edge.
            access(1,12,1,got);
            access(1,24,9,got);
            begin_frame(9,10'h155,10'h0aa,2);
            access(1,0,32'h155,got);
            collect_frame(got);
            assert(!cs_n)
            else begin
                $fatal(1,"CS_HOLD lost between frames");
            end
            access(1,24,10,got);
            begin_frame(10,10'h2aa,10'h311,2);
            access(1,0,32'h2aa,got);
            access(1,12,0,got);
            assert(!cs_n)
            else begin
                $fatal(1,"CS released while busy");
            end
            collect_frame(got);
            assert(cs_n)
            else begin
                $fatal(1,"CS_HOLD did not release");
            end

            // At divider=1 the next clock after the last sample completes the
            // frame. A W1C accepted on that edge must lose to that completion.
            access(1,8,1,got);
            access(1,16,1,got);
            begin_frame(10,10'h2d3,10'h3b6,1);
            access(1,0,32'h2d3,got);
            wait(sampled_bits==10);
            access(1,20,1,got);
            access(0,20,0,got);
            assert(got==1 && irq)
            else begin
                $fatal(1,"Completion lost to W1C");
            end
            access(0,0,0,got,4'h2);
            assert(got==32'h3b6 && irq)
            else begin
                $fatal(1,"High-only read consumed RX");
            end
            collect_frame(got);

            // Rejected masks, alignment and offsets cannot alias a DATA/CONFIG
            // operation.
            saved_starts=starts;
            raw_access(1,TEST_BASE,64'h3ff,8'h00,1,beat);
            raw_access(1,TEST_BASE,64'h3ff,8'hff,1,beat);
            raw_access(1,TEST_BASE+24,64'd8,8'hff,1,beat);
            raw_access(1,TEST_BASE+25,64'd8,8'h0f,1,beat);
            access(1,28,8,got,4'hf,1);
            access(1,60,8,got,4'hf,1);
            access(0,24,0,got);
            assert(got==10 && starts==saved_starts)
            else begin
                $fatal(1,"Rejected write changed SPI");
            end

            // Asynchronous reset aborts a frame, drops IRQ/HOLD and restores eight
            // bits. A subsequent transfer must not contain stale high receive bits.
            access(1,12,1,got);
            access(1,8,5,got);
            begin_frame(10,10'h3ff,10'h3ff,5);
            access(1,0,32'h3ff,got);
            wait(sampled_bits==3);
            @(negedge clk);
            checking=0;
            n_rst=0;
            #1;
            assert(cs_n && !sck && !irq)
            else begin
                $fatal(1,"Asynchronous reset pins");
            end
            repeat(2) begin
                @(negedge clk);
            end

            n_rst=1;
            access(0,24,0,got);
            assert(got==8)
            else begin
                $fatal(1,"Reset CONFIG");
            end
            access(0,16,0,got);
            assert(got==0)
            else begin
                $fatal(1,"Reset IRQ enable");
            end
            access(0,0,0,got);
            assert(got==0)
            else begin
                $fatal(1,"Reset RX");
            end
            begin_frame(8,10'h0a5,10'h05a,2);
            access(1,0,32'ha5,got);
            collect_frame(got);

            done = 1'b1;
        end
        initial begin
            repeat(20000) begin
                @(posedge clk);
            end

            if (!done) begin
                $fatal(1,"SPI timeout");
            end
        end
