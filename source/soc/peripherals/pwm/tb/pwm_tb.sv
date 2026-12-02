`include "mmio_if.vh"

// pwm alone at BASE_ADDRESS on a 100-MHz clock, driven as an mmio_if host
// through both beat halves. pwm_tb runs two trials concurrently, each with its
// own clock, bus and pwm:
// default_base: BASE_ADDRESS 0x40050000, the supplied map's PWM base.
// relocated_base: BASE_ADDRESS 0x40050808, 0x808 into the supplied map's 4-KiB PWM region.
// Each trial checks all channels and independent timer periods, prescaling,
// full-scale duty, inverted output, one-clock output latency, frozen group
// commits that leave the running period untouched, busy errors, wrap/W1C
// priority, byte merging, malformed accesses, phase restart and asynchronous reset. A zero staged period blocks
// only an UPDATE that selects its timer, and a one-tick period with a prescaler
// wraps once per prescaled tick. With CHANNEL_ENABLE zero, four timers started
// by one TIMER_ENABLE write with equal periods wrap on the same edges and latch
// every IRQ_PENDING bit. A TIMER3_PERIOD of 0x00010000 passes UPDATE and wraps
// 65536 edges after start. The 32-bit boundary checks force and release timer
// 3's phase, so the 0xffffffff-tick interval itself never elapses.
// Run: make sim source/soc/peripherals/pwm/component.toml BENCH=pwm_tb
module pwm_trial #(
    parameter logic [31:0] BASE_ADDRESS = 32'h40050000
) (
    output logic done = 1'b0 // every check passed
);
    logic clk = 1'b0;
    always #5 clk = ~clk;
    mmio_if bus();
    logic [31:0] pwm_out;
    logic [31:0] pwm_oe;
    logic irq;
    pwm #(.BASE_ADDRESS(BASE_ADDRESS)) dut(.*);
    assign bus.clk = clk;

    task automatic beat(input logic write_access,
        input logic [31:0] address,
        input logic [63:0] data,
        input logic [7:0] lanes,
        input logic expected_error,
        output logic [63:0] result);
        @(negedge clk);
        bus.valid = 1'b1;
        bus.write = write_access;
        bus.address = address;
        bus.write_data = data;
        bus.byte_enable = lanes;
        #1;
        assert(bus.ready && bus.error == expected_error) else begin
            $fatal(1, "MMIO response address=%h lanes=%h error=%b expected=%b", address, lanes, bus.error, expected_error);
        end
        result = bus.read_data;
        @(posedge clk);
        #1;
        bus.valid = 1'b0;
    endtask

    task automatic put(input int offset, input logic [31:0] value,
        input logic [3:0] lanes = 4'hf, input logic expected_error = 1'b0);
        logic [63:0] result;
        beat(1'b1, BASE_ADDRESS + 32'(offset & ~7),
             (offset & 4) != 0 ? {value, 32'b0} : {32'b0, value},
             (offset & 4) != 0 ? {lanes, 4'b0} : {4'b0, lanes}, expected_error, result);
    endtask

    task automatic get(input int offset, input logic [31:0] expected);
        logic [63:0] result;
        beat(1'b0, BASE_ADDRESS + 32'(offset & ~7), 64'b0,
             (offset & 4) != 0 ? 8'hf0 : 8'h0f, 1'b0, result);
        assert(((offset & 4) != 0 ? result[63:32] : result[31:0]) == expected) else begin
            $fatal(1, "Read +%h got %h expected %h", offset, result, expected);
        end
    endtask

    task automatic reset_device;
        @(negedge clk);
        bus.n_rst = 1'b0;
        bus.valid = 1'b0;
        #1;
        assert(pwm_out == 0 && pwm_oe == 0 && !irq) else begin
            $fatal(1, "Reset output state");
        end
        @(negedge clk);
        bus.n_rst = 1'b1;
    endtask

    task automatic configure(input int timer_index, input int period_ticks, input int prescaler = 0);
        put(32'h20 + timer_index*4,
            timer_index == 3 ? 32'(period_ticks) : (32'(period_ticks) << 16) | 32'(prescaler));
    endtask

    task automatic set_duty(input int timer_index, input int channel, input logic [31:0] value);
        if (timer_index == 3) begin
            put(32'h60 + channel*4, value);
        end
        else begin
            put(32'h30 + timer_index*16 + (channel/2)*4,
                channel%2 == 0 ? value : value << 16,
                channel%2 == 0 ? 4'b0011 : 4'b1100);
        end
    endtask

    logic [63:0] result;
    int tick;
    int divider;
    int edges = 0; // rising clk edges since time zero
    int start; // edges when timer 0 started its 32-tick period

    always @(posedge clk) begin
        edges++;
    end

    initial begin
        bus.n_rst = 1'b0;
        bus.valid = 1'b0;
        bus.write = 1'b0;
        bus.address = BASE_ADDRESS;
        bus.write_data = 64'b0;
        bus.byte_enable = 8'h0f;
        reset_device();
        get(0, 0);
        get(8, 0);
        get(16, 0);
        get(28, 0);
        for (int timer_index = 0; timer_index < 4; timer_index++) begin
            get(32'h20 + timer_index*4, timer_index == 3 ? 256 : 256 << 16);
        end

        // Both halfwords of packed configuration/duty words preserve bytes.
        put(0, 32'h11223344);
        put(0, 32'hab0000cd, 4'b1001);
        get(0, 32'hab2233cd);
        put(4, '1);
        get(4, '1);
        put(4, 32'h11223344);
        put(4, 32'hab0000cd, 4'b1001);
        get(4, 32'hab2233cd);
        put(4, 32'h87654321, 4'b0110);
        get(4, 32'hab6543cd);
        for (int offset = 32'h20; offset < 32'h80; offset += 4) begin
            put(offset, 32'hdeadbeef);
            put(offset, 32'h12345678, 4'b1010);
            get(offset, 32'h12ad56ef);
            put(offset, 32'h87654321, 4'b0101);
            get(offset, 32'h12655621);
        end
        put(8, '1);
        get(8, 15);
        put(8, 0, 4'b0010);
        get(8, 15);
        put(16, 1, 4'hf, 1'b1);
        put(20, 1, 4'hf, 1'b1);
        put(32'h80, 1, 4'hf, 1'b1);
        beat(1, BASE_ADDRESS, '1, 8'hff, 1, result);
        beat(1, BASE_ADDRESS, '1, 0, 1, result);
        beat(1, BASE_ADDRESS + 4, '1, 8'hf0, 1, result);
        beat(0, BASE_ADDRESS - 8, 0, 8'h0f, 1, result);
        assert(result == 0) else begin
            $fatal(1, "Error read data");
        end
        get(0, 32'hab2233cd);

        reset_device();
        // Every channel is compared against an independent phase calculation.
        for (int timer_index = 0; timer_index < 4; timer_index++) begin
            configure(timer_index, timer_index+4, timer_index == 3 ? 0 : timer_index);
            for (int channel = 0; channel < 8; channel++) begin
                set_duty(timer_index, channel, 32'(channel));
            end
        end
        put(12, 15);
        get(16, 0);
        put(0, '1);
        put(8, 15);
        assert(pwm_out == 0) else begin
            $fatal(1, "Outputs must stay low on timer start edge");
        end
        @(posedge clk);
        #1;
        for (int cycle = 0; cycle < 420; cycle++) begin
            for (int timer_index = 0; timer_index < 4; timer_index++) begin
                divider = timer_index == 3 ? 1 : timer_index+1;
                tick = (cycle / divider) % (timer_index+4);
                for (int channel = 0; channel < 8; channel++) begin
                    assert(pwm_out[timer_index*8+channel] == (tick < channel)) else begin
                        $fatal(1, "Waveform cycle=%0d timer=%0d channel=%0d", cycle, timer_index, channel);
                    end
                end
            end
            assert(pwm_oe == 32'hffffffff) else begin
                $fatal(1, "Channel mask");
            end
            @(posedge clk);
            #1;
        end
        put(8, 0);
        get(28, 15);
        put(24, 15);
        assert(irq) else begin
            $fatal(1, "Masked wraps must latch");
        end
        put(28, 15);
        assert(!irq && pwm_out == 0 && pwm_oe == 32'hffffffff) else begin
            $fatal(1, "Stopped idle state or W1C");
        end

        reset_device();
        // Natural runs cross the narrow maximum and exercise maximum divider.
        configure(0, 65535);
        set_duty(0, 0, 65535);
        set_duty(0, 1, 65534);
        configure(1, 2, 65535);
        set_duty(1, 0, 1);
        configure(3, 70003);
        set_duty(3, 0, 65537);
        set_duty(3, 7, 70003);
        put(12, 11);
        put(0, 32'h81000103);
        put(8, 11);
        @(posedge clk);
        #1;
        for (int cycle = 0; cycle < 140006; cycle++) begin
            assert(pwm_out[0] && pwm_out[1] == (cycle%65535 < 65534) &&
                   pwm_out[8] == (cycle%131072 < 65536) &&
                   pwm_out[24] == (cycle%70003 < 65537) && pwm_out[31]) else begin
                $fatal(1, "Long period/divider/endpoint cycle=%0d", cycle);
            end
            @(posedge clk);
            #1;
        end

        reset_device();
        configure(0, 32);
        set_duty(0, 0, 10);
        put(12, 1);
        put(0, 1);
        put(8, 1);
        start = edges;
        configure(0, 8, 1);
        set_duty(0, 0, 4);
        configure(1, 9);
        put(12, 1);
        get(16, 1);
        put(12, 3, 4'hf, 1'b1);
        set_duty(0, 0, 1);
        // Staged and frozen values, including prescaler 1, leave the running
        // period at one tick per edge until its wrap 32 edges after start.
        while (dut.timers[0].count != 0) begin
            assert(pwm_out[0] == (dut.timers[0].count <= 10) && pwm_out[0] == (edges - start <= 10)) else begin
                $fatal(1, "Commit truncated old pulse edge=%0d", edges - start);
            end
            @(posedge clk);
            #1;
        end
        assert(edges - start == 32) else begin
            $fatal(1, "Staged prescaler changed the running period: wrap after %0d edges", edges - start);
        end
        assert(dut.update_pending == 0 && dut.timers[0].active_period == 8 &&
               dut.timers[0].active_duty[0] == 4 && dut.timers[0].divided.active_prescaler == 1 &&
               dut.timers[1].active_period == 256) else begin
            $fatal(1, "Snapshot isolation or all-or-nothing busy error");
        end
        assert(!pwm_out[0]) else begin
            $fatal(1, "Output must stay low on snapshot wrap edge");
        end
        @(posedge clk);
        #1;
        for (int cycle = 0; cycle < 16; cycle++) begin
            assert(pwm_out[0] == (cycle < 8)) else begin
                $fatal(1, "Committed divider/duty cycle=%0d", cycle);
            end
            @(posedge clk);
            #1;
        end
        put(12, 1);
        put(8, 0);
        @(posedge clk);
        #1;
        assert(dut.update_pending == 0 && dut.timers[0].active_duty[0] == 1 && dut.timers[0].count == 0) else begin
            $fatal(1, "Stop must apply pending state and reset phase");
        end
        configure(1, 0);
        put(12, 3, 4'hf, 1'b1);
        assert(dut.timers[0].active_duty[0] == 1 && dut.timers[1].active_period == 256) else begin
            $fatal(1, "Zero-period UPDATE must fail atomically");
        end
        put(4, 1);
        put(8, 1);
        assert(!pwm_out[0]) else begin
            $fatal(1, "Inverted restart phase");
        end
        @(posedge clk);
        #1;
        // Inverted channel 0 drives its pad: low for duty 1, high for the
        // other seven ticks of each two-edge-per-tick period.
        for (int cycle = 0; cycle < 32; cycle++) begin
            assert(pwm_oe[0] && pwm_out[0] == ((cycle / 2) % 8 >= 1)) else begin
                $fatal(1, "Inverted waveform cycle=%0d out=%b oe=%b", cycle, pwm_out[0], pwm_oe[0]);
            end
            @(posedge clk);
            #1;
        end

        reset_device();
        // A one-tick period wraps on every edge. Snapshot on wrap waits once.
        configure(3, 1);
        set_duty(3, 7, 1);
        put(12, 8);
        put(0, 32'h80000000);
        put(24, 8);
        put(8, 8);
        configure(3, 4);
        put(12, 8);
        assert(dut.update_pending == 8 && dut.timers[3].active_period == 1) else begin
            $fatal(1, "UPDATE coincident with wrap");
        end
        @(posedge clk);
        #1;
        assert(dut.update_pending == 0 && dut.timers[3].active_period == 4) else begin
            $fatal(1, "Following wrap applies snapshot");
        end
        put(8, 0);
        configure(3, 1);
        put(12, 8);
        put(8, 8);
        put(28, 8);
        assert(irq && pwm_out[31]) else begin
            $fatal(1, "Wrap/W1C priority or one-tick period");
        end

        reset_device();
        put(32'h2c, 32'hffffffff);
        set_duty(3, 0, 32'hfffffffe);
        set_duty(3, 7, 32'hffffffff);
        put(12, 8);
        put(0, 32'h81000000);
        put(8, 8);
        // Force only the wide phase to bound simulation time for MSB/last tick.
        @(negedge clk);
        force dut.timers[3].count = 32'h7fffffff;
        @(posedge clk);
        #1;
        release dut.timers[3].count;
        @(posedge clk);
        #1;
        assert(dut.timers[3].count == 32'h80000000 && pwm_out[24] && pwm_out[31]) else begin
            $fatal(1, "32-bit increment across bit 31");
        end
        @(negedge clk);
        force dut.timers[3].count = 32'hfffffffd;
        @(posedge clk);
        #1;
        release dut.timers[3].count;
        @(posedge clk);
        #1;
        assert(dut.timers[3].count == 32'hfffffffe && pwm_out[24] && pwm_out[31]) else begin
            $fatal(1, "32-bit last tick and full duty");
        end
        @(posedge clk);
        #1;
        assert(dut.timers[3].count == 0 && !pwm_out[24] && pwm_out[31]) else begin
            $fatal(1, "32-bit maximum-period wrap");
        end
        @(posedge clk);
        #1;
        assert(pwm_out[24] && pwm_out[31]) else begin
            $fatal(1, "32-bit output after wrap");
        end

        reset_device();
        // A zero period staged on timer 1 errors only an UPDATE that selects
        // timer 1; timer 0's UPDATE applies its group at once while stopped.
        configure(1, 0);
        configure(0, 3, 1);
        set_duty(0, 0, 2);
        put(12, 1);
        put(12, 2, 4'hf, 1'b1);
        get(16, 0);
        put(0, 1);
        put(8, 1);
        @(posedge clk);
        #1;
        // Two edges per tick, three ticks per period, high for the first two ticks.
        for (int cycle = 0; cycle < 24; cycle++) begin
            assert(pwm_out[0] == ((cycle / 2) % 3 < 2)) else begin
                $fatal(1, "UPDATE beside a zero staged period cycle=%0d", cycle);
            end
            @(posedge clk);
            #1;
        end
        put(8, 0);

        // PERIOD=1 with PRESCALER=3 wraps on every fourth edge. A W1C of
        // IRQ_PENDING held on every edge leaves the bit set only after an edge
        // that wraps, because a wrap wins over the same-edge clear.
        configure(0, 1, 3);
        put(12, 1);
        put(24, 1);
        put(8, 1);
        @(negedge clk);
        bus.valid = 1'b1;
        bus.write = 1'b1;
        bus.address = BASE_ADDRESS + 32'h18;
        bus.write_data = {32'h1, 32'b0};
        bus.byte_enable = 8'hf0;
        begin
            int wraps;
            int last_wrap;
            wraps = 0;
            last_wrap = -1;
            for (int cycle = 0; cycle < 32; cycle++) begin
                @(posedge clk);
                #1;
                assert(bus.ready && !bus.error) else begin
                    $fatal(1, "Held IRQ_PENDING W1C response");
                end
                if (irq) begin
                    assert(last_wrap < 0 || cycle - last_wrap == 4) else begin
                        $fatal(1, "One-tick prescaled period wrapped %0d edges after the last wrap", cycle - last_wrap);
                    end
                    wraps++;
                    last_wrap = cycle;
                end
            end
            assert(wraps == 8) else begin
                $fatal(1, "One-tick prescaled period wrapped %0d times in 32 edges", wraps);
            end
        end
        @(negedge clk);
        bus.valid = 1'b0;

        reset_device();
        // No channel is enabled, so pwm_out and pwm_oe stay zero; wraps still
        // set IRQ_PENDING. Equal 16-tick periods started together put every
        // timer's wrap, 16-bit and 32-bit, on the same edges.
        for (int timer_index = 0; timer_index < 4; timer_index++) begin
            configure(timer_index, 16);
        end
        put(12, 15);
        put(24, 15);
        put(8, 15);
        start = edges;
        for (int period = 1; period <= 2; period++) begin
            while (!irq) begin
                assert(pwm_out == 0 && pwm_oe == 0 && edges - start < 16*period) else begin
                    $fatal(1, "Wrap with no enabled channel edge=%0d out=%h oe=%h", edges - start, pwm_out, pwm_oe);
                end
                @(posedge clk);
                #1;
            end
            assert(edges - start == 16*period) else begin
                $fatal(1, "Equal periods with no enabled channel wrapped %0d edges after start", edges - start);
            end
            get(28, 15);
            put(28, 15);
            assert(!irq) else begin
                $fatal(1, "W1C of four simultaneous wraps");
            end
        end
        put(8, 0);

        reset_device();
        // A 32-bit period whose low halfword is zero is nonzero, so UPDATE
        // accepts it, and the stopped timer applies it at once.
        put(32'h2c, 32'h00010000);
        put(12, 8);
        get(16, 0);
        put(24, 8);
        put(8, 8);
        start = edges;
        while (!irq) begin
            assert(edges - start < 32'h10000) else begin
                $fatal(1, "TIMER3_PERIOD 0x00010000 did not wrap");
            end
            @(posedge clk);
            #1;
        end
        assert(edges - start == 32'h10000) else begin
            $fatal(1, "TIMER3_PERIOD 0x00010000 wrapped %0d edges after start", edges - start);
        end
        put(8, 0);
        reset_device();
        $display("PASS: PWM mixed widths, 32 channels, packed MMIO, snapshots, long periods, IRQ and reset @%h", BASE_ADDRESS);
        done = 1'b1;
    end
endmodule

// Each register host checks PWM timing and interrupts at its default or relocated base.
// Run: make sim source/soc/peripherals/pwm/component.toml BENCH=pwm_tb
module pwm_tb;
    // Base trials, one pwm_trial each.
    localparam logic [31:0] BASES [2] = '{
        // default_base: the register fixture checks PWM output timing and period interrupts
        // at the default base.
        32'h40050000,
        // relocated_base: the PWM timing and interrupt checks use a register window starting
        // at 0x40050808.
        32'h40050808
    };
    wire [1:0] done;

    for (genvar base_index = 0; base_index < 2; base_index++) begin : bases
        pwm_trial #(.BASE_ADDRESS(BASES[base_index])) trial(.done(done[base_index]));
    end

    initial begin
        wait (&done);
        $display("PASS: pwm_tb default and relocated BASE_ADDRESS trials");
        $finish;
    end

    initial begin
        #5000000;
        $fatal(1, "PWM test timeout");
    end
endmodule
