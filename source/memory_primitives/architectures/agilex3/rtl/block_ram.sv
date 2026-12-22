// block_ram for Agilex 3 parts, built from M20K blocks. Ports, parameters and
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

    // Quartus builds a writable memory with nonzero power-up contents from
    // flip-flops. With INIT_FILE, a read-only memory therefore holds the image, and
    // each lane stored here has a top bit that a write sets. Zeros at power-up
    // mark every lane as unwritten.
    localparam int WRITTEN = INIT_FILE != "" ? 1 : 0;

    typedef logic [WRITE_LANES-1:0][WRITTEN+LANE_WIDTH-1:0] record_t;

    (* ramstyle = "M20K" *) record_t storage [WORDS];

    // Not always_ff, which would bar the initial block from writing storage.
    always @(posedge clk) begin
        for (int lane = 0; lane < WRITE_LANES; lane++) begin
            if (write_enable[lane]) begin
                storage[write_address][lane] <= (WRITTEN + LANE_WIDTH)'({1'b1, write_data[LANE_WIDTH*lane +: LANE_WIDTH]});
            end
        end
    end

    record_t [READ_PORTS-1:0] stored;

    for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
        always_ff @(posedge clk) begin
            if (read_enable[port]) begin
                stored[port] <= storage[read_address[port]];
            end
        end
    end

    if (INIT_FILE != "") begin : loaded
        localparam int ENTRIES = WIDTH / INIT_WIDTH; // file entries in a word

        (* romstyle = "M20K" *) logic [WIDTH-1:0] contents [WORDS];

        initial begin
            logic [INIT_WIDTH-1:0] image [WORDS*ENTRIES];
            logic [WIDTH-1:0] word;

            $readmemh(INIT_FILE, image);
            // Synthesis keeps these contents only when each assignment sets a whole word.
            for (int index = 0; index < WORDS; index++) begin
                for (int entry = 0; entry < ENTRIES; entry++) begin
                    word[INIT_WIDTH*entry +: INIT_WIDTH] = image[ENTRIES*index + entry];
                end
                contents[index] = word;
                storage[index] = '0;
            end
        end

        for (genvar port = 0; port < READ_PORTS; port++) begin : read_port
            logic [WIDTH-1:0] initial_word;

            always_ff @(posedge clk) begin
                if (read_enable[port]) begin
                    initial_word <= contents[read_address[port]];
                end
            end

            for (genvar lane = 0; lane < WRITE_LANES; lane++) begin : select
                assign read_data[port][LANE_WIDTH*lane +: LANE_WIDTH] = stored[port][lane][LANE_WIDTH]
                    ? stored[port][lane][LANE_WIDTH-1:0] : initial_word[LANE_WIDTH*lane +: LANE_WIDTH];
            end
        end
    end
    else begin : unloaded
        assign read_data = stored;
    end
endmodule
