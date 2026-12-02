`include "mmio_if.vh"
`include "memory_map_pkg.vh"

// timer alone at BASE_ADDRESS, driven as an mmio_if host on a 100 MHz clock.
// timer_tb runs two trials concurrently, each with its own clock, bus and timer:
// default_base: BASE_ADDRESS = memory_map_pkg::TIMER_BASE, the generated map's timer base.
// relocated_base: BASE_ADDRESS = 0x40001808, 0x808 into the supplied map's 4-KiB timer region.
// Each trial checks the reset state and reset-time IRQ, every byte lane of
// MTIME and MTIMECMP, that an MTIME write suppresses that cycle's increment,
// that reads, idle cycles and error beats leave the count running, error
// responses, the IRQ level at and beyond equality with unsigned compare,
// 64-bit wrap and high words that decide against the low words, and
// asynchronous reset with a write pending.
// Run: make sim source/soc/peripherals/timer/component.toml BENCH=timer_tb
module timer_trial #(
    parameter logic [31:0] BASE_ADDRESS = memory_map_pkg::TIMER_BASE
) (
    output logic done = 1'b0 // every check passed
);
    logic clk = 0;
    always #5 clk = ~clk;
    mmio_if bus();
    logic timer_irq;
    timer #(.BASE_ADDRESS(BASE_ADDRESS)) dut(.bus(bus), .timer_irq(timer_irq));
    assign bus.clk = clk;

    // Each call presents exactly one beat. Consecutive calls may keep valid
    // asserted: every rising edge must still perform a distinct transaction.
    task automatic beat(input logic valid,
        input logic write,
        input logic [31:0] address,
        input logic [63:0] data,
        input logic [7:0] lanes,
        input logic expected_error,
        output logic [63:0] observed);
        @(negedge clk);
        bus.valid = valid;
        bus.write = write;
        bus.address = address;
        bus.write_data = data;
        bus.byte_enable = lanes;
        #1;
        assert(bus.ready && bus.error == expected_error)
            else $fatal(1, "response mismatch @%h mask=%h", address, lanes);
        observed = bus.read_data;
        @(posedge clk);
        #1;
    endtask

    task automatic put(input logic [31:0] offset,
        input logic [63:0] data,
        input logic [7:0] lanes = 8'hff);
        logic [63:0] ignored;
        beat(1, 1, BASE_ADDRESS + offset, data, lanes, 0, ignored);
    endtask

    task automatic get(input logic [31:0] offset,
        input logic [63:0] expected,
        input logic [7:0] lanes = 8'hff);
        logic [63:0] observed;
        beat(1, 0, BASE_ADDRESS + offset, 0, lanes, 0, observed);
        assert(observed == expected)
            else $fatal(1, "read +%h: got %h expected %h", offset, observed, expected);
    endtask

    logic [63:0] ignored,
    expected,
    lane_mask;
    localparam logic [63:0] PATTERN = 64'h1122334455667788;
    initial begin
        bus.n_rst = 0;
        bus.valid = 0;
        bus.write = 0;
        bus.address = BASE_ADDRESS;
        bus.write_data = 0;
        bus.byte_enable = 8'hff;
        repeat (2) begin
            @(negedge clk);
        end

        #1;
        assert(bus.read_data == 0 && !timer_irq)
            else $fatal(1, "reset state");
        bus.address = BASE_ADDRESS + 8;
        #1;
        assert(bus.read_data == 0)
            else $fatal(1, "compare reset");
        bus.n_rst = 1;
        @(posedge clk);
        #1;
        assert(timer_irq)
            else $fatal(1, "zero comparison after reset");
        put(8, '1);
        assert(!timer_irq)
            else $fatal(1, "future compare did not clear IRQ");

        // Each byte can be written independently, including upper beat lanes.
        // mtime writes suppress increment; disabled lanes retain their old byte.
        for (int reg_index = 0; reg_index < 2; reg_index++) begin
            for (int lane = 0; lane < 8; lane++) begin
                lane_mask = 64'hff << (8*lane);
                expected = (PATTERN & ~lane_mask) | (64'hab << (8*lane));
                put(32'(8*reg_index), PATTERN);
                put(32'(8*reg_index), 64'hab << (8*lane), 8'(1 << lane));
                get(32'(8*reg_index), expected, 8'(1 << lane));
            end
            // Halfword, upper/lower RV32 word and sparse cross-half masks.
            put(32'(8*reg_index), PATTERN);
            put(32'(8*reg_index), 64'h00000000babe0000, 8'h0c);
            get(32'(8*reg_index), 64'h11223344babe7788);
            put(32'(8*reg_index), 64'haabbccdd00000000, 8'hf0);
            // MTIME advanced once during the read before the upper-word write,
            // and that write kept the advanced low word. MTIMECMP does not count.
            get(32'(8*reg_index), reg_index == 0 ? 64'haabbccddbabe7789 : 64'haabbccddbabe7788);
            put(32'(8*reg_index), 64'h00000000deadbeef, 8'h0f);
            get(32'(8*reg_index), 64'haabbccdddeadbeef);
            put(32'(8*reg_index), PATTERN);
            put(32'(8*reg_index), '1, 8'h81);
            get(32'(8*reg_index), 64'hff223344556677ff);
        end

        // Reads, idle cycles and invalid requests must not stop the timebase.
        put(8, '1);
        put(0, 100);
        beat(0, 1, BASE_ADDRESS, '1, 8'hff, 0, ignored);
        get(0, 101);
        get(0, 102, 8'hf0);
        beat(1, 1, BASE_ADDRESS, '1, 0, 1, ignored);
        get(0, 104);
        beat(1, 1, BASE_ADDRESS + 4, '1, 8'hf0, 1, ignored);
        get(0, 106);
        beat(1, 1, BASE_ADDRESS + 16, '1, 8'hff, 1, ignored);
        get(0, 108);
        beat(1, 1, BASE_ADDRESS + 4096, '1, 8'hff, 1, ignored);
        get(0, 110);
        beat(1, 1, BASE_ADDRESS + 8, 0, 0, 1, ignored);
        get(8, '1);
        beat(1, 0, BASE_ADDRESS + 12, 0, 8'hf0, 1, ignored);
        assert(ignored == 0)
            else $fatal(1, "invalid read data");
        beat(1, 0, BASE_ADDRESS, 0, 0, 1, ignored);

        // Write priority must also prevent a low-byte carry on a partial write.
        put(0, 64'hff);
        put(0, 64'haa00000000000000, 8'h80);
        get(0, 64'haa000000000000ff);
        get(0, 64'haa00000000000100);
        put(0, 64'hffffffff);
        get(0, 64'hffffffff);
        get(0, 64'h100000000);

        // IRQ asserts at equality, stays high beyond equality without reload,
        // and clears when software moves the deadline ahead of the counter.
        put(8, 12);
        put(0, 10);
        assert(!timer_irq)
            else $fatal(1, "early IRQ");
        get(0, 10);
        assert(!timer_irq)
            else $fatal(1, "early IRQ at 11");
        get(0, 11);
        assert(timer_irq)
            else $fatal(1, "missing equality IRQ");
        get(0, 12);
        get(0, 13);
        assert(timer_irq)
            else $fatal(1, "IRQ was a pulse");
        put(8, 100);
        assert(!timer_irq)
            else $fatal(1, "IRQ did not clear");
        get(0, 15);

        // Exercise unsigned comparison across bit 63 and natural 64-bit wrap.
        put(8, 64'h8000000000000000);
        put(0, 64'h7fffffffffffffff);
        assert(!timer_irq)
            else $fatal(1, "signed comparison");
        get(0, 64'h7fffffffffffffff);
        assert(timer_irq)
            else $fatal(1, "high-bit equality");
        put(8, '1);
        put(0, '1);
        assert(timer_irq)
            else $fatal(1, "maximum equality");
        get(0, '1);
        assert(!timer_irq)
            else $fatal(1, "wrap comparison");
        get(0, 0);

        // The comparison spans all 64 bits: a higher MTIME_HIGH wins over a lower
        // MTIME_LOW, and a lower MTIME_HIGH loses to a higher MTIME_LOW.
        put(8, 64'h00000001_fffffff0);
        put(0, 64'h00000002_00000000);
        assert(timer_irq)
            else $fatal(1, "higher MTIME_HIGH with lower MTIME_LOW");
        put(0, 64'h00000000_fffffffe);
        assert(!timer_irq)
            else $fatal(1, "lower MTIME_HIGH with higher MTIME_LOW");
        put(8, 64'h00000001_00000005);
        put(0, 64'h00000002_00000001);
        assert(timer_irq)
            else $fatal(1, "higher MTIME_HIGH with lower MTIME_LOW, no carry");

        // Assert reset between edges with an otherwise valid write pending.
        @(negedge clk);
        bus.valid = 1;
        bus.write = 1;
        bus.address = BASE_ADDRESS + 8;
        bus.write_data = '1;
        bus.byte_enable = 8'hff;
        #1;
        bus.n_rst = 0;
        #1;
        assert(bus.read_data == 0 && !timer_irq)
            else $fatal(1, "asynchronous reset");
        bus.address = BASE_ADDRESS;
        #1;
        assert(bus.read_data == 0)
            else $fatal(1, "counter reset");
        $display("PASS: timer lanes, ticking, errors, compare level, wrap and reset @%h", BASE_ADDRESS);
        done = 1'b1;
    end
endmodule

// Each register host checks timer readback and IRQ timing at its default or relocated base.
// Run: make sim source/soc/peripherals/timer/component.toml BENCH=timer_tb
module timer_tb;
    // Base trials, one timer_trial each.
    localparam logic [31:0] BASES [2] = '{
        // default_base: the MMIO fixture checks counter, compare and interrupt timing at the
        // default timer base.
        memory_map_pkg::TIMER_BASE,
        // relocated_base: the timer register and interrupt checks use a register window
        // starting at 0x40001808.
        32'h40001808
    };
    wire [1:0] done;

    for (genvar base_index = 0; base_index < 2; base_index++) begin : bases
        timer_trial #(.BASE_ADDRESS(BASES[base_index])) trial(.done(done[base_index]));
    end

    initial begin
        wait (&done);
        $display("PASS: timer_tb default and relocated BASE_ADDRESS trials");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "timer test timeout");
    end
endmodule
