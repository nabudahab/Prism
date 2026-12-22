`timescale 1ns/1ps

// lut_ram in ten trials, one DUT each, against an array model. Trial key
// (WIDTH, ADDRESS_WIDTH, READ_PORTS, INITIAL_COUNT): (1,1,1,0), (37,5,1,0),
// (220,3,2,0), (190,4,1,0), (109,5,4,0), (48,9,1,0), (8,10,1,0), (5,16,2,0),
// (32,5,2,32) with every word initialized, and (12,4,2,3) with three.
// Stimulus: read port 0 reads the initial words in address order before any
// write, every word is written once in address order, then random writes with
// probability 1/2. One random write in four repeats the last written address.
// Of the reads, one in four uses the address presented for writing and one in
// four the last written address. Inputs change on the falling edge, and the
// read addresses change a second time before the rising edge, so a read that
// waits for a clock edge fails. Only initialized or written words are compared.
// Each trial compares every read port before each rising edge, when a word
// being written must still read as its old value, and after it. It must see
// 200 reads of a word being written, 200 of a presented address without
// write_enable and 200 in the cycle after the word's write.
// Run: make sim source/memory_primitives/lut_ram/component.toml BENCH=lut_ram_tb
module lut_ram_tb;
    localparam int TRIALS = 10;
    localparam int WIDTHS [TRIALS] = '{1, 37, 220, 190, 109, 48, 8, 5, 32, 12};
    localparam int ADDRESS_WIDTHS [TRIALS] = '{1, 5, 3, 4, 5, 9, 10, 16, 5, 4};
    localparam int PORTS [TRIALS] = '{1, 1, 2, 1, 4, 1, 1, 2, 2, 2};
    localparam int INITIAL_COUNTS [TRIALS] = '{0, 0, 0, 0, 0, 0, 0, 0, 32, 3};
    localparam int CYCLES = (1 << 16) + 4000; // the deepest trial's first writes, then random ones

    logic clk = 1'b1; // the first edge falls
    int errors = 0;
    int written_reads [TRIALS]; // reads of the word the coming edge writes
    int idle_reads [TRIALS]; // reads of write_address without write_enable
    int fresh_reads [TRIALS]; // reads of the word the last edge wrote
    int initial_reads [TRIALS]; // reads of an initial word before its first write

    always #5 clk = !clk;

    // Up to 32 words of up to 256 bits, packed at the given width. Word 0 is
    // zero, as in a register file, and every other word differs.
    function automatic logic [32*256-1:0] initial_bits(input int width);
        logic [32*256-1:0] bits;

        bits = '0;
        for (int index = 1; index < 32; index++) begin
            for (int position = 0; position < width; position++) begin
                bits[width*index + position] = 1'((index * 32'h9e37_79b1) >> (position % 32));
            end
        end
        return bits;
    endfunction

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int WIDTH = WIDTHS[trial];
        localparam int ADDRESS_WIDTH = ADDRESS_WIDTHS[trial];
        localparam int READ_PORTS = PORTS[trial];
        localparam int INITIAL_COUNT = INITIAL_COUNTS[trial];
        localparam int ROWS = 1 << ADDRESS_WIDTH;

        typedef logic [WIDTH-1:0] word_t;
        typedef logic [ADDRESS_WIDTH-1:0] address_t;
        localparam int LISTED = INITIAL_COUNT > 0 ? INITIAL_COUNT : 1; // INITIAL_WORDS has at least one word
        localparam logic [LISTED-1:0][WIDTH-1:0] INITIAL_WORDS = (LISTED*WIDTH)'(initial_bits(WIDTH));

        logic write_enable = 1'b0;
        address_t write_address = '0;
        word_t write_data = '0;
        address_t [READ_PORTS-1:0] read_address = '0;
        word_t [READ_PORTS-1:0] read_data;

        word_t model [ROWS];
        logic known [ROWS]; // the word is initialized or written
        logic last_written = 1'b0; // the last edge wrote last_address
        address_t last_address = '0;
        int step = 0;

        lut_ram #(
            .WIDTH(WIDTH),
            .ADDRESS_WIDTH(ADDRESS_WIDTH),
            .READ_PORTS(READ_PORTS),
            .INITIAL_COUNT(INITIAL_COUNT),
            .INITIAL_WORDS(INITIAL_WORDS)
        ) dut (
            .clk(clk),
            .write_enable(write_enable),
            .write_address(write_address),
            .write_data(write_data),
            .read_address(read_address),
            .read_data(read_data)
        );

        initial begin
            for (int index = 0; index < ROWS; index++) begin
                known[index] = index < INITIAL_COUNT;
                if (index < INITIAL_COUNT) begin
                    model[index] = INITIAL_WORDS[index];
                end
            end
        end

        function automatic word_t random_word();
            word_t value;

            for (int index = 0; index < WIDTH; index++) begin
                value[index] = 1'($urandom());
            end
            return value;
        endfunction

        function automatic address_t [READ_PORTS-1:0] random_reads();
            address_t [READ_PORTS-1:0] addresses;

            for (int port = 0; port < READ_PORTS; port++) begin
                case ($urandom_range(3))
                    0: begin
                        addresses[port] = write_address;
                    end

                    1: begin
                        addresses[port] = last_address;
                    end

                    default: begin
                        addresses[port] = address_t'($urandom());
                    end
                endcase
            end
            if (step < INITIAL_COUNT) begin
                addresses[0] = address_t'(step);
            end
            return addresses;
        endfunction

        task automatic compare(input string moment);
            for (int port = 0; port < READ_PORTS; port++) begin
                if (known[read_address[port]] && read_data[port] !== model[read_address[port]]) begin
                    $error("lut_ram_tb: trial %0d (%0d,%0d,%0d,%0d) step %0d %s: port %0d address %h reads %h, expected %h",
                        trial, WIDTH, ADDRESS_WIDTH, READ_PORTS, INITIAL_COUNT, step, moment, port,
                        read_address[port], read_data[port], model[read_address[port]]);
                    errors++;
                end
            end
        endtask

        always @(negedge clk) begin
            int row;

            row = step - INITIAL_COUNT;
            write_enable = row >= 0 && (row < ROWS || $urandom_range(1) == 0);
            write_address = $urandom_range(3) == 0 ? last_address : address_t'($urandom());
            if (row < ROWS) begin
                write_address = address_t'(row);
            end
            write_data = random_word();
            read_address = random_reads();
            #1;
            compare("after the falling edge");
            read_address = random_reads();
            #1;
            compare("before the rising edge");
            for (int port = 0; port < READ_PORTS; port++) begin
                if (known[write_address] && read_address[port] == write_address) begin
                    if (write_enable) begin
                        written_reads[trial]++;
                    end
                    else begin
                        idle_reads[trial]++;
                    end
                end
                if (last_written && read_address[port] == last_address) begin
                    fresh_reads[trial]++;
                end
            end
            if (step < INITIAL_COUNT) begin
                initial_reads[trial]++;
            end
        end

        always @(posedge clk) begin
            if (write_enable) begin
                model[write_address] = write_data;
                known[write_address] = 1'b1;
                last_address = write_address;
            end
            last_written = write_enable;
            #1;
            compare("after the rising edge");
            step++;
        end
    end

    initial begin
        repeat (CYCLES) @(posedge clk);
        #2;
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("lut_ram_tb: trial %0d: reads of a word being written %0d, without write_enable %0d, after its write %0d, initial %0d",
                trial, written_reads[trial], idle_reads[trial], fresh_reads[trial], initial_reads[trial]);
            if (written_reads[trial] < 200 || idle_reads[trial] < 200 || fresh_reads[trial] < 200 ||
                    initial_reads[trial] != INITIAL_COUNTS[trial]) begin
                $error("lut_ram_tb: trial %0d lacks coverage", trial);
                errors++;
            end
        end
        if (errors != 0) begin
            $fatal(1, "lut_ram_tb: %0d errors", errors);
        end
        $display("lut_ram_tb: PASS");
        $finish;
    end
endmodule
