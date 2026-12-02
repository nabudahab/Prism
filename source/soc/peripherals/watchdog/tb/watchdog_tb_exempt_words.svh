// A watchdog with two EXEMPT words receives masked writes and reset acknowledgments, one
// after and one during the counting-part reset. Check the request-edge snapshot and
// retained reset cause.
// Run: make sim source/soc/peripherals/watchdog/component.toml BENCH=watchdog_tb

        localparam logic [31:0] BASE_ADDRESS = 32'h50060108;
        localparam int CONTROL = 0;
        localparam int TIMEOUT = 4;
        localparam int RESET_CAUSE = 32;
        localparam int EXEMPT0 = 36;
        localparam int EXEMPT1 = 40;
        localparam logic [1:0][31:0] INSTALLED = 64'h0000000200000001;
        bit done = 0;
        logic clk = 0;
        logic counting_n_rst = 0;
        logic board_n_rst = 0;
        logic acknowledge = 0;
        logic request;
        logic interrupt;
        logic [1:0][31:0] snapshot;
        logic [31:0] value; // last word read by access
        logic valid = 0;
        logic write = 0;
        logic [31:0] address = 0;
        logic [7:0] byte_enable = 0;
        logic [63:0] write_data = 0;
        logic ready;
        logic error;
        logic [63:0] read_data;
        mmio_if bus();

        always #5 begin
            if (!done) begin
                clk = !clk;
            end
        end

        // The tasks drive these variables; Verilator does not resolve interface
        // members from tasks declared in a generate block.
        assign bus.clk = clk;
        assign bus.n_rst = counting_n_rst;
        assign bus.valid = valid;
        assign bus.write = write;
        assign bus.address = address;
        assign bus.byte_enable = byte_enable;
        assign bus.write_data = write_data;
        assign ready = bus.ready;
        assign error = bus.error;
        assign read_data = bus.read_data;
        watchdog #(.BASE_ADDRESS(BASE_ADDRESS), .EXEMPT_WORDS(2), .EXEMPT_MASK(INSTALLED)) dut (
            .bus(bus), .board_n_rst(board_n_rst), .reset_acknowledge(acknowledge),
            .reset_request(request), .irq(interrupt), .exempt(snapshot)
        );

        // One register word per beat; odd words use byte lanes 7:4. The DUT
        // completes each access in its request cycle.
        task automatic access(input bit write_access, input int offset, input logic [31:0] data);
            @(negedge clk);
            address = BASE_ADDRESS + 32'(offset & ~7);
            byte_enable = offset % 8 == 0 ? 8'h0f : 8'hf0;
            write_data = offset % 8 == 0 ? {32'b0, data} : {data, 32'b0};
            write = write_access;
            valid = 1;
            #1;
            if (!ready || error) begin
                $fatal(1, "EXEMPT case access error write=%0d offset=%0d", write_access, offset);
            end

            value = offset % 8 == 0 ? read_data[31:0] : read_data[63:32];
            @(negedge clk);
            valid = 0;
        endtask

        task automatic expect_word(input int offset, input logic [31:0] expected);
            access(0, offset, 0);
            if (value != expected) begin
                $fatal(1, "EXEMPT case offset %0d read %08x, expected %08x", offset, value, expected);
            end
        endtask

        initial begin
            repeat (3) begin
                @(negedge clk);
            end
            board_n_rst = 1;
            counting_n_rst = 1;
            access(1, EXEMPT0, '1);
            access(1, EXEMPT1, '1);
            expect_word(EXEMPT0, 32'h00000001);
            expect_word(EXEMPT1, 32'h00000002);
            access(1, TIMEOUT, 4);
            access(1, CONTROL, 3);
            wait (request);
            if (snapshot != INSTALLED) begin
                $fatal(1, "Request edge captured EXEMPT %016x", snapshot);
            end

            // Writes after the request change the registers, not the captured snapshot.
            access(1, EXEMPT0, 0);
            if (snapshot != INSTALLED) begin
                $fatal(1, "EXEMPT write changed the captured snapshot");
            end

            // bus.n_rst resets the counting part only; the request, cause and EXEMPT survive.
            counting_n_rst = 0;
            repeat (10) begin
                @(negedge clk);
            end
            counting_n_rst = 1;
            if (!request) begin
                $fatal(1, "Counting reset dropped reset_request");
            end

            expect_word(RESET_CAUSE, 32'h00000001);
            expect_word(EXEMPT0, 32'h00000000);
            expect_word(EXEMPT1, 32'h00000002);
            acknowledge = 1;
            @(negedge clk);
            acknowledge = 0;
            if (request) begin
                $fatal(1, "reset_request ignored reset_acknowledge");
            end

            // board_n_rst clears the board-domain state asynchronously.
            board_n_rst = 0;
            #1;
            if (snapshot != 0) begin
                $fatal(1, "Board reset kept the EXEMPT snapshot");
            end

            @(negedge clk);
            board_n_rst = 1;
            expect_word(RESET_CAUSE, 32'h00000000);
            expect_word(EXEMPT0, 32'h00000000);
            expect_word(EXEMPT1, 32'h00000000);

            // The sequencer acknowledges while it holds the counting-part reset, so
            // the request must fall with bus.n_rst still low. A counting reset first
            // clears EXPIRED, which otherwise refuses a reset-enabled start.
            @(negedge clk);
            counting_n_rst = 0;
            @(negedge clk);
            counting_n_rst = 1;
            access(1, TIMEOUT, 4);
            access(1, CONTROL, 3);
            wait (request);
            @(negedge clk);
            counting_n_rst = 0;
            repeat (3) begin
                @(negedge clk);
            end
            if (!request) begin
                $fatal(1, "Counting reset dropped the second reset_request");
            end

            acknowledge = 1;
            @(negedge clk);
            acknowledge = 0;
            #1;
            if (request) begin
                $fatal(1, "reset_request ignored reset_acknowledge during the counting reset");
            end

            @(negedge clk);
            if (request) begin
                $fatal(1, "reset_request returned during the counting reset");
            end

            counting_n_rst = 1;
            expect_word(RESET_CAUSE, 32'h00000001);
            $display("CASE exempt_words: masked EXEMPT words, request snapshot, acknowledge and reset ownership");
            done = 1;
        end
