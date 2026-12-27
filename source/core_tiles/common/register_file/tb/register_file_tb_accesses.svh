// Exercise the interface against an address-ordered model that applies the
// configured reset, constant values and write-port priority.
// Run: make sim source/core_tiles/common/register_file/component.toml
        localparam int N = COUNTS[trial];
        localparam int WIDTH = WIDTHS[trial];
        localparam int READS = READ_COUNTS[trial];
        localparam int WRITES = WRITE_COUNTS[trial];
        localparam int ADDR_WIDTH = ADDRESS_WIDTHS[trial];
        localparam int ADDRESS_SPACE = 1 << ADDR_WIDTH;
        localparam string RESET_MODE = RESET_MODES[trial];
        localparam bit CLEAR_ON_RESET = RESET_MODE != "none";
        localparam bit FORWARD = FORWARDING_MODES[trial];
        localparam bit WRITE_ENABLE_LOW_IN_RESET = trial == 1 || trial == POSITIONAL_TRIAL;
        localparam bit [N-1:0] MASK = N'(MASKS[trial]);
        localparam int CONSTANT_COUNT = $countones(MASK) == 0 ? 1 : $countones(MASK);
        typedef logic [WIDTH-1:0] data_t;
        typedef logic [ADDR_WIDTH-1:0] address_t;
        typedef logic [CONSTANT_COUNT-1:0][WIDTH-1:0] constants_t;

        function automatic data_t pattern(input int seed);
            data_t value;
            value = data_t'(seed);
            value[WIDTH-1] = !seed[0];
            return value;
        endfunction

        localparam data_t FIRST_CONSTANT = (data_t'(1) << (WIDTH - 1)) | data_t'(5);
        localparam bit RISCV_PROFILE = trial < 4 || (trial >= 11 && trial <= 15);
        localparam constants_t VALUES = RISCV_PROFILE ? '0 :
            constants_t'({data_t'(19), data_t'(13), FIRST_CONSTANT});
        logic n_rst = 1'b1;
        data_t expected[N];
        bit step_active;
        int steps;
        int checked_steps;

        register_file_if #(
            .REGISTER_COUNT(N), .DATA_WIDTH(WIDTH), .READ_PORTS(READS),
            .WRITE_PORTS(WRITES), .ADDRESS_WIDTH(ADDR_WIDTH)
        ) rfif();

        if (trial == POSITIONAL_TRIAL) begin : positional_parameters
            register_file #(
                N, WIDTH, READS, WRITES, ADDR_WIDTH, RESET_MODE, FORWARD, MASK, VALUES,
                RAM_CONSTANT_MODES[trial], WRITE_ENABLE_LOW_IN_RESET
            ) dut (.clk(clk), .n_rst(n_rst), .rfif(rfif));
        end
        else begin : named_parameters
            register_file #(
                .REGISTER_COUNT(N), .DATA_WIDTH(WIDTH), .READ_PORTS(READS),
                .WRITE_PORTS(WRITES), .ADDRESS_WIDTH(ADDR_WIDTH),
                .RESET_MODE(RESET_MODE), .FORWARD_WRITES(FORWARD),
                .CONSTANT_MASK(MASK), .CONSTANT_VALUES(VALUES),
                .INIT_RAM_CONSTANTS(RAM_CONSTANT_MODES[trial]),
                .WRITE_ENABLE_LOW_IN_RESET(WRITE_ENABLE_LOW_IN_RESET),
                .BANKED_RAM(trial >= FIRST_BANKED_TRIAL && trial < POSITIONAL_TRIAL)
            ) dut (.clk(clk), .n_rst(n_rst), .rfif(rfif));
        end

        logic [READS-1:0][ADDR_WIDTH-1:0] read_address;
        logic [READS-1:0][WIDTH-1:0] read_data;
        logic [READS-1:0] read_invalid;
        logic [WRITES-1:0][ADDR_WIDTH-1:0] write_address;
        logic [WRITES-1:0][WIDTH-1:0] write_data;
        logic [WRITES-1:0] write_enable;
        logic [WRITES-1:0] write_invalid;

        assign rfif.read_address = read_address;
        assign rfif.write_address = write_address;
        assign rfif.write_data = write_data;
        assign rfif.write_enable = write_enable;
        assign read_data = rfif.read_data;
        assign read_invalid = rfif.read_invalid;
        assign write_invalid = rfif.write_invalid;

        task automatic reset_expected();
            int constant_index;
            constant_index = 0;
            for (int index = 0; index < N; index++) begin
                if (MASK[index]) begin
                    expected[index] = VALUES[constant_index];
                    constant_index++;
                end
                else begin
                    expected[index] = '0;
                end
            end
        endtask

        task automatic check_reads(input bit forward_writes);
            for (int reader = 0; reader < READS; reader++) begin
                int address;
                data_t value;
                address = int'(read_address[reader]);
                value = '0;
                if (address < N) begin
                    value = expected[address];
                    if (forward_writes && !MASK[address]) begin
                        for (int writer = 0; writer < WRITES; writer++) begin
                            if (write_enable[writer] && write_address[writer] == address_t'(address)) begin
                                value = write_data[writer];
                            end
                        end
                    end
                end
                if (read_invalid[reader] !== (address >= N) || read_data[reader] !== value) begin
                    $fatal(1, "Trial %0d: read port %0d address %0d, got %h invalid=%b, expected %h invalid=%b",
                        trial, reader, address, read_data[reader], read_invalid[reader], value, address >= N);
                end
            end
        endtask

        task automatic step();
            step_active = 1'b1;
            steps++;
            @(negedge clk);
            step_active = 1'b0;
        endtask

        task automatic check_step();
            bit writes_allowed;
            writes_allowed = !CLEAR_ON_RESET || n_rst;
            check_reads(FORWARD && writes_allowed);
            for (int writer = 0; writer < WRITES; writer++) begin
                if (write_invalid[writer] !==
                        (write_enable[writer] && int'(write_address[writer]) >= N)) begin
                    $fatal(1, "Trial %0d: incorrect invalid flag on write port %0d", trial, writer);
                end
            end

            @(posedge clk);
            if (!writes_allowed) begin
                reset_expected();
            end
            else begin
                for (int writer = 0; writer < WRITES; writer++) begin
                    int address;
                    address = int'(write_address[writer]);
                    if (write_enable[writer] && address < N && !MASK[address]) begin
                        expected[address] = write_data[writer];
                    end
                end
            end

            #1;
            write_enable = '0;
            #1;
            check_reads(1'b0);
            if (write_invalid !== '0) begin
                $fatal(1, "Trial %0d: disabled write reported invalid", trial);
            end
            checked_steps++;
        endtask

        // The driver starts each step on a falling edge. Sample after its
        // assignments settle, leaving the between-edge reset pulse to the driver.
        always @(negedge clk) begin
            #1;
            if (step_active) begin
                check_step();
            end
        end

        // Read every encoded address on every port without writing.
        task automatic read_all();
            write_enable = '0;
            for (int address = 0; address < ADDRESS_SPACE; address++) begin
                for (int reader = 0; reader < READS; reader++) begin
                    read_address[reader] = address_t'(address + reader);
                end
                step();
            end
        endtask

        initial begin
            read_address = '0;
            write_address = '0;
            write_data = '0;
            write_enable = '0;
            reset_expected();
            #1;
            n_rst = 1'b0;
            @(negedge clk);
            n_rst = 1'b1;
            read_all();

            // Check distinct simultaneous writes and cycle through every encoded address.
            for (int offset = 0; offset < ADDRESS_SPACE; offset++) begin
                for (int reader = 0; reader < READS; reader++) begin
                    read_address[reader] = address_t'(offset + reader);
                end
                for (int writer = 0; writer < WRITES; writer++) begin
                    write_address[writer] = address_t'(offset + writer);
                    write_data[writer] = pattern(offset + writer + 1);
                end
                write_enable = '1;
                step();
            end

            // Rotate the highest enabled writer on each address, including constants and holes.
            for (int address = 0; address < ADDRESS_SPACE; address++) begin
                read_address = {READS{address_t'(address)}};
                write_address = {WRITES{address_t'(address)}};
                for (int winner = 0; winner < WRITES; winner++) begin
                    for (int writer = 0; writer < WRITES; writer++) begin
                        write_enable[writer] = writer <= winner;
                        write_data[writer] = pattern(address + writer + winner + 1);
                    end
                    step();
                end
            end

            // Let every port collide on each address, then let one port alone
            // rewrite the odd addresses, and read the file once both are done.
            for (int last = 0; last < WRITES; last++) begin
                for (int address = 0; address < ADDRESS_SPACE; address++) begin
                    write_address = {WRITES{address_t'(address)}};
                    for (int writer = 0; writer < WRITES; writer++) begin
                        write_data[writer] = pattern(8 * address + 4 * last + writer + 1);
                    end
                    write_enable = '1;
                    step();
                    if (address[0]) begin
                        write_data = ~write_data;
                        write_enable[last] = 1'b1;
                        step();
                    end
                end
                read_all();
            end

            // Write zero on the edge after a nonzero write to the same address.
            for (int address = 0; address < ADDRESS_SPACE; address++) begin
                read_address = {READS{address_t'(address)}};
                write_address = {WRITES{address_t'(address)}};
                write_data = {WRITES{pattern(address + 1)}};
                write_enable = '1;
                step();
                write_data = '0;
                write_enable = '1;
                step();
            end

            // Verify the whole file after out-of-range writes.
            for (int address = 0; address < ADDRESS_SPACE; address++) begin
                read_address = {READS{address_t'(address)}};
                step();
            end

            // Sample a nonzero writable word through a reset pulse between clock edges.
            for (int address = 0; address < N; address++) begin
                write_address = {WRITES{address_t'(address)}};
                write_data = '1;
                write_enable = '1;
                step();
            end
            for (int address = 0; address < N; address++) begin
                if (!MASK[address]) begin
                    read_address = {READS{address_t'(address)}};
                    break;
                end
            end
            #1;
            n_rst = 1'b0;
            if (RESET_MODE == "async") begin
                reset_expected();
            end
            #1;
            check_reads(1'b0);
            n_rst = 1'b1;
            #1;
            check_reads(1'b0);
            @(negedge clk);
            read_all();

            // Hold reset through each write edge to check reset priority.
            n_rst = 1'b0;
            if (RESET_MODE == "async") begin
                reset_expected();
            end
            for (int address = 0; address < N; address++) begin
                read_address = {READS{address_t'(address)}};
                write_address = {WRITES{address_t'(address)}};
                write_data = ~write_data;
                write_enable = WRITE_ENABLE_LOW_IN_RESET ? '0 : '1;
                step();
            end
            n_rst = 1'b1;
            read_all();
            // A step that starts off the falling edge escapes check_step.
            if (checked_steps != steps) begin
                $fatal(1, "Trial %0d: checked %0d of %0d steps", trial, checked_steps, steps);
            end
            done[trial] = 1'b1;
        end
