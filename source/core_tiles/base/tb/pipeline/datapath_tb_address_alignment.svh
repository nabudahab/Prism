// One Base datapath runs loads and stores whose base register and immediate
// are both odd, or whose low-bit sum carries into bit 1 or 2. The data cache
// completes every access at once and returns 0xc0de in the upper half and the
// low address half below it. Checks that alignment follows the summed address:
// aligned sums access that address once with the expected load result or store
// data, and misaligned sums trap with the load or store cause, MEPC and MTVAL
// equal to the summed address, and no data access.
// Run: make sim source/core_tiles/base/core.toml BENCH=datapath_tb CASE=directed

            bit done = 1'b0;

            logic clk = 0;
            logic n_rst = 0;
            always #5 begin
                if (!done) begin
                    clk = !clk;
                end
            end
            icache_if fetch();
            dcache_if data();
            datapath #(.EXTENSIONS(EXTENSIONS)) DUT(clk, n_rst, fetch, data, 1'b0, 1'b0, 1'b0);
            word_t base_setup; // addi x1,x0,<base> at PC 8
            word_t access; // access under test at PC 12, using x1 as base
            assign fetch.access_fault = 0;
            assign fetch.invalidate_done = fetch.invalidate;
            assign fetch.hit = n_rst && fetch.read_enable;
            always_comb begin
                case (fetch.address)
                    0: begin
                        fetch.read_data = 32'h10000293; // addi x5,x0,256
                    end

                    4: begin
                        fetch.read_data = 32'h30529073; // csrrw x0,mtvec,x5
                    end

                    8: begin
                        fetch.read_data = base_setup;
                    end

                    12: begin
                        fetch.read_data = access;
                    end

                    16, 'h100: begin
                        fetch.read_data = 32'h30405073; // csrwi mie,0
                    end

                    20, 'h104: begin
                        fetch.read_data = 32'h10500073; // wfi
                    end

                    default: begin
                        fetch.read_data = 32'h13; // addi x0,x0,0
                    end
                endcase
            end
            assign data.hit = n_rst && (data.read_enable || data.write_enable);
            assign data.access_fault = 0;
            assign data.writeback_failed = 0;
            assign data.writeback_failed_line = 0;
            assign data.lock_wait = 1'b0;
            assign data.snooped = 1'b0;
            assign data.snooped_address = '0;
            assign data.read_data = {16'hc0de, data.address[15:0]};
            assign data.flushed = data.halt;
            assign data.clean_done = data.clean;

            int accesses = 0; // completed data accesses since reset
            word_t accessed_address;
            word_t stored_data;
            always @(posedge clk) begin
                if (n_rst && data.hit) begin
                    accesses++;
                    accessed_address = data.address;
                    stored_data = data.write_data;
                end
            end

            function automatic word_t addi_x1(input int imm);
                return {12'(imm), 5'd0, 3'b000, 5'd1, 7'h13};
            endfunction

            function automatic word_t load(input int funct3, input int imm);
                return {12'(imm), 5'd1, 3'(funct3), 5'd2, 7'h03};
            endfunction

            function automatic word_t store(input int funct3, input int imm);
                logic [11:0] offset;
                offset = 12'(imm);
                return {offset[11:5], 5'd1, 5'd1, 3'(funct3), offset[4:0], 7'h23};
            endfunction

            // Load funct3: 1 lh, 2 lw. Store funct3: 1 sh, 2 sw. Loads write x2;
            // stores write x1, so the store data is the base.
            task automatic run(input string label,
                input int base,
                input word_t insn,
                input bit is_store,
                input bit fault);
                word_t sum;
                word_t mcause;
                sum = 32'(base) + 32'({{20{insn[31]}}, is_store ? {insn[31:25], insn[11:7]} : insn[31:20]});
                @(negedge clk);
                n_rst = 0;
                base_setup = addi_x1(base);
                access = insn;
                repeat (2) begin
                    @(negedge clk);
                end
                accesses = 0;
                n_rst = 1;
                wait (datapath_tb.directed.address_alignment.data.halt);
                @(negedge clk);
                mcause = datapath_tb.directed.address_alignment.DUT.csrFile.state.mcause;
                if (fault) begin
                    assert (accesses == 0)
                    else begin
                        $fatal(1, "%s: misaligned access reached the data cache at %h", label, accessed_address);
                    end
                    assert (mcause == (is_store ? 6 : 4) &&
                        datapath_tb.directed.address_alignment.DUT.csrFile.state.mepc == 12 &&
                        datapath_tb.directed.address_alignment.DUT.csrFile.state.mtval == sum)
                    else begin
                        $fatal(1, "%s: mcause=%0d mepc=%h mtval=%h, expected cause %0d at PC c with mtval %h",
                            label, mcause, datapath_tb.directed.address_alignment.DUT.csrFile.state.mepc,
                            datapath_tb.directed.address_alignment.DUT.csrFile.state.mtval,
                            is_store ? 6 : 4, sum);
                    end
                end
                else begin
                    assert (mcause == 0 && accesses == 1 && accessed_address == sum)
                    else begin
                        $fatal(1, "%s: aligned access mcause=%0d accesses=%0d address=%h, expected %h",
                            label, mcause, accesses, accessed_address, sum);
                    end
                    if (is_store) begin
                        // Every aligned store sum here is a word boundary, so data is unshifted.
                        assert (insn[14:12] == 3'b010 ? stored_data == 32'(base) : stored_data[15:0] == 16'(base))
                        else begin
                            $fatal(1, "%s: store data %h for base %h", label, stored_data, base);
                        end
                    end
                    else begin
                        assert (datapath_tb.directed.address_alignment.DUT.registerFile.regs[2] ==
                            (insn[14:12] == 3'b010 ? {16'hc0de, sum[15:0]} : {{16{sum[15]}}, sum[15:0]}))
                        else begin
                            $fatal(1, "%s: x2=%h after load from %h", label,
                                datapath_tb.directed.address_alignment.DUT.registerFile.regs[2], sum);
                        end
                    end
                end
            endtask

            initial begin
                base_setup = 32'h13; // addi x0,x0,0
                access = 32'h13; // addi x0,x0,0
                // Each odd pair sums to a word boundary through a carry into bit 2.
                run("lw x2,3(x1) at 0x201", 'h201, load(2, 3), 0, 0);
                run("sw x1,3(x1) at 0x201", 'h201, store(2, 3), 1, 0);
                run("sw x1,-1(x1) at 0x205", 'h205, store(2, -1), 1, 0);
                run("lw x2,7(x1) at 0x1", 'h1, load(2, 7), 0, 0);
                run("sh x1,1(x1) at 0x203", 'h203, store(1, 1), 1, 0);
                // Odd pairs whose carry stops at bit 1 align halfwords only.
                run("lh x2,1(x1) at 0x201", 'h201, load(1, 1), 0, 0);
                run("lw x2,1(x1) at 0x201", 'h201, load(2, 1), 0, 1);
                run("sw x1,1(x1) at 0x201", 'h201, store(2, 1), 1, 1);
                // One odd operand leaves the sum odd.
                run("lw x2,2(x1) at 0x203", 'h203, load(2, 2), 0, 1);
                run("sh x1,3(x1) at 0x202", 'h202, store(1, 3), 1, 1);
                run("lh x2,-2(x1) at 0x207", 'h207, load(1, -2), 0, 1);
                $display("CASE: load/store alignment follows rs1 + imm, including the low-bit carry");
                done = 1'b1;
            end
            initial begin
                #20000;
                if (!done) begin
                    $fatal(1, "Address alignment timeout");
                end
            end
