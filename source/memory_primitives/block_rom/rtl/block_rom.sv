// Read-only memory of WORDS words of WIDTH bits with one clocked read port.
//
// Read: a rising clk edge with read_enable loads read_data with the word at
// read_address, which must be below WORDS. read_data holds its value while
// read_enable is low, and is unspecified until the first read.
// Contents: word 0 is FIRST_WORD and every other word is FILL. With INIT_FILE,
// $readmemh then loads INIT_WIDTH-bit entries over them, the lowest bits of each
// word first, and a short file leaves the remaining entries in place.
//
// This is the portable version of the module; the architecture that a platform
// names can replace it with its own file. Benches read word n of the portable
// version as <instance>.storage[n].
module block_rom #(
    parameter int WIDTH = 32,
    parameter int WORDS = 512,
    parameter string INIT_FILE = "",
    parameter int INIT_WIDTH = WIDTH,
    parameter logic [WIDTH-1:0] FILL = '0,
    parameter logic [WIDTH-1:0] FIRST_WORD = FILL,
    localparam int ADDRESS_WIDTH = WORDS > 1 ? $clog2(WORDS) : 1
) (
    input logic clk,
    input logic read_enable,
    input logic [ADDRESS_WIDTH-1:0] read_address,
    output logic [WIDTH-1:0] read_data
);
    localparam int ENTRIES = WIDTH / INIT_WIDTH; // file entries in a word

    if (WIDTH < 1 || WORDS < 1 || INIT_WIDTH < 1 || WIDTH % INIT_WIDTH != 0) begin : invalid_geometry
        $error("block_rom: WIDTH=%0d WORDS=%0d INIT_WIDTH=%0d is out of range", WIDTH, WORDS, INIT_WIDTH);
    end

    logic [WIDTH-1:0] storage [WORDS];

    initial begin : initialize
        logic [INIT_WIDTH-1:0] image [WORDS*ENTRIES];
        logic [WIDTH-1:0] word;

        for (int index = 0; index < WORDS; index++) begin
            for (int entry = 0; entry < ENTRIES; entry++) begin
                image[ENTRIES*index + entry] = FILL[INIT_WIDTH*entry +: INIT_WIDTH];
            end
        end

        for (int entry = 0; entry < ENTRIES; entry++) begin
            image[entry] = FIRST_WORD[INIT_WIDTH*entry +: INIT_WIDTH];
        end

        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, image);
        end

        // Synthesis keeps these contents only when each assignment sets a whole word.
        for (int index = 0; index < WORDS; index++) begin
            for (int entry = 0; entry < ENTRIES; entry++) begin
                word[INIT_WIDTH*entry +: INIT_WIDTH] = image[ENTRIES*index + entry];
            end
            storage[index] = word;
        end
    end

    always_ff @(posedge clk) begin
        if (read_enable) begin
            read_data <= storage[read_address];
        end
    end
endmodule
