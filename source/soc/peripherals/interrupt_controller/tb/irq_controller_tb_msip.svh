// A register host drives controllers with 1, 2, 9 and 32 harts. Check software-interrupt
// bits, byte enables, absent harts, external claims and reset.
// Run: make sim source/soc/peripherals/interrupt_controller/component.toml BENCH=irq_controller_tb

        // 1/2 exercise scalar and dual routing; 9 crosses a byte; 32 fills MSIP.
        localparam int HARTS = trial == 0 ? 1 : trial == 1 ? 2 : trial == 2 ? 9 : 32;
        localparam logic [31:0] MASK = 32'hffffffff >> (32 - HARTS);
        localparam logic [31:0] BASE = memory_map_pkg::IRQ_BASE;
        logic clk = 0;
        logic n_rst = 0;
        logic [31:0] sources = 0;
        logic irq;
        logic [HARTS-1:0] software_irq;
        mmio_if bus();
        assign irq_controller_tb.cases[trial].bus.clk = clk;
        assign irq_controller_tb.cases[trial].bus.n_rst = n_rst;
        always #5 begin
            clk = !clk;
        end
        irq_controller #(.NUM_HARTS(HARTS)) dut (
            .bus(bus), .sources(sources), .external_irq(irq), .software_irq(software_irq)
        );

        task automatic access(input bit write, input int offset,
                input logic [31:0] value, input logic [3:0] bytes,
                input bit error, input logic [31:0] expected);
            @(negedge clk);
            irq_controller_tb.cases[trial].bus.valid = 1;
            irq_controller_tb.cases[trial].bus.write = write;
            irq_controller_tb.cases[trial].bus.address = BASE + 32'(offset & ~7);
            irq_controller_tb.cases[trial].bus.byte_enable = offset[2] ? {bytes, 4'b0} : {4'b0, bytes};
            irq_controller_tb.cases[trial].bus.write_data = offset[2] ? {value, 32'b0} : {32'b0, value};
            #1;
            assert (irq_controller_tb.cases[trial].bus.ready && irq_controller_tb.cases[trial].bus.error == error)
            else begin
                $fatal(1, "HARTS=%0d offset=%x write=%b error=%b expected=%b", HARTS, offset, write, irq_controller_tb.cases[trial].bus.error, error);
            end
            if (!write && !error) begin
                assert ((offset[2] ? irq_controller_tb.cases[trial].bus.read_data[63:32] : irq_controller_tb.cases[trial].bus.read_data[31:0]) == expected)
                else begin
                    $fatal(1, "HARTS=%0d offset=%x data=%x expected=%x", HARTS, offset, irq_controller_tb.cases[trial].bus.read_data, expected);
                end
            end
            @(posedge clk);
            #1;
            @(negedge clk);
            irq_controller_tb.cases[trial].bus.valid = 0;
        endtask

        initial begin
            irq_controller_tb.cases[trial].bus.valid = 0;
            irq_controller_tb.cases[trial].bus.write = 0;
            irq_controller_tb.cases[trial].bus.address = 0;
            irq_controller_tb.cases[trial].bus.byte_enable = 0;
            irq_controller_tb.cases[trial].bus.write_data = 0;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1;
            access(0, 'h1c, 0, 4'hf, 0, 0);
            access(1, 'h20, 32'hffffffff, 4'hf, 0, 0);
            access(0, 'h1c, 0, 4'hf, 0, MASK);
            assert (32'(software_irq) == MASK && !irq)
            else begin
                $fatal(1, "MSIP must drive only per-hart software levels");
            end
            access(0, 'h20, 0, 4'hf, 0, MASK);
            access(0, 'h24, 0, 4'hf, 0, MASK);
            access(1, 'h1c, 0, 4'hf, 1, 0);
            access(0, 'h1c, 0, 4'hf, 0, MASK);
            for (int byte_index = 0; byte_index < 4; byte_index++) begin
                access(1, 'h24, 32'hffffffff, 4'(1 << byte_index), 0, 0);
                access(0, 'h1c, 0, 4'hf, 0, MASK & (32'hffffffff << (8 * (byte_index + 1))));
            end
            for (int byte_index = 0; byte_index < 4; byte_index++) begin
                access(1, 'h20, 32'hffffffff, 4'(1 << byte_index), 0, 0);
                access(0, 'h1c, 0, 4'hf, 0, MASK & (32'hffffffff >> (8 * (3 - byte_index))));
            end
            access(1, 'h24, 32'hffffffff, 4'hf, 0, 0);
            access(1, 'h20, ~MASK, 4'hf, 0, 0);
            access(0, 'h1c, 0, 4'hf, 0, 0);
            access(1, 'h20, 1, 4'hf, 0, 0);
            access(1, 'h20, 1, 4'hf, 0, 0);
            access(0, 'h1c, 0, 4'hf, 0, 1);
            access(1, 'h24, ~32'b1, 4'hf, 0, 0);
            access(0, 'h1c, 0, 4'hf, 0, 1);
            access(1, 'h24, 1, 4'hf, 0, 0);
            for (int offset = 'h28; offset < 'h100; offset += 4) begin
                access(0, offset, 0, 4'hf, 1, 0);
                access(1, offset, 32'hffffffff, 4'hf, 1, 0);
            end
            access(0, 'h180, 0, 4'hf, 1, 0);
            access(1, 'h20, 1, 0, 1, 0);
            access(0, 'h1c, 0, 4'hf, 0, 0);

            sources = 1;
            access(1, 'h0c, 1, 4'hf, 0, 0);
            @(posedge clk);
            #1;
            assert (irq)
            else begin
                $fatal(1, "Enabled external source");
            end
            access(0, 'h18, 0, 4'hf, 0, 1);
            access(0, 'h08, 0, 4'hf, 0, 0);
            access(1, 'h18, 1, 4'hf, 0, 0);
            access(1, 'h20, 32'hffffffff, 4'hf, 0, 0);
            n_rst = 0;
            #1;
            assert (software_irq == 0 && !irq)
            else begin
                $fatal(1, "Reset must clear MSIP and external enables");
            end
            @(negedge clk);
            n_rst = 1;
            access(0, 'h1c, 0, 4'hf, 0, 0);
            $display("PASS irq_controller NUM_HARTS=%0d: MSIP set/clear/RO/bytes/mask/reset/errors and external claim", HARTS);
            done[trial] = 1;
        end
