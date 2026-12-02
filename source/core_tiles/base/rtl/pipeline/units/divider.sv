`ifndef DIVIDER
`define DIVIDER
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "divider_if.vh"

// Radix-2^DIV_BITS RV32 divider with nonnegative (restoring) partial
// remainders; divider_if.vh defines the handshake
// and operand-dependent latency. DIV_BITS (1 to 32) sets the quotient bits
// formed per iteration; core_uarch_pkg supplies its default. The working quotient and
// remainder registers serve EX iteration and reuse. Combinational transfer
// outputs supply the selected magnitude and sign to the caller's EX/MEM packet.
// Rising clk advances work; asynchronous active-low n_rst resets to IDLE.
module divider #(
    parameter int DIV_BITS = core_uarch_pkg::DIV_BITS
) (
    input logic clk,
    input logic n_rst,
    divider_if.div divif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    // RV32 operands contain 32 bits; padding rounds up to whole groups.
    // At DIV_BITS=3, the top group is {1'b0, a_magnitude[31:30]}.
    localparam int STEPS = (32 + DIV_BITS - 1) / DIV_BITS;
    localparam int DIVIDEND_W = STEPS * DIV_BITS; // padded dividend
    localparam int COUNT_W = $clog2(STEPS + 1);

    // IDLE captures a requesting divide; BUSY runs the steps; DONE holds the
    // completed result while EX waits for an unrelated reason.
    typedef enum logic [1:0] {DIV_IDLE, DIV_BUSY, DIV_DONE} divider_state_t;
    divider_state_t state;
    logic [COUNT_W-1:0] steps_left;
    logic last_step; // registered final-step flag for EX readiness

    word_t remainder; // partial remainder (< divisor); |a| after a zero-divisor capture
    logic [DIVIDEND_W-1:0] quotient; // dividend at the top, quotient at the bottom
    word_t divisor; // divisor magnitude
    logic select_remainder; // REM/REMU selected at capture
    logic negate_result; // result sign of the captured operation

    // Operand magnitudes for capture. Signed ops use two's-complement magnitude;
    // 0x80000000 maps to 2^31, which the unsigned datapath represents exactly.
    logic signed_op;
    logic a_negative;
    logic b_negative;
    word_t a_magnitude;
    word_t b_magnitude;
    logic b_zero;
    assign signed_op = !divif.op[0];
    assign a_negative = signed_op && divif.operand_a[31];
    assign b_negative = signed_op && divif.operand_b[31];
    assign a_magnitude = a_negative ? -divif.operand_a : divif.operand_a;
    assign b_magnitude = b_negative ? -divif.operand_b : divif.operand_b;
    assign b_zero = divif.operand_b == '0;

    // With a zero remainder, leading zero groups produce zero quotient bits
    // and keep the remainder zero. For negative a, |a| <= {~a[30:0], 1'b1}
    // = 2*|a|-1: counting this bound runs in parallel with negation and may
    // keep one extra group, while every skipped group is zero in |a|.
    logic [DIVIDEND_W-1:0] length_bound;
    logic [COUNT_W-1:0] zero_groups;
    logic [DIVIDEND_W-1:0] aligned_dividend;
    logic complete_at_capture; // quotient/remainder ready at capture
    assign length_bound = a_negative ? DIVIDEND_W'({~divif.operand_a[30:0], 1'b1})
                                     : DIVIDEND_W'(divif.operand_a);

    // The highest nonzero group wins because it is assigned last.
    always_comb begin : count_zero_groups
        zero_groups = COUNT_W'(STEPS);
        for (int group = 0; group < STEPS; group++) begin
            if (length_bound[group*DIV_BITS +: DIV_BITS] != '0) begin
                zero_groups = COUNT_W'(STEPS - 1 - group);
            end
        end
    end

    // Log shifter in whole groups: stage b moves DIV_BITS << b bits.
    always_comb begin : align_dividend
        aligned_dividend = DIVIDEND_W'(a_magnitude);
        for (int stage = 0; stage < COUNT_W; stage++) begin
            if (zero_groups[stage]) begin
                aligned_dividend = aligned_dividend << (DIV_BITS << stage);
            end
        end
    end
    assign complete_at_capture = divif.reuse || b_zero || zero_groups == COUNT_W'(STEPS);

    word_t next_remainder;
    logic [DIVIDEND_W-1:0] next_quotient;

    // Three or four bits per iteration compare all 2**DIV_BITS - 1 divisor
    // multiples in parallel: one carry chain forms the odd multiples and one
    // forms every difference, instead of DIV_BITS chained subtractions. One
    // or two bits gain nothing from this, and wider iterations would need
    // too many subtractors, so those widths chain restoring steps.
    localparam bit PARALLEL_STEP = DIV_BITS == 3 || DIV_BITS == 4;

    if (PARALLEL_STEP) begin : parallel_step
        localparam int MULTIPLES = (1 << DIV_BITS) - 1;
        localparam int PARTIAL_W = 32 + DIV_BITS;
        logic [PARTIAL_W-1:0] partial; // Remainder with the next DIV_BITS dividend bits shifted in.
        logic [MULTIPLES+1:1] fits; // multiple * divisor <= partial; a prefix of multiples fits.
        word_t [MULTIPLES:0] candidates; // partial - multiple * divisor; below divisor for the digit.
        logic [DIV_BITS-1:0] digit; // Largest fitting multiple: the next quotient digit.
        assign partial = {remainder, quotient[DIVIDEND_W-1 -: DIV_BITS]};
        assign candidates[0] = partial[31:0];
        assign fits[MULTIPLES+1] = 1'b0;

        for (genvar multiple = 1; multiple <= MULTIPLES; multiple++) begin : compare
            logic [PARTIAL_W:0] difference;
            assign difference = {1'b0, partial} - PARTIAL_W'(multiple) * {DIV_BITS'(0), divisor};
            assign fits[multiple] = !difference[PARTIAL_W];
            assign candidates[multiple] = difference[31:0];
        end

        // fits is a thermometer code, so exactly one boundary marks the digit.
        always_comb begin : select_digit
            digit = '0;
            for (int multiple = 1; multiple <= MULTIPLES; multiple++) begin
                if (fits[multiple] && !fits[multiple + 1]) begin
                    digit = digit | DIV_BITS'(multiple);
                end
            end
        end
        assign next_remainder = candidates[digit];
        assign next_quotient = {quotient[DIVIDEND_W-DIV_BITS-1:0], digit};
    end
    else begin : restoring_steps
        // Each step shifts in the next dividend bit, tries the subtraction
        // and keeps it when it does not borrow.
        always_comb begin : divide_steps
            // The shifted remainder includes one dividend bit; difference adds
            // a borrow bit above those 33 bits to select the restoring result.
            logic [32:0] shifted;
            logic [33:0] difference;
            next_remainder = remainder;
            next_quotient = quotient;
            for (int step = 0; step < DIV_BITS; step++) begin
                shifted = {next_remainder, next_quotient[DIVIDEND_W-1]};
                difference = {1'b0, shifted} - {2'b00, divisor};
                next_quotient = {next_quotient[DIVIDEND_W-2:0], !difference[33]};
                if (!difference[33]) begin
                    next_remainder = difference[31:0];
                end
                else begin
                    next_remainder = shifted[31:0];
                end
            end
        end
    end

    // The request transfers during the final step, while DONE, or in its
    // capture cycle for reuse. Zero divisors and zero dividends release from
    // DONE instead, which keeps operand tests (b_zero and the group count)
    // off the EX hold path.
    assign divif.hold = divif.request &&
        !((state == DIV_BUSY && last_step) || state == DIV_DONE || (state == DIV_IDLE && divif.reuse));

    always_ff @(posedge clk or negedge n_rst) begin : sequencer
        if (!n_rst) begin
            state <= DIV_IDLE;
            steps_left <= '0;
            last_step <= 1'b0;
        end
        else begin
            case (state)
                // Capture at the first EX cycle of a divide.
                DIV_IDLE: begin
                    if (divif.request) begin
                        // DONE preserves a capture-complete result when an
                        // unrelated EX hold delays consume.
                        if (divif.reuse && divif.consume) begin
                            state <= DIV_IDLE;
                        end
                        else if (complete_at_capture) begin
                            state <= DIV_DONE;
                        end
                        else begin
                            state <= DIV_BUSY;
                        end
                        steps_left <= COUNT_W'(STEPS) - zero_groups;
                        last_step <= zero_groups == COUNT_W'(STEPS - 1);
                    end
                end

                // Abandon on loss of the EX occupant; finish on the last step.
                DIV_BUSY: begin
                    if (!divif.request || (last_step && divif.consume)) begin
                        state <= DIV_IDLE;
                    end
                    else if (last_step) begin
                        state <= DIV_DONE;
                    end
                    steps_left <= steps_left - 1'b1;
                    // steps_left == 2 here leaves one step: the next cycle is final.
                    last_step <= steps_left == COUNT_W'(2);
                end

                // Result complete (after the steps or at capture); leave when
                // EX transfers or drops the divide.
                DIV_DONE: begin
                    if (!divif.request || divif.consume) begin
                        state <= DIV_IDLE;
                    end
                end

                default: begin
                    state <= DIV_IDLE;
                end
            endcase
        end
    end

    always_ff @(posedge clk) begin : datapath_registers
        if (state == DIV_IDLE && divif.request) begin
            // Reuse preserves both magnitudes even when the selected result changes.
            if (!divif.reuse) begin
                if (b_zero) begin
                    // Divide by zero loads quotient all ones and the dividend
                    // magnitude as remainder; MEM restores the remainder sign.
                    remainder <= a_magnitude;
                    quotient <= '1;
                end
                else begin
                    remainder <= '0;
                    quotient <= aligned_dividend;
                end
                divisor <= b_magnitude;
            end
            select_remainder <= divif.op[1];
            // Quotient sign is a XOR b except divide by zero (all ones);
            // the remainder takes the dividend's sign.
            negate_result <= divif.op[1] ? a_negative : (a_negative ^ b_negative) && !b_zero;
        end
        else if (state == DIV_BUSY) begin
            remainder <= next_remainder;
            quotient <= next_quotient;
        end
    end

    // The final BUSY step transfers its combinational result on the same edge
    // that completes the working registers. A reuse capture uses the incoming
    // selection/sign; DONE uses the captured operation's metadata.
    always_comb begin : select_transfer_result
        divif.transfer_magnitude = select_remainder ? remainder : quotient[31:0];
        divif.transfer_negate = negate_result;
        if (state == DIV_BUSY) begin
            divif.transfer_magnitude = select_remainder ? next_remainder : next_quotient[31:0];
        end
        else if (state == DIV_IDLE) begin
            divif.transfer_magnitude = divif.op[1] ? remainder : quotient[31:0];
            divif.transfer_negate = divif.op[1] ? a_negative : (a_negative ^ b_negative) && !b_zero;
        end
    end
endmodule
`endif
