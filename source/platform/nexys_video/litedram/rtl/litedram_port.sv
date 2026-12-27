// Serves one held 64-bit Prism beat on clk from a 128-bit classic Wishbone
// cycle or the spare half of a read. Wishbone addresses count 16-byte bursts
// in 512 MiB. Warm reset cancels the reply while the captured cycle drains.
// Only the controller reset can abort a Wishbone cycle.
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
    output logic [24:0] address,
    output logic [15:0] lanes,
    output logic [127:0] data,
    input logic ack,
    input logic error,
    input logic [127:0] result
);
    logic capture;
    logic owned;
    logic finished;
    logic upper_half;
    logic [63:0] payload;
    logic legal;
    logic local_reply; // a hit or an invalid address completes without Wishbone
    logic rejected;
    logic spare_hit;
    logic same_burst;
    logic spare_valid;
    logic [25:0] spare_address; // 8-byte word address of the unused read half
    logic [63:0] spare_data;

    assign capture = controller_n_rst && mem_n_rst && mem_valid && !cycle && !local_reply;
    assign legal = mem_address[31:29] == 0 && mem_address[2:0] == 0;
    assign same_burst = mem_address[28:4] == spare_address[25:1];
    assign spare_hit = spare_valid && same_burst && mem_address[3] == spare_address[0];
    assign finished = cycle && (ack || error);
    assign mem_complete = (finished || local_reply) && owned && mem_n_rst && controller_n_rst;
    assign mem_error = mem_complete && (local_reply ? rejected : error);
    assign mem_read_data = local_reply ? spare_data : (upper_half ? result[127:64] : result[63:0]);
    assign data = {payload, payload};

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
            cycle <= legal && (mem_write || !spare_hit);
            address <= mem_address[28:4];
            upper_half <= mem_address[3];
            lanes <= mem_address[3] ? {mem_byte_enable, 8'b0} : {8'b0, mem_byte_enable};
            payload <= mem_write_data;
            write <= mem_write;
        end

        local_reply <= capture && (!legal || (!mem_write && spare_hit));
        if (capture) begin
            rejected <= !legal;
        end
    end

    // The RAM port serializes every hart, write-back and DMA beat here. Any
    // write to this burst invalidates before it enters Wishbone. Subsequent
    // reads to the burst follow it through the same LiteDRAM bank queue.
    // A failed or cancelled read supplies no data for a later request.
    always_ff @(posedge clk or negedge mem_n_rst) begin
        if (!mem_n_rst) begin
            spare_valid <= 1'b0;
        end
        else if (!controller_n_rst || (finished && error) ||
                 (capture && (!legal || (mem_write && same_burst)))) begin
            spare_valid <= 1'b0;
        end
        else if (finished && !write && owned) begin
            spare_valid <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        if (finished && !write) begin
            spare_address <= {address, !upper_half};
            spare_data <= upper_half ? result[63:0] : result[127:64];
        end
    end
endmodule
