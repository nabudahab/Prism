// A reset-time debug host writes both ends of RAM. Check bus readback, physical bounds and
// write suppression after reset.
// Run: make sim source/soc/memory/bram.toml BENCH=ram_tb CASE=default_capacity

        bit case_done = 0;
        assign done[2] = case_done;
        import memory_bus_pkg::*;
        import soc_config_pkg::*;
        logic clk = 0;
        logic n_rst = 0;
        localparam int WORDS = RAM_BYTES / 4;
        logic [RAM_DEBUG_ADDR_W-1:0] debug_address = '0;
        logic debug_write = 0;
        logic [31:0] debug_payload = '0;
        logic [31:0] debug_data;
        memory_port_if data();
        initial begin
            if (case_selected("capacity")) begin
                forever #5 begin
                    clk = !clk;
                end
            end
        end
        ram #(.LAT(LAT), .MEM_INIT_FILE("")) storage(
            .clk(clk), .n_rst(n_rst), .ramif(data),
            .dbg_addr(debug_address), .dbg_write(debug_write),
            .dbg_data_in(debug_payload), .dbg_data_out(debug_data));

        task automatic load_word(input int index, input logic [31:0] value);
            @(negedge clk);
            debug_address = RAM_DEBUG_ADDR_W'(index);
            debug_payload = value;
            debug_write = 1'b1;
            @(negedge clk);
            debug_write = 1'b0;
        endtask

        task automatic check_debug(input int index, input logic [31:0] expected);
            @(negedge clk);
            debug_address = RAM_DEBUG_ADDR_W'(index);
            @(posedge clk);
            #1;
            if (debug_data !== expected) begin
                $fatal(1, "Debug RAM word %0d: got %08x, expected %08x", index, debug_data, expected);
            end
        endtask

        task automatic access_ram(input bit write_request, input logic [31:0] offset,
            input logic [63:0] value);
            @(negedge clk);
            capacity.data.address = offset;
            capacity.data.write_data = value;
            capacity.data.byte_enable = '1;
            capacity.data.valid = 1'b1;
            capacity.data.operation = write_request ? MEMORY_WRITE : MEMORY_READ;
            do begin
                @(posedge clk);
            end while (!capacity.data.complete);
            if (!write_request) begin
                assert (capacity.data.read_data == value)
                else begin
                    $fatal(1, "RAM alias or inaccessible beat at %08x", offset);
                end
            end
            @(negedge clk);
            capacity.data.valid = 1'b0;
            capacity.data.operation = MEMORY_READ;
        endtask

        initial begin : stimulus
            if (!case_selected("capacity")) begin
                case_done = 1;
                disable stimulus;
            end
            capacity.data.valid = 1'b0;
            capacity.data.operation = MEMORY_READ;
            repeat (2) begin
                @(negedge clk);
            end
            load_word(0, 32'h55667788);
            load_word(1, 32'h11223344);
            load_word(WORDS - 2, 32'h76543210);
            load_word(WORDS - 1, 32'hdeadbeef);
            if (WORDS < (1 << RAM_DEBUG_ADDR_W)) begin
                load_word(WORDS, 32'hbad0bad0);
                check_debug(WORDS, '0);
            end
            check_debug(0, 32'h55667788);
            check_debug(1, 32'h11223344);
            check_debug(WORDS - 2, 32'h76543210);
            check_debug(WORDS - 1, 32'hdeadbeef);
            n_rst = 1;
            access_ram(0, 0, 64'h1122334455667788);
            access_ram(0, RAM_BYTES - 8, 64'hdeadbeef76543210);
            load_word(WORDS - 1, 32'hbad0bad0);
            check_debug(WORDS - 1, 32'hdeadbeef);
            access_ram(1, RAM_BYTES - 8, 64'h123456789abcdef0);
            check_debug(WORDS - 1, 32'h12345678);
            case_done = 1;
        end

        initial begin : timeout
            if (!case_selected("capacity")) begin
                disable timeout;
            end
            #10000;
            if (!case_done) begin
                $fatal(1, "Memory capacity timeout");
            end
        end
