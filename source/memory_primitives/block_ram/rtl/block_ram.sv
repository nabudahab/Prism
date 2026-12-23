// Large RAM with one write port and READ_PORTS clocked read ports, all on clk.
// Each of the WORDS words has WIDTH bits in WRITE_LANES equal write lanes.
//
// Read: a rising clk edge with read_enable[p] loads read_data[p] with the word at
// read_address[p]. read_data[p] holds its value while read_enable[p] is low.
// Write: a rising clk edge stores each lane of write_data whose write_enable bit
// is set. An edge that reads and writes the same word returns the old word.
// Addresses must be below WORDS.
// Power-up: with INIT_FILE, $readmemh loads INIT_WIDTH-bit entries, the lowest
// bits of each word first. Other words are unspecified until their first write,
// and read_data until its first read. There is no reset.
//
// This is the portable version of the module; the architecture that a platform
// names can replace it with its own file. Benches read word n of the portable
// version as <instance>.storage[n].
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

    logic [WIDTH-1:0] storage [WORDS];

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
