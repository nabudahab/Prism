// Board-reset-domain sequencer, clocked by the peripheral clock. IDLE accepts
// a request and snapshots EXEMPT. CAPTURE settles the mask before assertion.
// ASSERT_RESET holds selected blocks until local-clock witnesses return and
// at least four clocks pass. ACKNOWLEDGE clears the source request.
// board_n_rst resets every block itself, so it also acknowledges a pending
// request: acknowledge is high from its assertion until cpu_hold releases.
// RELEASE_BLOCKS waits until every block, the fabric included, reports release,
// then lets the tiles leave reset. RELEASE_CPU waits for every tile leaf's
// release witness. CPU_BLOCKS counts the tile reset leaves, one per tile clock
// domain; each block and tile witness has its own two-flop synchronizer and is
// combined only after it, so a stopped tile clock holds the sequence.
module soc_reset_controller #(
    parameter int BLOCKS = 1,
    parameter int CPU_BLOCKS = 1,
    parameter int EXEMPT_WORDS = 1
) (
    input logic clk,
    input logic board_n_rst,
    input logic request,
    input logic [EXEMPT_WORDS-1:0][31:0] exempt,
    input logic [BLOCKS-1:0] observed,
    input logic [BLOCKS-1:0] released,
    input logic [CPU_BLOCKS-1:0] cpu_observed,
    input logic [CPU_BLOCKS-1:0] cpu_released,
    output logic [EXEMPT_WORDS-1:0][31:0] exempt_snapshot,
    output logic reset_active,
    output logic cpu_hold,
    output logic acknowledge
);
    typedef enum logic [2:0] {IDLE, CAPTURE, ASSERT_RESET, ACKNOWLEDGE, RELEASE_BLOCKS, RELEASE_CPU} state_t;
    state_t state;
    logic [2:0] hold_count; // saturates at four peripheral clocks
    (* ASYNC_REG = "TRUE" *) logic [BLOCKS+CPU_BLOCKS-1:0] observed_meta;
    (* ASYNC_REG = "TRUE" *) logic [BLOCKS+CPU_BLOCKS-1:0] observed_sync;
    (* ASYNC_REG = "TRUE" *) logic [BLOCKS+CPU_BLOCKS-1:0] released_meta;
    (* ASYNC_REG = "TRUE" *) logic [BLOCKS+CPU_BLOCKS-1:0] released_sync;

    always_ff @(posedge clk or negedge board_n_rst) begin
        if (!board_n_rst) begin
            observed_meta <= '0;
            observed_sync <= '0;
            released_meta <= '0;
            released_sync <= '0;
        end
        else begin
            observed_meta <= {cpu_observed, observed};
            observed_sync <= observed_meta;
            released_meta <= {cpu_released, released};
            released_sync <= released_meta;
        end
    end

    always_ff @(posedge clk or negedge board_n_rst) begin
        if (!board_n_rst) begin
            state <= RELEASE_BLOCKS;
            exempt_snapshot <= '0;
            reset_active <= 1'b0;
            cpu_hold <= 1'b1;
            acknowledge <= 1'b1;
            hold_count <= 3'd0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (request) begin
                        exempt_snapshot <= exempt;
                        state <= CAPTURE;
                    end
                end

                CAPTURE: begin
                    reset_active <= 1'b1;
                    cpu_hold <= 1'b1;
                    hold_count <= 3'd0;
                    state <= ASSERT_RESET;
                end

                ASSERT_RESET: begin
                    if (hold_count < 3'd4) begin
                        hold_count <= hold_count + 3'd1;
                    end
                    if (hold_count == 3'd4 && &observed_sync) begin
                        acknowledge <= 1'b1;
                        state <= ACKNOWLEDGE;
                    end
                end

                ACKNOWLEDGE: begin
                    if (!request) begin
                        acknowledge <= 1'b0;
                        reset_active <= 1'b0;
                        state <= RELEASE_BLOCKS;
                    end
                end

                RELEASE_BLOCKS: begin
                    if (&released_sync[BLOCKS-1:0]) begin
                        acknowledge <= 1'b0;
                        cpu_hold <= 1'b0;
                        state <= RELEASE_CPU;
                    end
                end

                RELEASE_CPU: begin
                    if (&released_sync[BLOCKS +: CPU_BLOCKS]) begin
                        state <= IDLE;
                    end
                end

                default: begin
                    state <= RELEASE_BLOCKS;
                    cpu_hold <= 1'b1;
                end
            endcase
        end
    end
endmodule
