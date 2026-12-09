// One held Prism beat becomes one classic Wishbone cycle on clk. The address
// selects a 64-bit word in 512 MiB. Warm reset cancels the Prism reply while
// the captured cycle drains. Only the controller reset can abort that cycle.
module litedram_port (
    input logic clk,
    input logic controller_n_rst,
    input logic mem_n_rst,
    input logic mem_valid,
    input logic mem_write,
    input logic [31:0] mem_address,
    input logic [7:0] mem_byte_enable,
    input logic [63:0] mem_write_data,
    output logic mem_complete,
    output logic mem_error,
    output logic [63:0] mem_read_data,
    output logic cycle,
    output logic write,
    output logic [25:0] address,
    output logic [7:0] lanes,
    output logic [63:0] data,
    input logic ack,
    input logic error,
    input logic [63:0] result
);
    logic capture;
    logic owned;
    logic finished;

    assign capture = controller_n_rst && mem_n_rst && mem_valid && !cycle;
    assign finished = cycle && (ack || error);
    assign mem_complete = finished && owned && mem_n_rst;
    assign mem_error = mem_complete && error;
    assign mem_read_data = result;

    // Reset can be shorter than a memory clock. Remember cancellation until
    // another request captures, even if a delayed acknowledgement arrives.
    always_ff @(posedge clk or negedge mem_n_rst) begin
        if (!mem_n_rst) begin
            owned <= 1'b0;
        end
        else if (capture) begin
            owned <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (!controller_n_rst || finished) begin
            cycle <= 1'b0;
        end
        else if (capture) begin
            cycle <= 1'b1;
            address <= mem_address[28:3];
            lanes <= mem_byte_enable;
            data <= mem_write_data;
            write <= mem_write;
        end
    end
endmodule
