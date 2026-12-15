`timescale 1ns/1ps

// lut_ram in six trials, one DUT each, against an array model. Trial key
// (WIDTH, ADDRESS_WIDTH, READ_PORTS): (1,1,1), (37,5,1), (12,4,2), (200,3,2),
// (8,2,4), (5,16,2), from the smallest depth to the largest.
// Stimulus: every word is written once in address order, then random writes
// with probability 1/2 and random read addresses, one read in four at the
// address presented for writing. Inputs change on the falling edge, and the
// read addresses change a second time before the rising edge, so a read that
// waits for a clock edge fails. Only written words are compared.
// Each trial compares every read port before each rising edge, when a word
// being written must still read as its old value, and after it. It must see
// 200 reads of a word being written and 200 of a presented address without
// write_enable.
// Run: make sim source/core_tiles/minor/core.toml BENCH=lut_ram_tb
module lut_ram_tb;
    localparam int TRIALS = 6;
    localparam int WIDTHS [TRIALS] = '{1, 37, 12, 200, 8, 5};
    localparam int ADDRESS_WIDTHS [TRIALS] = '{1, 5, 4, 3, 2, 16};
    localparam int PORTS [TRIALS] = '{1, 1, 2, 2, 4, 2};
    localparam int CYCLES = (1 << 16) + 4000; // the deepest trial's first writes, then random ones

    logic clk = 1'b0;
    int errors = 0;
    int written_reads [TRIALS]; // reads of the word the coming edge writes
    int idle_reads [TRIALS]; // reads of write_address without write_enable

    always #5 clk = !clk;

    for (genvar trial = 0; trial < TRIALS; trial++) begin : trials
        localparam int WIDTH = WIDTHS[trial];
        localparam int ADDRESS_WIDTH = ADDRESS_WIDTHS[trial];
        localparam int READ_PORTS = PORTS[trial];
        localparam int ROWS = 1 << ADDRESS_WIDTH;

        typedef logic [WIDTH-1:0] word_t;
        typedef logic [ADDRESS_WIDTH-1:0] address_t;

        logic write_enable = 1'b0;
        address_t write_address = '0;
        word_t write_data = '0;
        address_t [READ_PORTS-1:0] read_address = '0;
        word_t [READ_PORTS-1:0] read_data;

        word_t model [ROWS];
        logic written [ROWS] = '{default: 1'b0};
        int step = 0;

        lut_ram #(
            .WIDTH(WIDTH),
            .ADDRESS_WIDTH(ADDRESS_WIDTH),
            .READ_PORTS(READ_PORTS)
        ) dut (
            .clk(clk),
            .write_enable(write_enable),
            .write_address(write_address),
            .write_data(write_data),
            .read_address(read_address),
            .read_data(read_data)
        );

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
                addresses[port] = $urandom_range(3) == 0 ? write_address : address_t'($urandom());
            end
            return addresses;
        endfunction

        task automatic compare(input string moment);
            for (int port = 0; port < READ_PORTS; port++) begin
                if (written[read_address[port]] && read_data[port] !== model[read_address[port]]) begin
                    $error("lut_ram_tb: trial %0d (%0d,%0d,%0d) step %0d %s: port %0d address %h reads %h, expected %h",
                        trial, WIDTH, ADDRESS_WIDTH, READ_PORTS, step, moment, port, read_address[port],
                        read_data[port], model[read_address[port]]);
                    errors++;
                end
            end
        endtask

        always @(negedge clk) begin
            write_enable = step < ROWS || $urandom_range(1) == 0;
            write_address = step < ROWS ? address_t'(step) : address_t'($urandom());
            write_data = random_word();
            read_address = random_reads();
            #1;
            compare("after the falling edge");
            read_address = random_reads();
            #1;
            compare("before the rising edge");
            for (int port = 0; port < READ_PORTS; port++) begin
                if (written[write_address] && read_address[port] == write_address) begin
                    if (write_enable) begin
                        written_reads[trial]++;
                    end
                    else begin
                        idle_reads[trial]++;
                    end
                end
            end
        end

        always @(posedge clk) begin
            if (write_enable) begin
                model[write_address] = write_data;
                written[write_address] = 1'b1;
            end
            #1;
            compare("after the rising edge");
            step++;
        end
    end

    initial begin
        repeat (CYCLES) @(posedge clk);
        #2;
        for (int trial = 0; trial < TRIALS; trial++) begin
            $display("lut_ram_tb: trial %0d: %0d reads of a word being written, %0d without write_enable", trial,
                written_reads[trial], idle_reads[trial]);
            if (written_reads[trial] < 200 || idle_reads[trial] < 200) begin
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
