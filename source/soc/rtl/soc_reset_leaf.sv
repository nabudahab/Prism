// Per-block asynchronous assertion and three-edge synchronous release. All
// reset selection precedes release flops; n_rst drives the block's reset pins.
// The board-domain monitor reports a local clock edge under assertion and a
// local edge after release, so stopped clocks cannot acknowledge a sequence.
module soc_reset_leaf (
    input logic clk,
    input logic source_n_rst,
    input logic board_n_rst,
    input logic hold_reset,
    output logic n_rst,
    output logic observed,
    output logic released
);
    wire allow_release = source_n_rst && !hold_reset;
    // Preserve this chain independently of block payload flops; equivalence
    // merging can put a reset source onto an ordinary data path.
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO", KEEP = "TRUE", DONT_TOUCH = "TRUE", MAX_FANOUT = 64 *) logic [2:0] release_sync;

    always_ff @(posedge clk or negedge allow_release) begin
        if (!allow_release) begin
            release_sync <= 3'b000;
        end
        else begin
            release_sync <= {release_sync[1:0], 1'b1};
        end
    end

    assign n_rst = release_sync[2];

    // These witnesses belong to the board-reset domain, independently of the
    // block they observe. Only their synchronized values reach the sequencer.
    always_ff @(posedge clk or negedge board_n_rst) begin
        if (!board_n_rst) begin
            observed <= 1'b0;
            released <= 1'b0;
        end
        else begin
            observed <= hold_reset;
            released <= release_sync[2];
        end
    end
endmodule
