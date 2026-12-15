`ifndef DIV_UNIT_SV
`define DIV_UNIT_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "operand_queue.sv"

// The divider functional unit's datapath (DIV, DIVU, REM, REMU): restoring
// division with BITS quotient bits per cycle. BITS, OP_LAT, SRC_LAT and
// ISSUE_LAT default to the package's DIV_BITS, DIV_OP_LAT, DIV_SRC_LAT and
// DIV_ISSUE_LAT.
//
// An issued operation waits in a one-entry operand queue (ISSUE_LAT >=
// OP_LAT keeps a second division out until the first has committed) and
// fires once the divider is idle and both operands are captured (with
// BYPASS, also in the cycle load_result carries the last missing one).
// Firing registers the operand magnitudes, the divisor's odd multiples and
// the result signs, and finds the FIRST_W leading quotient bits. The next
// ITERATIONS = ceil(32 / BITS) cycles find the others: BITS bits in each, and
// in the last one the LAST_W bits left. The last iteration also applies the
// signs and drives result combinationally, and its path continues over the
// result bus; where FIRST_W covers the bits it would find, as with 5 BITS, it
// only applies the signs.
//
// The result is on the bus CYCLES - 1 = ITERATIONS cycles after firing,
// whatever the operands are. CYCLES must fit the STAGES = OP_LAT -
// max(SRC_LAT, 1) cycles the scoreboard allows; a longer OP_LAT changes nothing
// here, and the caller keeps the result until it may commit. Division by zero
// returns all ones and the dividend; the signed overflow case returns the
// dividend and zero, as RISC-V requires.
//
// An iteration finds its quotient bits in digits of one to three. Every
// nonzero value of a digit is tried at once, each with one subtraction of a
// multiple of the divisor, so a digit is one subtraction and one selection
// deep.
//
// flush (stream change) drops the waiting operation and aborts a division in
// progress; the divider is idle from the next cycle.
// clk rising edge; n_rst asynchronous, active low.
module div_unit #(
    parameter int BITS = core_uarch_pkg::DIV_BITS,
    parameter int OP_LAT = core_uarch_pkg::DIV_OP_LAT,
    parameter int SRC_LAT = core_uarch_pkg::DIV_SRC_LAT,
    parameter int ISSUE_LAT = core_uarch_pkg::DIV_ISSUE_LAT,
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input execute_pkg::div_operation_t push_operation,
    input execute_pkg::operand_t [1:0] push_operands, // rs1 dividend, rs2 divisor
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t load_result, // memory_result, the load data bus; read only with BYPASS
    output pipeline_pkg::result_t result
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int ITERATIONS = (32 + BITS - 1) / BITS;
    localparam int CYCLES = ITERATIONS + 1; // firing, then the iterations
    localparam int STAGES = OP_LAT - (SRC_LAT > 1 ? SRC_LAT : 1);
    localparam int LATE_W = 32 - (ITERATIONS - 1) * BITS; // quotient bits the full iterations leave, 1 to BITS
    localparam int FIRST_W = LATE_W < 4 ? LATE_W : 4; // found in the firing cycle; more would lengthen it
    localparam int LAST_W = LATE_W - FIRST_W; // quotient bits of the last iteration
    localparam int STEP_W = $clog2(ITERATIONS + 1);

    if (BITS < 1 || BITS > 32) begin : illegal_div_bits
        $fatal(1, "DIV_BITS (%0d) must be between 1 and 32", BITS);
    end

    if (!(in_range(OP_LAT, 1, SIZE_MOST) && in_range(SRC_LAT, 0, SIZE_MOST) &&
            in_range(ISSUE_LAT, 1, SIZE_MOST))) begin : illegal_div_range
        $fatal(1, "DIV_OP_LAT (%0d) and DIV_ISSUE_LAT (%0d) must be from 1 to %0d and DIV_SRC_LAT (%0d) from 0 to %0d",
            OP_LAT, ISSUE_LAT, SIZE_MOST, SRC_LAT, SIZE_MOST);
    end

    if (CYCLES > STAGES) begin : illegal_div_cycles
        $fatal(1, "divider cycles (%0d) must not exceed DIV_OP_LAT - max(DIV_SRC_LAT, 1) (%0d): raise DIV_BITS or DIV_OP_LAT",
            CYCLES, STAGES);
    end

    if (ISSUE_LAT < OP_LAT) begin : illegal_div_issue_latency
        $fatal(1, "DIV_ISSUE_LAT (%0d) must be at least DIV_OP_LAT (%0d)", ISSUE_LAT, OP_LAT);
    end

    logic head_ready;
    div_operation_t operation;
    word_t [1:0] operands;
    logic fire;

    operand_queue #(
        .DEPTH(1),
        .payload_t(div_operation_t),
        .BYPASS(BYPASS)
    ) waiting (
        .clk(clk),
        .n_rst(n_rst),
        .flush(flush),
        .push(push),
        .push_payload(push_operation),
        .push_operands(push_operands),
        .push_offset('0),
        .buses(buses),
        .bypass(load_result),
        .pop(fire),
        .head_valid(),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands)
    );

    typedef logic [34:0] multiple_t; // seven times a word
    typedef logic [2:0] digit_t;

    logic busy;
    logic [STEP_W-1:0] steps_left; // iterations still to run, the current one included
    tag_t tag;
    logic remainder_wanted;
    logic negative; // the wanted result is the negated magnitude
    word_t divisor; // magnitude
    multiple_t triple; // odd multiples of divisor
    multiple_t quintuple;
    multiple_t septuple;
    word_t remainder; // partial remainder, below the divisor unless that is zero
    // The dividend magnitude bits not yet consumed, most significant first,
    // above the quotient bits found so far.
    word_t dividend_quotient;

    assign fire = head_ready && !busy;

    logic signed_operation;
    logic operation_wants_remainder;
    logic dividend_negative;
    logic divisor_negative;
    word_t dividend_magnitude;
    word_t divisor_magnitude;

    always_comb begin
        signed_operation = operation.op == DIV_SIGNED || operation.op == REM_SIGNED;
        operation_wants_remainder = operation.op == REM_SIGNED || operation.op == REM_UNSIGNED;
        dividend_negative = signed_operation && operands[0][31];
        divisor_negative = signed_operation && operands[1][31];
        dividend_magnitude = dividend_negative ? -operands[0] : operands[0];
        divisor_magnitude = divisor_negative ? -operands[1] : operands[1];
    end

    // The magnitude of a negative divisor is its complement plus one, so a
    // multiple of it is the sum of two shifted complements and a constant:
    // one carry-save row and one addition, beside the negation.
    function automatic multiple_t sum_three(input multiple_t a, input multiple_t b, input multiple_t c);
        multiple_t carries;

        carries = ((a & b) | ((a ^ b) & c)) << 1;
        return (a ^ b ^ c) + carries;
    endfunction

    multiple_t complemented;
    multiple_t next_triple;
    multiple_t next_quintuple;
    multiple_t next_septuple;

    always_comb begin
        complemented = multiple_t'(operands[1] ^ {32{divisor_negative}});
        next_triple = sum_three(complemented << 1, complemented, divisor_negative ? 35'd3 : 35'd0);
        next_quintuple = sum_three(complemented << 2, complemented, divisor_negative ? 35'd5 : 35'd0);
        // 8x - x, with -x as the complement plus one.
        next_septuple = sum_three(complemented << 3, ~complemented, divisor_negative ? 35'd8 : 35'd1);
    end

    // The leading FIRST_W dividend bits hold a divisor once only if it fits in
    // as many bits. The test reads the raw divisor: a negative one fits when
    // its upper bits are ones and the lower bits are not all zero.
    logic divisor_fits;
    logic [FIRST_W-1:0] leading_bits;
    logic [FIRST_W-1:0] first_quotient;
    logic [FIRST_W-1:0] first_remainder;

    assign divisor_fits = divisor_negative ?
        (&operands[1][31:FIRST_W]) && operands[1][FIRST_W-1:0] != '0 :
        operands[1][31:FIRST_W] == '0;
    assign leading_bits = dividend_magnitude[31 -: FIRST_W];

    always_comb begin
        logic [FIRST_W:0] shifted;
        logic [FIRST_W:0] short_divisor;

        short_divisor = {1'b0, divisor_magnitude[FIRST_W-1:0]};
        first_quotient = '0;
        first_remainder = '0;
        for (int index = FIRST_W - 1; index >= 0; index--) begin
            shifted = {first_remainder, leading_bits[index]};
            first_quotient[index] = shifted >= short_divisor;
            first_remainder = FIRST_W'(first_quotient[index] ? shifted - short_divisor : shifted);
        end
        if (!divisor_fits) begin
            first_quotient = '0;
            first_remainder = leading_bits;
        end
    end

    multiple_t [7:1] multiples;

    assign multiples[1] = multiple_t'(divisor);
    assign multiples[2] = multiple_t'(divisor) << 1;
    assign multiples[3] = triple;
    assign multiples[4] = multiple_t'(divisor) << 2;
    assign multiples[5] = quintuple;
    assign multiples[6] = triple << 1;
    assign multiples[7] = septuple;

    // An iteration on the registers, for both widths: ORDINARY finds BITS bits
    // for the registers, FINAL finds LAST_W bits for result.
    localparam int ORDINARY = 0;
    localparam int FINAL = 1;
    word_t [1:0] next_remainder;
    word_t [1:0] next_dividend_quotient;

    for (genvar kind = ORDINARY; kind <= FINAL; kind++) begin : iterations
        localparam int STEP_BITS = kind == FINAL ? LAST_W : BITS;
        localparam int DIGITS = (STEP_BITS + 2) / 3;

        for (genvar place = 0; place < DIGITS; place++) begin : digits
            // Wider digits first, none more than one bit wider than another.
            localparam int DIGIT_W = STEP_BITS / DIGITS + (place < STEP_BITS % DIGITS ? 1 : 0);
            localparam int VALUES = 1 << DIGIT_W;
            word_t partial; // remainder in front of the digit
            word_t shifting; // dividend_quotient in front of the digit
            word_t shifting_next;
            multiple_t shifted;
            logic [VALUES-1:0][35:0] differences; // the top bit is the borrow
            logic [VALUES:0] fits;
            digit_t digit;
            word_t selected;

            if (place == 0) begin : from_registers
                assign partial = remainder;
                assign shifting = dividend_quotient;
            end
            else begin : from_digit
                assign partial = digits[place - 1].selected;
                assign shifting = digits[place - 1].shifting_next;
            end

            assign shifted = multiple_t'({partial, shifting[31 -: DIGIT_W]});
            assign differences[0] = {1'b0, shifted};
            assign fits[0] = 1'b1;
            assign fits[VALUES] = 1'b0;

            for (genvar value = 1; value < VALUES; value++) begin : trials
                assign differences[value] = {1'b0, shifted} - {1'b0, multiples[value]};
                assign fits[value] = !differences[value][35];
            end

            // The digit is the largest value that fits. With a zero divisor
            // every value fits, which leaves all quotient bits set.
            always_comb begin
                digit = '0;
                selected = '0;
                for (int value = 0; value < VALUES; value++) begin
                    if (fits[value] && !fits[value + 1]) begin
                        digit |= digit_t'(value);
                        selected |= differences[value][31:0];
                    end
                end
            end

            assign shifting_next = (shifting << DIGIT_W) | word_t'(digit);
        end

        if (DIGITS == 0) begin : no_digit
            assign next_remainder[kind] = remainder;
            assign next_dividend_quotient[kind] = dividend_quotient;
        end
        else begin : last_digit
            assign next_remainder[kind] = digits[DIGITS - 1].selected;
            assign next_dividend_quotient[kind] = digits[DIGITS - 1].shifting_next;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            busy <= 1'b0;
            steps_left <= '0;
            tag <= '0;
            remainder_wanted <= 1'b0;
            negative <= 1'b0;
            divisor <= '0;
            triple <= '0;
            quintuple <= '0;
            septuple <= '0;
            remainder <= '0;
            dividend_quotient <= '0;
        end
        else if (flush) begin
            busy <= 1'b0;
        end
        else if (fire) begin
            busy <= 1'b1;
            steps_left <= STEP_W'(ITERATIONS);
            tag <= operation.tag;
            remainder_wanted <= operation_wants_remainder;
            // A zero divisor leaves every quotient bit set, which is the
            // required -1 without a sign, and the whole dividend as remainder.
            negative <= operation_wants_remainder ? dividend_negative :
                (dividend_negative != divisor_negative) && operands[1] != '0;
            divisor <= divisor_magnitude;
            triple <= next_triple;
            quintuple <= next_quintuple;
            septuple <= next_septuple;
            remainder <= word_t'(first_remainder);
            dividend_quotient <= (dividend_magnitude << FIRST_W) | word_t'(first_quotient);
        end
        else if (busy) begin
            remainder <= next_remainder[ORDINARY];
            dividend_quotient <= next_dividend_quotient[ORDINARY];
            steps_left <= steps_left - 1'b1;
            if (steps_left == STEP_W'(1)) begin
                busy <= 1'b0;
            end
        end
    end

    word_t magnitude; // the wanted result without its sign

    assign magnitude = remainder_wanted ? next_remainder[FINAL] : next_dividend_quotient[FINAL];

    always_comb begin
        result.valid = busy && steps_left == STEP_W'(1);
        result.tag = tag;
        result.value = (magnitude ^ {32{negative}}) + word_t'(negative);
    end
endmodule
`endif // DIV_UNIT_SV
