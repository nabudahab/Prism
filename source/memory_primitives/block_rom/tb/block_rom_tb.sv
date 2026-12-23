`timescale 1ns/1ps

// block_rom in five trials, one DUT each. Trial key (WIDTH, WORDS, image
// loaded): (64,1024,no), (32,5,no), (16,1,no), (24,100,yes) and (8,48,yes).
// block_rom_image.dat holds 48 bytes, so the image fills all words of the last
// trial and 16 of the one before it.
// Each trial reads every word in address order, then random words with
// read_enable low on one edge in four. It checks FIRST_WORD, FILL, image entry
// order, the entries a short image leaves in place and that read_data holds
// while read_enable is low.
// Run: make sim source/memory_primitives/block_rom/component.toml BENCH=block_rom_tb
module block_rom_tb;
    localparam int TRIALS = 5;
    localparam int WIDTHS [TRIALS] = '{64, 32, 16, 24, 8};
    localparam int DEPTHS [TRIALS] = '{1024, 5, 1, 100, 48};
    localparam int IMAGE_WORDS [TRIALS] = '{0, 0, 0, 16, 48};
    localparam int CYCLES = 1024 + 1000; // the deepest trial's ordered reads, then random ones

    logic clk = 1'b1; // the first edge falls
    int errors = 0;
    int holds [TRIALS]; // edges that keep a read word

    always #5 clk = !clk;

    function automatic string image_path(input string source_path);
        for (int i = source_path.len() - 1; i >= 0; i--) begin
            if (source_path[i] == "/") begin
                return {source_path.substr(0, i), "block_rom_image.dat"};
            end
        end
        return "block_rom_image.dat";
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int WIDTH = WIDTHS[trial];
        localparam int WORDS = DEPTHS[trial];
        localparam int LOADED = IMAGE_WORDS[trial];
        localparam int ADDRESS_WIDTH = WORDS > 1 ? $clog2(WORDS) : 1;
        localparam logic [WIDTH-1:0] FILL = WIDTH'(64'h0000_0013_8421_c0de);
        localparam logic [WIDTH-1:0] FIRST_WORD = WIDTH'(64'h1357_9bdf_0246_8ace);

        logic read_enable = 1'b0;
        logic [ADDRESS_WIDTH-1:0] read_address = '0;
        logic [WIDTH-1:0] read_data;
        logic [WIDTH-1:0] expected;
        int step = 0;

        block_rom #(
            .WIDTH(WIDTH),
            .WORDS(WORDS),
            .INIT_FILE(LOADED > 0 ? image_path(`__FILE__) : ""),
            .INIT_WIDTH(LOADED > 0 ? 8 : WIDTH),
            .FILL(FILL),
            .FIRST_WORD(FIRST_WORD)
        ) dut (
            .clk(clk),
            .read_enable(read_enable),
            .read_address(read_address),
            .read_data(read_data)
        );

        function automatic logic [WIDTH-1:0] contents(input int index);
            logic [WIDTH-1:0] word;

            word = index == 0 ? FIRST_WORD : FILL;
            for (int entry = 0; index < LOADED && entry < WIDTH / 8; entry++) begin
                word[8*entry +: 8] = 8'(37 * (WIDTH / 8 * index + entry) + 11);
            end
            return word;
        endfunction

        always @(negedge clk) begin
            read_enable = step < WORDS || $urandom_range(3) != 0;
            read_address = step < WORDS ? ADDRESS_WIDTH'(step) : ADDRESS_WIDTH'($urandom_range(WORDS - 1));
        end

        always @(posedge clk) begin
            if (read_enable) begin
                expected = contents(int'(read_address));
            end
            else begin
                holds[trial]++;
            end
            #1;
            if (read_data !== expected) begin
                $error("block_rom_tb: trial %0d (%0d,%0d) step %0d: address %h reads %h, expected %h",
                    trial, WIDTH, WORDS, step, read_address, read_data, expected);
                errors++;
            end
            step++;
        end
    end

    initial begin
        repeat (CYCLES) @(posedge clk);
        #2;
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("block_rom_tb: trial %0d: holds %0d", trial, holds[trial]);
            if (holds[trial] < 100) begin
                $error("block_rom_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "block_rom_tb: %0d errors", errors);
        end
        $display("block_rom_tb: PASS");
        $finish;
    end
endmodule
