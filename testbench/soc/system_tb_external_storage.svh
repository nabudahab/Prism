// Sparse external storage for the application and UART upload cases. Requests
// wait three clocks. The word-indexed preload uses the application's hex image.
// Words outside the image read as zero until written.
logic mem_n_rst;
logic mem_valid;
logic mem_write;
logic [31:0] mem_address;
logic [7:0] mem_byte_enable;
logic [63:0] mem_write_data;
logic mem_complete;
logic mem_error;
logic [63:0] mem_read_data;
logic [1:0] memory_wait;
logic [31:0] words[int unsigned];

initial begin
    if (RAM_IMAGE != "") begin
        $readmemh(RAM_IMAGE, words);
    end
end

assign mem_complete = mem_n_rst && mem_valid && memory_wait == 3;
assign mem_error = mem_complete && mem_address >= soc_config_pkg::RAM_BYTES;
always_comb begin
    mem_read_data[31:0] = words.exists(mem_address >> 2) ? words[mem_address >> 2] : '0;
    mem_read_data[63:32] = words.exists((mem_address >> 2) + 1) ? words[(mem_address >> 2) + 1] : '0;
end

always_ff @(posedge clk or negedge mem_n_rst) begin
    if (!mem_n_rst) begin
        memory_wait <= 0;
    end
    else if (!mem_valid || mem_complete) begin
        memory_wait <= 0;
    end
    else begin
        memory_wait <= memory_wait + 1'b1;
    end
end

// The initial preload also writes words, so this process cannot be always_ff.
always @(posedge clk) begin
    if (mem_complete && !mem_error && mem_write) begin
        for (int lane = 0; lane < 8; lane++) begin
            if (mem_byte_enable[lane]) begin
                if (!words.exists((mem_address + lane) >> 2)) begin
                    words[(mem_address + lane) >> 2] = '0;
                end
                words[(mem_address + lane) >> 2][8*(lane % 4) +: 8] = mem_write_data[8*lane +: 8];
            end
        end
    end
end
