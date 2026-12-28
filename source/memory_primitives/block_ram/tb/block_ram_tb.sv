`timescale 1ns/1ps

// block_ram in seven trials, one DUT each, against an array model. Trial key
// (WIDTH, WORDS, READ_PORTS, WRITE_LANES, image loaded): (57,16,1,1,no),
// (32,512,1,4,no), (64,8192,2,8,no), (8,5,2,1,no), (72,1,1,1,no),
// (24,100,3,3,yes) and (8,48,1,1,yes). block_ram_image.dat holds 48 bytes, so
// the image fills all words of the last trial and 16 of the one before it.
// Stimulus: port 0 reads the image words in address order before any write,
// every word is written once in address order, then random writes, lanes and
// reads. Each port ends with 200 pairs of a read during a write and a hold
// during the next write. Inputs change on the falling edge. Only loaded or
// written words are compared.
// Each trial checks that an enabled read returns the word as of before its
// edge, that read_data holds while read_enable is low and that unselected lanes
// keep their bits.
// Run: make sim source/memory_primitives/block_ram/component.toml BENCH=block_ram_tb
module block_ram_tb;
    localparam int TRIALS = 7;
    localparam int WIDTHS [TRIALS] = '{57, 32, 64, 8, 72, 24, 8};
    localparam int DEPTHS [TRIALS] = '{16, 512, 8192, 5, 1, 100, 48};
    localparam int PORTS [TRIALS] = '{1, 1, 2, 2, 1, 3, 1};
    localparam int LANES [TRIALS] = '{1, 4, 8, 1, 1, 3, 1};
    localparam int IMAGE_WORDS [TRIALS] = '{0, 0, 0, 0, 0, 16, 48};
    localparam int RANDOM_END = 8192 + 4000; // the deepest trial's first writes, then random ones
    localparam int PAIRS = 200;
    localparam int CYCLES = RANDOM_END + 2 * PAIRS;

    logic clk = 1'b1; // the first edge falls
    int errors = 0;
    int written_reads [TRIALS]; // reads of the word their edge writes
    int holds [TRIALS]; // edges that keep a known read_data
    int image_reads [TRIALS]; // checked reads of a loaded word before its first write

    always #5 clk = !clk;

    function automatic string image_path(input string source_path);
        for (int i = source_path.len() - 1; i >= 0; i--) begin
            if (source_path[i] == "/") begin
                return {source_path.substr(0, i), "block_ram_image.dat"};
            end
        end
        return "block_ram_image.dat";
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int WIDTH = WIDTHS[trial];
        localparam int WORDS = DEPTHS[trial];
        localparam int READ_PORTS = PORTS[trial];
        localparam int WRITE_LANES = LANES[trial];
        localparam int LOADED = IMAGE_WORDS[trial];
        localparam int ADDRESS_WIDTH = WORDS > 1 ? $clog2(WORDS) : 1;
        localparam int LANE_WIDTH = WIDTH / WRITE_LANES;

        typedef logic [WIDTH-1:0] word_t;
        typedef logic [ADDRESS_WIDTH-1:0] address_t;

        logic [WRITE_LANES-1:0] write_enable = '0;
        address_t write_address = '0;
        word_t write_data = '0;
        logic [READ_PORTS-1:0] read_enable = '0;
        address_t [READ_PORTS-1:0] read_address = '0;
        word_t [READ_PORTS-1:0] read_data;

        word_t model [WORDS];
        logic known [WORDS]; // the word is loaded or written
        word_t [READ_PORTS-1:0] expected;
        logic [READ_PORTS-1:0] expected_known = '0;
        int step = 0;

        block_ram #(
            .WIDTH(WIDTH),
            .WORDS(WORDS),
            .READ_PORTS(READ_PORTS),
            .WRITE_LANES(WRITE_LANES),
            .INIT_FILE(LOADED > 0 ? image_path(`__FILE__) : ""),
            .INIT_WIDTH(LOADED > 0 ? 8 : WIDTH)
        ) dut (
            .clk(clk),
            .write_enable(write_enable),
            .write_address(write_address),
            .write_data(write_data),
            .read_enable(read_enable),
            .read_address(read_address),
            .read_data(read_data)
        );

        initial begin
            for (int index = 0; index < WORDS; index++) begin
                known[index] = index < LOADED;
                for (int entry = 0; index < LOADED && entry < WIDTH / 8; entry++) begin
                    model[index][8*entry +: 8] = 8'(37 * (WIDTH / 8 * index + entry) + 11);
                end
            end
        end

        always @(negedge clk) begin
            int row;

            row = step - LOADED;
            write_enable = '0;
            write_address = address_t'($urandom_range(WORDS - 1));
            if (row >= 0 && row < WORDS) begin
                write_enable = '1;
                write_address = address_t'(row);
            end
            else if (row >= WORDS && $urandom_range(3) != 0) begin
                write_enable = WRITE_LANES'($urandom());
            end
            for (int index = 0; index < WIDTH; index++) begin
                write_data[index] = 1'($urandom());
            end
            for (int port = 0; port < READ_PORTS; port++) begin
                read_enable[port] = $urandom_range(3) != 0;
                read_address[port] = $urandom_range(3) == 0 ? write_address : address_t'($urandom_range(WORDS - 1));
            end
            if (row < 0) begin
                read_enable[0] = 1'b1;
                read_address[0] = address_t'(step);
            end
            else if (step >= RANDOM_END) begin
                int phase;

                // Invert the same word twice. Every port sees the old word
                // on the first edge and must hold it over the second.
                phase = step - RANDOM_END;
                write_address = address_t'((phase / 2) % WORDS);
                write_enable = '1;
                write_data = ~model[write_address];
                read_address = {READ_PORTS{write_address}};
                read_enable = {READ_PORTS{!phase[0]}};
            end
        end

        always @(posedge clk) begin
            for (int port = 0; port < READ_PORTS; port++) begin
                if (read_enable[port]) begin
                    expected[port] = model[read_address[port]];
                    expected_known[port] = known[read_address[port]];
                    if (expected_known[port] && write_enable != 0 && read_address[port] == write_address) begin
                        written_reads[trial]++;
                    end
                    if (port == 0 && step < LOADED) begin
                        image_reads[trial]++;
                    end
                end
                else if (expected_known[port]) begin
                    holds[trial]++;
                end
            end
            for (int lane = 0; lane < WRITE_LANES; lane++) begin
                if (write_enable[lane]) begin
                    model[write_address][LANE_WIDTH*lane +: LANE_WIDTH] = write_data[LANE_WIDTH*lane +: LANE_WIDTH];
                end
            end
            if (&write_enable) begin
                known[write_address] = 1'b1;
            end
            #1;
            for (int port = 0; port < READ_PORTS; port++) begin
                if (expected_known[port] && read_data[port] !== expected[port]) begin
                    $error("block_ram_tb: trial %0d (%0d,%0d,%0d,%0d) step %0d: port %0d reads %h, expected %h",
                        trial, WIDTH, WORDS, READ_PORTS, WRITE_LANES, step, port, read_data[port], expected[port]);
                    errors++;
                end
            end
            step++;
        end
    end

    initial begin
        repeat (CYCLES) @(posedge clk);
        #2;
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("block_ram_tb: trial %0d: reads of a word being written %0d, holds %0d, image reads %0d",
                trial, written_reads[trial], holds[trial], image_reads[trial]);
            if (written_reads[trial] < PAIRS || holds[trial] < PAIRS || image_reads[trial] != IMAGE_WORDS[trial]) begin
                $error("block_ram_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "block_ram_tb: %0d errors", errors);
        end
        $display("block_ram_tb: PASS");
        $finish;
    end
endmodule
