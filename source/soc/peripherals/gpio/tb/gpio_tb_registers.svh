// gpio_in held at 0x96: register lanes, SET/CLEAR/TOGGLE writes and alias
// reads, byte-0 updates, error responses that leave state unchanged, and asynchronous reset.
// Run: make sim source/soc/peripherals/gpio/component.toml BENCH=gpio_tb

        logic clk = 0;
        always #5 begin
            clk = ~clk;
        end
        mmio_if bus();
        logic [7:0] gpio_in = 8'h96;
        wire [7:0] gpio_out;
        wire [7:0] gpio_oe;
        wire irq;
        bit case_done = 0;
        gpio dut (.*);
        assign registers.bus.clk = clk;
        assign done[0] = case_done;

        task automatic access(input logic write,
            input logic [31:0] address,
            input logic [63:0] data,
            input logic [7:0] lanes,
            input logic error_expected,
            input logic [63:0] expected);
            @(negedge clk);
            registers.bus.valid = 1;
            registers.bus.write = write;
            registers.bus.address = address;
            registers.bus.write_data = data;
            registers.bus.byte_enable = lanes;
            #1;
            assert(registers.bus.ready && registers.bus.error == error_expected)
                else $fatal(1, "bad response @%h", address);
            if (!write && !error_expected) begin
                assert(registers.bus.read_data == expected)
                    else $fatal(1, "read @%h got %h expected %h", address, registers.bus.read_data, expected);
            end
            @(negedge clk);
            registers.bus.valid = 0;
        endtask

        initial begin
            registers.bus.n_rst = 0;
            registers.bus.valid = 0;
            registers.bus.write = 0;
            registers.bus.address = 0;
            registers.bus.write_data = 0;
            registers.bus.byte_enable = 0;
            repeat (3) begin
                @(negedge clk);
            end

            assert(gpio_oe == 0 && gpio_out == 0)
                else $fatal(1, "reset GPIO");
            registers.bus.n_rst = 1;
            repeat (3) begin
                @(negedge clk);
            end

            // Arguments: write, beat address, data, byte_enable, error expected, read
            // data expected. 0x40010000 is GPIO_A; byte_enable[7:4] selects the
            // register at +4 in the same beat (OUTPUT at 0x00, SET at 0x08).
            access(0, 'h40010000, 0, 'h0f, 0, 'h96); // INPUT
            access(1, 'h40010000, 64'h000000a5_00000000, 'hf0, 0, 0); // OUTPUT = 0xa5
            access(0, 'h40010000, 0, 'hf0, 0, 64'h000000a5_00000000);
            access(1, 'h40010008, 'h3c, 'h01, 0, 0); // OUTPUT_ENABLE = 0x3c
            assert(gpio_oe == 'h3c)
                else $fatal(1, "OE write");
            access(1, 'h40010008, 64'h0000000a_00000000, 'h10, 0, 0); // SET 0x0a: OUTPUT = 0xaf
            access(1, 'h40010010, 'h05, 'h0f, 0, 0); // CLEAR 0x05: OUTPUT = 0xaa
            access(1, 'h40010010, 64'h000000f0_00000000, 'hf0, 0, 0); // TOGGLE 0xf0: OUTPUT = 0x5a
            access(0, 'h40010000, 0, 'hf0, 0, 64'h0000005a_00000000);
            // OUTPUT_ENABLE (0x3c) differs from OUTPUT (0x5a), so each alias read
            // shows which latch it returns: SET, CLEAR and TOGGLE return OUTPUT.
            access(0, 'h40010008, 0, 'h0f, 0, 'h3c); // OUTPUT_ENABLE
            access(0, 'h40010008, 0, 'hf0, 0, 64'h0000005a_00000000); // SET
            access(0, 'h40010010, 0, 'h0f, 0, 'h5a); // CLEAR
            access(0, 'h40010010, 0, 'hf0, 0, 64'h0000005a_00000000); // TOGGLE
            access(1, 'h40010000, 64'hffffffff_00000000, 'h20, 0, 0); // OUTPUT byte 1 only: no effect
            assert(gpio_out == 'h5a)
                else $fatal(1, "byte mask ignored");
            access(1, 'h40010000, 0, 'h0f, 1, 0); // INPUT is read only
            access(1, 'h40010000, '1, 'hff, 1, 0); // lanes in both words
            access(1, 'h40010008, '1, 0, 1, 0); // no lanes
            access(1, 'h40010028, '1, 'h0f, 1, 0); // offset 0x28, beyond IRQ_FALL
            access(1, 'h40010040, '1, 'h0f, 1, 0); // next 64-byte block: no alias
            access(1, 'h40011000, '1, 'h0f, 1, 0); // inside the gpio_a region, outside the bank
            access(1, 'h40010001, '1, 'h0f, 1, 0); // unaligned beat address
            assert(gpio_out == 'h5a && gpio_oe == 'h3c)
                else $fatal(1, "error changed state");
            registers.bus.n_rst = 0;
            #1;
            assert(gpio_oe == 0 && gpio_out == 0)
                else $fatal(1, "async reset");
            case_done = 1;
        end
