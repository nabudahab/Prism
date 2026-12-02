// Edge interrupts, one trial per SYNCHRONIZE_INPUT value. Pin 0 selects rising
// edges, pin 1 falling edges and pin 2 both. Pin 3 reads its driven pad level
// while output-enabled. Pin 4 changes during continuous bus traffic. Finally all
// eight pins change on one clock. EDGE_DELAY includes the edge register and any
// input synchronizer stages.
// Run: make sim source/soc/peripherals/gpio/component.toml BENCH=gpio_tb

        for (genvar sync = 0; sync < 2; sync++) begin : trial
            localparam int EDGE_DELAY = sync ? 3 : 1;
            // Register offsets from gpio.sv's register table.
            localparam logic [5:0] IRQ_ENABLE = 6'h18;
            localparam logic [5:0] IRQ_PENDING = 6'h1c;
            localparam logic [5:0] IRQ_RISE = 6'h20;
            localparam logic [5:0] IRQ_FALL = 6'h24;
            localparam logic [5:0] INPUT = 6'h00;
            localparam logic [5:0] OUTPUT = 6'h04;
            localparam logic [5:0] OUTPUT_ENABLE = 6'h08;

            logic clk = 0;
            always #5 begin
                clk = ~clk;
            end
            mmio_if bus();
            logic [7:0] external_pins = 8'h00;
            wire [7:0] gpio_in;
            wire [7:0] gpio_out;
            wire [7:0] gpio_oe;
            wire irq;
            bit case_done = 0;
            bit input_seen; // a busy-bus INPUT read returned the changed pins
            assign gpio_in = (gpio_out & gpio_oe) | (external_pins & ~gpio_oe);
            gpio #(.SYNCHRONIZE_INPUT(sync)) dut (.*);
            assign edge_irq.trial[sync].bus.clk = clk;
            assign done[1 + sync] = case_done;

            // Drive one access to the register at offset; it completes on the
            // next rising clock edge.
            task automatic present(input logic write, input logic [5:0] offset, input logic [7:0] value);
                edge_irq.trial[sync].bus.valid = 1;
                edge_irq.trial[sync].bus.write = write;
                edge_irq.trial[sync].bus.address = 32'h40010000 + 32'({offset[5:3], 3'b000});
                edge_irq.trial[sync].bus.write_data = offset[2] ? {24'b0, value, 32'b0} : {56'b0, value};
                edge_irq.trial[sync].bus.byte_enable = offset[2] ? 8'hf0 : 8'h0f;
            endtask

            // One completed access; a read checks the register's byte 0.
            task automatic access(input logic write, input logic [5:0] offset, input logic [7:0] value);
                @(negedge clk);
                present(write, offset, value);
                #1;
                assert(edge_irq.trial[sync].bus.ready && !edge_irq.trial[sync].bus.error)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: error @%h", sync, offset);
                if (!write) begin
                    assert((offset[2] ? edge_irq.trial[sync].bus.read_data[39:32] : edge_irq.trial[sync].bus.read_data[7:0]) == value)
                        else $fatal(1, "SYNCHRONIZE_INPUT=%0d: @%h read %h expected %h", sync, offset,
                                    offset[2] ? edge_irq.trial[sync].bus.read_data[39:32] : edge_irq.trial[sync].bus.read_data[7:0], value);
                end
                @(negedge clk);
                edge_irq.trial[sync].bus.valid = 0;
            endtask

            // Change the pins and wait until their edges are captured.
            task automatic drive(input logic [7:0] value);
                @(negedge clk);
                external_pins = value;
                repeat (EDGE_DELAY + 1) begin
                    @(negedge clk);
                end
            endtask

            initial begin
                edge_irq.trial[sync].bus.n_rst = 0;
                edge_irq.trial[sync].bus.valid = 0;
                edge_irq.trial[sync].bus.write = 0;
                edge_irq.trial[sync].bus.address = 0;
                edge_irq.trial[sync].bus.write_data = 0;
                edge_irq.trial[sync].bus.byte_enable = 0;
                repeat (3) begin
                    @(negedge clk);
                end
                edge_irq.trial[sync].bus.n_rst = 1;
                repeat (3) begin
                    @(negedge clk);
                end

                access(1, IRQ_RISE, 8'h05);
                access(1, IRQ_FALL, 8'h06);
                access(0, IRQ_RISE, 8'h05);
                access(0, IRQ_FALL, 8'h06);

                // Pins 0 and 1 rise; only pin 0 selects rising edges.
                drive(8'h03);
                access(0, IRQ_PENDING, 8'h01);
                assert(!irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: irq while IRQ_ENABLE is zero", sync);

                // Pins 0 and 1 fall; pin 1 selects falling edges.
                drive(8'h00);
                access(0, IRQ_PENDING, 8'h03);
                access(1, IRQ_ENABLE, 8'h02);
                assert(irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: enabled pending pin 1 left irq low", sync);
                access(1, IRQ_PENDING, 8'h02);
                access(0, IRQ_PENDING, 8'h01);
                assert(!irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: W1C left irq high", sync);

                // Pin 2 selects both edges: each one sets its pending bit again.
                drive(8'h04);
                access(0, IRQ_PENDING, 8'h05);
                access(1, IRQ_PENDING, 8'h04);
                access(0, IRQ_PENDING, 8'h01);
                drive(8'h00);
                access(0, IRQ_PENDING, 8'h05);

                // Pin 0 is pending and enabled. Its next rising edge is captured on
                // the same clock edge that completes a W1C of pin 0; the edge wins.
                access(1, IRQ_ENABLE, 8'h01);
                @(negedge clk);
                external_pins = 8'h01;
                repeat (EDGE_DELAY - 1) begin
                    @(negedge clk);
                end
                present(1, IRQ_PENDING, 8'h01);
                @(negedge clk);
                edge_irq.trial[sync].bus.valid = 0;
                assert(irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: W1C beat a same-edge rising edge", sync);
                access(1, IRQ_PENDING, 8'h01);
                assert(!irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: W1C of pin 0 left irq high", sync);

                // Reset clears selections, enables and pending edges; pin 0 stays
                // high across it without a selected edge.
                access(1, IRQ_ENABLE, 8'h04);
                assert(irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: pending pin 2 left irq low", sync);
                edge_irq.trial[sync].bus.n_rst = 0;
                #1;
                assert(!irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: irq survived reset", sync);
                @(negedge clk);
                edge_irq.trial[sync].bus.n_rst = 1;
                repeat (EDGE_DELAY + 1) begin
                    @(negedge clk);
                end
                access(0, IRQ_ENABLE, 8'h00);
                access(0, IRQ_PENDING, 8'h00);
                access(0, IRQ_RISE, 8'h00);
                access(0, IRQ_FALL, 8'h00);

                // Selecting an edge on a settled level detects nothing: pin 0
                // has been high and pin 3 low since before the selections.
                access(1, IRQ_RISE, 8'h01);
                access(1, IRQ_FALL, 8'h08);
                repeat (EDGE_DELAY + 1) begin
                    @(negedge clk);
                end
                access(0, IRQ_PENDING, 8'h00);

                // Drive both output levels on pin 3 and sample them through the pad.
                access(1, IRQ_RISE, 8'h09);
                access(1, OUTPUT_ENABLE, 8'h08);
                for (int level = 1; level >= 0; level--) begin
                    access(1, OUTPUT, 8'(level << 3));
                    repeat (EDGE_DELAY) begin
                        @(negedge clk);
                    end
                    access(0, IRQ_PENDING, 8'h08);
                    access(1, IRQ_PENDING, 8'h08);
                end
                access(1, OUTPUT_ENABLE, 8'h00);

                // Legal accesses on every clock, alternating INPUT reads and
                // OUTPUT writes, do not hold the input sample: INPUT shows pin
                // 4's rise and IRQ_PENDING captures it while the bus stays busy.
                access(1, IRQ_RISE, 8'h10);
                @(negedge clk);
                external_pins = 8'h11;
                input_seen = 0;
                for (int beat = 0; beat < 2 * (EDGE_DELAY + 1); beat++) begin
                    present(beat[0], beat[0] ? OUTPUT : INPUT, 8'(beat));
                    #1;
                    assert(edge_irq.trial[sync].bus.ready && !edge_irq.trial[sync].bus.error)
                        else $fatal(1, "SYNCHRONIZE_INPUT=%0d: error on busy-bus beat %0d", sync, beat);
                    if (!beat[0] && edge_irq.trial[sync].bus.read_data[7:0] == 8'h11) begin
                        input_seen = 1;
                    end
                    @(negedge clk);
                end
                edge_irq.trial[sync].bus.valid = 0;
                assert(input_seen)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: INPUT held while the bus was busy", sync);
                access(0, IRQ_PENDING, 8'h10);
                access(0, INPUT, 8'h11);

                // All eight pins change on one clock: pins 0 and 4 fall and the
                // others rise. Each change is selected, so every bit becomes
                // pending together, and pin 7 alone raises irq. The return
                // change reverses every direction and selects none.
                access(1, IRQ_PENDING, 8'hff);
                access(1, IRQ_RISE, 8'hee);
                access(1, IRQ_FALL, 8'h11);
                drive(8'hee);
                access(0, IRQ_PENDING, 8'hff);
                access(1, IRQ_ENABLE, 8'h80);
                assert(irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: pending pin 7 left irq low", sync);
                access(1, IRQ_PENDING, 8'hff);
                assert(!irq)
                    else $fatal(1, "SYNCHRONIZE_INPUT=%0d: W1C of every pin left irq high", sync);
                drive(8'h11);
                access(0, IRQ_PENDING, 8'h00);
                case_done = 1;
            end
        end
