// block_ram for AMD 7-series parts, built from block RAM. Ports, parameters and
// behavior are the contract in source/memory_primitives/block_ram/rtl/block_ram.sv.
module block_ram #(
    parameter int WIDTH = 32,
    parameter int WORDS = 512,
    parameter int READ_PORTS = 1,
    parameter int WRITE_LANES = 1,
    parameter string INIT_FILE = "",
    parameter int INIT_WIDTH = WIDTH,
    localparam int ADDRESS_WIDTH = WORDS > 1 ? $clog2(WORDS) : 1
) (
    input logic clk,
    input logic [WRITE_LANES-1:0] write_enable,
    input logic [ADDRESS_WIDTH-1:0] write_address,
    input logic [WIDTH-1:0] write_data,
    input logic [READ_PORTS-1:0] read_enable,
    input logic [READ_PORTS-1:0][ADDRESS_WIDTH-1:0] read_address,
    output logic [READ_PORTS-1:0][WIDTH-1:0] read_data
);
    localparam int LANE_WIDTH = WIDTH / WRITE_LANES;

    if (WIDTH < 1 || WORDS < 1 || READ_PORTS < 1 || WRITE_LANES < 1 || WIDTH % WRITE_LANES != 0 ||
            INIT_WIDTH < 1 || WIDTH % INIT_WIDTH != 0) begin : invalid_geometry
        $error("block_ram: WIDTH=%0d WORDS=%0d READ_PORTS=%0d WRITE_LANES=%0d INIT_WIDTH=%0d is out of range",
            WIDTH, WORDS, READ_PORTS, WRITE_LANES, INIT_WIDTH);
    end

    (* ram_style = "block" *) logic [WIDTH-1:0] storage [WORDS];

    if (INIT_FILE != "") begin : initialize
        localparam int ENTRIES = WIDTH / INIT_WIDTH; // file entries in a word

        initial begin
            logic [INIT_WIDTH-1:0] image [WORDS*ENTRIES];
            logic [WIDTH-1:0] word;

            $readmemh(INIT_FILE, image);
            // Synthesis keeps these contents only when each assignment sets a whole word.
            for (int index = 0; index < WORDS; index++) begin
                for (int entry = 0; entry < ENTRIES; entry++) begin
                    word[INIT_WIDTH*entry +: INIT_WIDTH] = image[ENTRIES*index + entry];
                end
                storage[index] = word;
            end
        end
    end

    // Not always_ff, which would bar the initial block from writing storage.
    always @(posedge clk) begin
        for (int lane = 0; lane < WRITE_LANES; lane++) begin
            if (write_enable[lane]) begin
                storage[write_address][LANE_WIDTH*lane +: LANE_WIDTH] <= write_data[LANE_WIDTH*lane +: LANE_WIDTH];
            end
        end
    end

    for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
        always_ff @(posedge clk) begin
            if (read_enable[port]) begin
                read_data[port] <= storage[read_address[port]];
            end
        end
    end
endmodule
