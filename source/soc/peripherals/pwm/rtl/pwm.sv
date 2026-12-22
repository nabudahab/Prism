`include "mmio_if.vh"

// Four edge-aligned PWM timers in bus.clk's domain, eight channels per timer.
// Channel n uses timer n/8. Timers 0..2 have 16-bit counters and prescalers;
// timer 3 has a 32-bit counter and advances every bus.clk edge.
// BASE_ADDRESS is eight-byte aligned. bus.n_rst asynchronously stops timers,
// holds outputs low, clears masks, duties and IRQ state, and resets
// staged/active periods to 256 ticks and prescalers to zero. PWM advances
// independently of MMIO traffic.
//
// Offset  Name            Access  Fields and side effects
// 0x000   CHANNEL_ENABLE  RW      CHANNELS[31:0]; channel mask
// 0x004   POLARITY        RW      CHANNELS[31:0]; invert enabled waveforms
// 0x008   TIMER_ENABLE    RW      TIMERS[3:0]; run mask
// 0x00C   UPDATE          WO      TIMERS[3:0]; snapshot groups; busy/zero period errors
// 0x010   UPDATE_PENDING  RO      TIMERS[3:0]; snapshots waiting for wrap
// 0x014   OUTPUT_VALUE    RO      CHANNELS[31:0]; current output levels
// 0x018   IRQ_ENABLE      RW      TIMERS[3:0]; wrap interrupt mask
// 0x01C   IRQ_PENDING     RW      TIMERS[3:0]; W1C wrap events; wrap wins clear
// 0x020   TIMER0_CONFIG   RW      PRESCALER[15:0], PERIOD[31:16]; staged divider-1, ticks
// 0x024   TIMER1_CONFIG   RW      PRESCALER[15:0], PERIOD[31:16]; staged divider-1, ticks
// 0x028   TIMER2_CONFIG   RW      PRESCALER[15:0], PERIOD[31:16]; staged divider-1, ticks
// 0x02C   TIMER3_PERIOD   RW      TICKS[31:0]; staged period in bus.clk ticks
// 0x030   TIMER0_DUTY01   RW      DUTY0[15:0], DUTY1[31:16]; staged active ticks, channels 0/1
// 0x034   TIMER0_DUTY23   RW      DUTY2[15:0], DUTY3[31:16]; staged active ticks, channels 2/3
// 0x038   TIMER0_DUTY45   RW      DUTY4[15:0], DUTY5[31:16]; staged active ticks, channels 4/5
// 0x03C   TIMER0_DUTY67   RW      DUTY6[15:0], DUTY7[31:16]; staged active ticks, channels 6/7
// 0x040   TIMER1_DUTY01   RW      DUTY0[15:0], DUTY1[31:16]; staged active ticks, channels 8/9
// 0x044   TIMER1_DUTY23   RW      DUTY2[15:0], DUTY3[31:16]; staged active ticks, channels 10/11
// 0x048   TIMER1_DUTY45   RW      DUTY4[15:0], DUTY5[31:16]; staged active ticks, channels 12/13
// 0x04C   TIMER1_DUTY67   RW      DUTY6[15:0], DUTY7[31:16]; staged active ticks, channels 14/15
// 0x050   TIMER2_DUTY01   RW      DUTY0[15:0], DUTY1[31:16]; staged active ticks, channels 16/17
// 0x054   TIMER2_DUTY23   RW      DUTY2[15:0], DUTY3[31:16]; staged active ticks, channels 18/19
// 0x058   TIMER2_DUTY45   RW      DUTY4[15:0], DUTY5[31:16]; staged active ticks, channels 20/21
// 0x05C   TIMER2_DUTY67   RW      DUTY6[15:0], DUTY7[31:16]; staged active ticks, channels 22/23
// 0x060   TIMER3_DUTY0    RW      TICKS[31:0]; staged active ticks, channel 24
// 0x064   TIMER3_DUTY1    RW      TICKS[31:0]; staged active ticks, channel 25
// 0x068   TIMER3_DUTY2    RW      TICKS[31:0]; staged active ticks, channel 26
// 0x06C   TIMER3_DUTY3    RW      TICKS[31:0]; staged active ticks, channel 27
// 0x070   TIMER3_DUTY4    RW      TICKS[31:0]; staged active ticks, channel 28
// 0x074   TIMER3_DUTY5    RW      TICKS[31:0]; staged active ticks, channel 29
// 0x078   TIMER3_DUTY6    RW      TICKS[31:0]; staged active ticks, channel 30
// 0x07C   TIMER3_DUTY7    RW      TICKS[31:0]; staged active ticks, channel 31
//
// PERIOD is a tick count: 1..65535 for timers 0..2, 1..0xffffffff for timer 3.
// f_pwm = f_bus / ((PRESCALER+1)*PERIOD) for timers 0..2; timer 3 uses
// f_bus/PERIOD. DUTY counts active ticks, high before POLARITY: zero is 0%,
// DUTY >= PERIOD is 100%. POLARITY inverts enabled waveforms. pwm_out
// registers the waveform one bus.clk edge after each phase or control change
// to prevent comparator glitches. Disabled channels/timers drive low whatever
// their POLARITY; pwm_oe follows CHANNEL_ENABLE on write completion so stopped
// timers can drive idle-low pads.
//
// Configuration/duty reads and writes address staging registers. UPDATE
// snapshots each selected timer's period, prescaler where present, and eight
// duties. A running timer applies the frozen snapshot at its next wrap; a
// stopped timer applies it on UPDATE completion. Later staging writes prepare
// a later update. Any busy selected timer or zero staged period errors the
// whole UPDATE. An UPDATE accepted on a wrap edge waits for the following wrap.
// Stopping resets phase/divider and applies pending values on the next edge.
// TIMER_ENABLE, CHANNEL_ENABLE and POLARITY apply on write completion; their
// effect on pwm_out follows one edge later and can truncate pulses. Configure
// these with timers stopped for an aligned start.
//
// Accesses follow mmio_if.vh: one 32-bit word per beat, with enabled bytes
// merged at completion, including either half of a packed duty pair. Reserved
// bits read zero and ignore writes. Empty/mixed-word masks, unaligned beats,
// offsets outside 0x00..0x7f and writes to RO words error without a bus effect;
// error reads return zero. irq is the enabled pending level.
module pwm #(
    // Standalone default at the supplied map's pwm reservation; SoC assembly
    // passes the selected map's base.
    parameter logic [31:0] BASE_ADDRESS = 32'h40050000
) (
    mmio_if.device bus,
    output logic [31:0] pwm_out,
    output logic [31:0] pwm_oe,
    output logic irq
);
    logic [31:0] channel_enable;
    logic [31:0] polarity;
    logic [3:0] timer_enable;
    logic [3:0] update_pending;
    logic [3:0] irq_enable;
    logic [3:0] irq_pending;
    logic [3:0] wrap; // timer ends its last tick of the period this edge
    logic [3:0] commit; // timers whose UPDATE completes this edge
    logic [3:0] acknowledge; // IRQ_PENDING W1C mask
    logic [3:0] zero_period; // staged period is zero, so UPDATE errors
    logic [31:0] timer_read_data [4]; // each timer's staging word, or zero

    logic upper; // beat's upper word selected
    logic [3:0] lanes; // byte enables within the selected word
    logic valid_lanes; // nonempty mask within one word
    logic [28:0] beat; // 64-bit beat number, offset / 8
    logic outside; // beat lies past the last register
    logic [4:0] index; // register word number, offset / 4
    logic [31:0] write_data; // host to staging/control registers
    logic [31:0] read_data; // selected register to host
    logic [31:0] byte_mask; // enabled bytes expanded to bit masks
    logic read_only; // selected word rejects writes
    logic invalid_commit; // UPDATE names a busy timer or a zero period
    logic write_complete; // error-free write completes this edge

    // A beat holds two words at an aligned address. Upper-lane enables select
    // the odd word index; a mask enabling both halves or no bytes errors.
    // BASE_ADDRESS is 8-byte aligned, so beats subtract without the low bits.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign valid_lanes = (|lanes) && !(upper && |bus.byte_enable[3:0]);
    assign beat = bus.address[31:3] - BASE_ADDRESS[31:3];
    assign outside = |beat[28:4]; // 32 words fill beats 0 to 15
    assign index = {beat[3:0], upper};
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    for (genvar lane = 0; lane < 4; lane++) begin : write_lanes
        assign byte_mask[8*lane +: 8] = {8{lanes[lane]}};
    end

    // Each timer supplies zero outside its configuration/duty words. Global
    // status reads select live state; timer reads select software's staging.
    always_comb begin
        read_only = 1'b0;
        read_data = 32'b0;
        case (index)
            0: begin
                read_data = channel_enable;
            end

            1: begin
                read_data = polarity;
            end

            2: begin
                read_data = {28'b0, timer_enable};
            end

            3: begin
                // UPDATE is write-only and reads zero.
                read_data = 32'b0;
            end

            4: begin
                read_data = {28'b0, update_pending};
                read_only = 1'b1;
            end

            5: begin
                read_data = pwm_out;
                read_only = 1'b1;
            end

            6: begin
                read_data = {28'b0, irq_enable};
            end

            7: begin
                read_data = {28'b0, irq_pending};
            end

            default: begin
                for (int timer_index = 0; timer_index < 4; timer_index++) begin
                    read_data |= timer_read_data[timer_index];
                end
            end
        endcase
    end

    assign invalid_commit = bus.write && index == 3 && lanes[0] &&
                            |(write_data[3:0] & (update_pending | zero_period));
    assign bus.ready = 1'b1;
    assign bus.error = bus.address[2:0] != 0 || !valid_lanes || outside ||
                       (bus.write && read_only) || invalid_commit;
    assign bus.read_data = bus.error ? 64'b0 :
                           (upper ? {read_data, 32'b0} : {32'b0, read_data});
    assign write_complete = bus.valid && bus.ready && bus.write && !bus.error;
    assign commit = write_complete && index == 3 && lanes[0] ? write_data[3:0] : 4'b0;
    assign acknowledge = write_complete && index == 7 && lanes[0] ? write_data[3:0] : 4'b0;
    assign irq = |(irq_enable & irq_pending);
    assign pwm_oe = channel_enable;

    for (genvar timer_index = 0; timer_index < 4; timer_index++) begin : timers
        // Word 8 + timer_index is TIMERn_CONFIG or TIMER3_PERIOD (0x20 + 4n).
        localparam int COUNTER_BITS = timer_index == 3 ? 32 : 16;
        localparam int PERIOD_SHIFT = timer_index == 3 ? 0 : 16; // PERIOD field position
        // First duty word: TIMERn_DUTY01 at 0x30 + 16n, or TIMER3_DUTY0 at 0x60.
        localparam int DUTY_WORD_BASE = timer_index == 3 ? 24 : 12 + timer_index*4;
        logic [COUNTER_BITS-1:0] staged_period;
        logic [COUNTER_BITS-1:0] pending_period; // frozen at UPDATE
        logic [COUNTER_BITS-1:0] active_period;
        logic [COUNTER_BITS-1:0] count;
        logic [COUNTER_BITS-1:0] staged_duty [8];
        logic [COUNTER_BITS-1:0] pending_duty [8];
        logic [COUNTER_BITS-1:0] active_duty [8];
        logic tick; // counter advances this edge
        logic apply_pending; // pending snapshot becomes active this edge
        logic [31:0] config_read_data;

        assign zero_period[timer_index] = staged_period == 0;

        // count runs 0..PERIOD-1; the wrap is the edge that ends the last tick.
        assign wrap[timer_index] = timer_enable[timer_index] && tick &&
                                   count == active_period - COUNTER_BITS'(1);
        assign apply_pending = update_pending[timer_index] &&
                               (!timer_enable[timer_index] || wrap[timer_index]);

        if (timer_index < 3) begin : divided
            logic [15:0] staged_prescaler;
            logic [15:0] pending_prescaler;
            logic [15:0] active_prescaler;
            logic [15:0] divider_count; // bus.clk edges within this timer tick

            assign tick = divider_count == active_prescaler;
            assign config_read_data = {staged_period, staged_prescaler};
            always_ff @(posedge bus.clk or negedge bus.n_rst) begin
                if (!bus.n_rst) begin
                    staged_prescaler <= 16'b0;
                    pending_prescaler <= 16'b0;
                    active_prescaler <= 16'b0;
                    divider_count <= 16'b0;
                end
                else begin
                    if (!timer_enable[timer_index] || tick) begin
                        divider_count <= 16'b0;
                    end
                    else begin
                        divider_count <= divider_count + 16'd1;
                    end
                    if (apply_pending) begin
                        active_prescaler <= pending_prescaler;
                    end
                    if (commit[timer_index]) begin
                        if (timer_enable[timer_index]) begin
                            pending_prescaler <= staged_prescaler;
                        end
                        else begin
                            active_prescaler <= staged_prescaler;
                        end
                    end
                    if (write_complete && index == 5'(8 + timer_index)) begin
                        staged_prescaler <= (staged_prescaler & ~byte_mask[15:0]) |
                                            (write_data[15:0] & byte_mask[15:0]);
                    end
                end
            end
        end
        else begin : undivided
            assign tick = 1'b1;
            assign config_read_data = staged_period;
        end

        always_comb begin
            timer_read_data[timer_index] = 32'b0;
            if (index == 5'(8 + timer_index)) begin
                timer_read_data[timer_index] = config_read_data;
            end
            for (int channel = 0; channel < 8; channel++) begin
                if (timer_index < 3) begin
                    if (index == 5'(DUTY_WORD_BASE + channel/2)) begin
                        timer_read_data[timer_index][(channel%2)*16 +: 16] = 16'(staged_duty[channel]);
                    end
                end
                else if (index == 5'(DUTY_WORD_BASE + channel)) begin
                    timer_read_data[timer_index] = 32'(staged_duty[channel]);
                end
            end
        end

        for (genvar channel = 0; channel < 8; channel++) begin : channels
            localparam int DUTY_WORD = DUTY_WORD_BASE + (timer_index == 3 ? channel : channel/2);
            localparam int DUTY_SHIFT = timer_index == 3 ? 0 : (channel%2)*16;

            always_ff @(posedge bus.clk or negedge bus.n_rst) begin
                if (!bus.n_rst) begin
                    pwm_out[timer_index*8+channel] <= 1'b0;
                    staged_duty[channel] <= '0;
                    pending_duty[channel] <= '0;
                    active_duty[channel] <= '0;
                end
                else begin
                    pwm_out[timer_index*8+channel] <=
                        channel_enable[timer_index*8+channel] && timer_enable[timer_index] &&
                        ((count < active_duty[channel]) ^ polarity[timer_index*8+channel]);
                    if (apply_pending) begin
                        active_duty[channel] <= pending_duty[channel];
                    end
                    if (commit[timer_index]) begin
                        if (timer_enable[timer_index]) begin
                            pending_duty[channel] <= staged_duty[channel];
                        end
                        else begin
                            active_duty[channel] <= staged_duty[channel];
                        end
                    end
                    // A packed word merges each channel's enabled bytes,
                    // so a halfword store preserves its neighboring duty.
                    if (write_complete && index == 5'(DUTY_WORD)) begin
                        staged_duty[channel] <= (staged_duty[channel] & ~byte_mask[DUTY_SHIFT +: COUNTER_BITS]) |
                                                (write_data[DUTY_SHIFT +: COUNTER_BITS] & byte_mask[DUTY_SHIFT +: COUNTER_BITS]);
                    end
                end
            end
        end

        always_ff @(posedge bus.clk or negedge bus.n_rst) begin
            if (!bus.n_rst) begin
                staged_period <= COUNTER_BITS'(256); // reset period in ticks
                pending_period <= COUNTER_BITS'(256);
                active_period <= COUNTER_BITS'(256);
                count <= '0;
                update_pending[timer_index] <= 1'b0;
            end
            else begin
                if (!timer_enable[timer_index] || wrap[timer_index]) begin
                    count <= '0;
                end
                else if (tick) begin
                    count <= count + COUNTER_BITS'(1);
                end

                // Only the frozen snapshot reaches active state at wrap. An
                // UPDATE accepted on a wrap edge with nothing pending creates
                // the snapshot for the next wrap; UPDATE errors while this
                // timer has one pending, so commit and apply never coincide.
                if (apply_pending) begin
                    active_period <= pending_period;
                    update_pending[timer_index] <= 1'b0;
                end
                if (commit[timer_index]) begin
                    if (timer_enable[timer_index]) begin
                        pending_period <= staged_period;
                        update_pending[timer_index] <= 1'b1;
                    end
                    else begin
                        active_period <= staged_period;
                    end
                end
                if (write_complete && index == 5'(8 + timer_index)) begin
                    staged_period <= (staged_period & ~byte_mask[PERIOD_SHIFT +: COUNTER_BITS]) |
                                     (write_data[PERIOD_SHIFT +: COUNTER_BITS] & byte_mask[PERIOD_SHIFT +: COUNTER_BITS]);
                end
            end
        end
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            channel_enable <= 32'b0;
            polarity <= 32'b0;
            timer_enable <= 4'b0;
            irq_enable <= 4'b0;
            irq_pending <= 4'b0;
        end
        else begin
            // Wraps latch even when masked and win over same-edge W1C.
            irq_pending <= (irq_pending & ~acknowledge) | wrap;
            if (write_complete) begin
                case (index)
                    0: begin
                        channel_enable <= (channel_enable & ~byte_mask) | (write_data & byte_mask);
                    end

                    1: begin
                        polarity <= (polarity & ~byte_mask) | (write_data & byte_mask);
                    end

                    2: begin
                        if (lanes[0]) begin
                            timer_enable <= write_data[3:0];
                        end
                    end

                    6: begin
                        if (lanes[0]) begin
                            irq_enable <= write_data[3:0];
                        end
                    end

                    default: begin
                    end
                endcase
            end
        end
    end
endmodule
