// Two RAM instances receive initialization data and masked writes. Check word order,
// neighboring bytes, the last beat and debug reads, which hold the word sampled at
// the previous edge while the debug address changes.
// Run: make sim source/soc/memory/bram.toml BENCH=ram_tb CASE=default_capacity

        bit case_done = 0;
        assign done[0] = case_done;
        import riscv_pkg::*;
        import memory_bus_pkg::*;
        logic clk = 0;
        logic n_rst = 0;
        initial begin
            if (case_selected("storage")) begin
                forever #5 begin
                    clk = !clk;
                end
            end
        end
        memory_port_if ramif();
        logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] debug_address = 0;
        word_t debug_data;
        ram #(.LAT(LAT), .MEM_INIT_FILE("")) DUT (
            .clk(clk), .n_rst(n_rst), .ramif(ramif), .dbg_addr(debug_address),
            .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(debug_data)
        );
        memory_port_if initialized_ramif();
        word_t initialized_debug_data;
        ram #(.MEM_INIT_FILE(image_path(`__FILE__))) INITIALIZED (
            .clk(clk), .n_rst(n_rst), .ramif(initialized_ramif), .dbg_addr('0),
            .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(initialized_debug_data)
        );
        assign storage.initialized_ramif.valid = 1'b0;
        assign storage.initialized_ramif.operation = MEMORY_READ;
        assign storage.initialized_ramif.address = 0;
        assign storage.initialized_ramif.write_data = 0;
        assign storage.initialized_ramif.byte_enable = 0;

        task automatic transfer(input bit write_access,
            input word_t address,
            input beat_t data,
            input logic [7:0] mask);
            @(negedge clk);
            storage.ramif.address = address;
            storage.ramif.write_data = data;
            storage.ramif.byte_enable = mask;
            storage.ramif.valid = 1'b1;
            storage.ramif.operation = write_access ? MEMORY_WRITE : MEMORY_READ;
            do begin
                @(posedge clk);
            end
            while (!storage.ramif.complete);
            if (!write_access) begin
                assert (storage.ramif.read_data == data)
                    else begin
                        $fatal(1, "64-bit RAM mismatch at %x", address);
                    end
            end
            @(negedge clk);
            storage.ramif.valid = 1'b0;
            storage.ramif.operation = MEMORY_READ;
        endtask

        initial begin : stimulus
            if (!case_selected("storage")) begin
                case_done = 1;
                disable stimulus;
            end
            for (int i = 0; i < 16384; i++) begin
                storage.DUT.poke_word(i, 0);
            end

            storage.ramif.valid = 1'b0;
            storage.ramif.operation = MEMORY_READ;
            storage.ramif.address = 0;
            storage.ramif.write_data = 0;
            storage.ramif.byte_enable = 0;
            repeat (2) begin
                @(negedge clk);
            end

            assert (storage.INITIALIZED.inspect_word(0) == 32'h11223344 &&
                storage.INITIALIZED.inspect_word(1) == 32'h55667788 &&
                storage.INITIALIZED.inspect_word(16382) == 32'haabbccdd &&
                storage.INITIALIZED.inspect_word(16383) == 32'h12345678)
                else begin
                    $fatal(1, "32-bit initialization image word order");
                end
            n_rst = 1;
            // Full beat, lower word, upper word, then endpoint bytes: masks must preserve neighbors.
            transfer(1, 0, 64'h8877665544332211, 8'hff);
            transfer(0, 0, 64'h8877665544332211, 0);
            transfer(1, 0, 64'hffffffffdeadbeef, 8'h0f);
            transfer(0, 0, 64'h88776655deadbeef, 0);
            transfer(1, 0, 64'h1234567800000000, 8'hf0);
            transfer(0, 0, 64'h12345678deadbeef, 0);
            transfer(1, 0, 64'hab000000000000cd, 8'h81);
            transfer(0, 0, 64'hab345678deadbecd, 0);
            transfer(1, 8, 64'hffeeddccbbaa9988, 8'hff);
            transfer(0, 0, 64'hab345678deadbecd, 0);
            transfer(0, 8, 64'hffeeddccbbaa9988, 0);
            // 65528 is the final aligned beat of 64 KiB; debug indices 16382/16383 select its words.
            transfer(1, 65528, 64'h0102030481828384, 8'hff);
            transfer(0, 65528, 64'h0102030481828384, 0);
            @(negedge clk);
            debug_address = 16382;
            @(posedge clk);
            #1;
            assert (debug_data == 32'h81828384)
                else begin
                    $fatal(1, "Low debug word");
                end
            @(negedge clk);
            debug_address = 16383;
            @(posedge clk);
            #1;
            assert (debug_data == 32'h01020304)
                else begin
                    $fatal(1, "High debug word");
                end
            // Address changes between edges, within the beat and to another
            // beat, leave the sampled word on dbg_data_out until the next edge.
            @(negedge clk);
            debug_address = 16382;
            #1;
            assert (debug_data == 32'h01020304)
                else begin
                    $fatal(1, "Debug word followed the live address within the beat");
                end
            debug_address = 3;
            #1;
            assert (debug_data == 32'h01020304)
                else begin
                    $fatal(1, "Debug word followed the live address to another beat");
                end
            @(posedge clk);
            #1;
            assert (debug_data == 32'hffeeddcc)
                else begin
                    $fatal(1, "Debug word 3 missing after the next edge");
                end

            case_done = 1;
        end
        initial begin : timeout
            if (!case_selected("storage")) begin
                disable timeout;
            end
            #10000;
            if (!case_done) begin
                $fatal(1, "RAM test timeout");
            end
        end
