// Drive the Base decoder across opcode, funct3, funct7 and SYSTEM funct12 combinations.
// Compare its source reads with fetch predecode to detect missing dependencies.
// Run: make sim source/core_tiles/base/core.toml BENCH=control_tb

        bit done = 1'b0;

        control_if cif();
        control #(.M_EXTENSION(EXTENSIONS[12])) DUT(.cif(cif));
        // The datapath's dependency check and bypass grants read the predecoded
        // flags, so a register control reads without its flag is read stale.
        task automatic check_cover(input word_t encoding);
            datapath_packets_pkg::source_use_t predecoded;
            control_tb.source_use.cif.instruction.raw = encoding;
            #1;
            predecoded = datapath_packets_pkg::source_use(control_tb.source_use.cif.instruction);
            assert ((!control_tb.source_use.cif.control.read_rs1 || predecoded.rs1) &&
                (!control_tb.source_use.cif.control.read_rs2 || predecoded.rs2))
            else begin
                $fatal(1, "source_use(%h) = %b misses control's read_rs1=%b read_rs2=%b", encoding,
                    predecoded, control_tb.source_use.cif.control.read_rs1,
                    control_tb.source_use.cif.control.read_rs2);
            end
        endtask
        initial begin
            word_t encoding;
            // x1 operands and destination: legal under I and E, and distinct from x0.
            for (int unsigned fields = 0; fields < (1 << 17); fields++) begin
                encoding = {fields[16:10], 5'd1, 5'd1, fields[9:7], 5'd1, fields[6:0]};
                check_cover(encoding);
            end
            for (int unsigned fields = 0; fields < (1 << 15); fields++) begin
                encoding = {fields[14:3], 5'd1, fields[2:0], 5'd1, SYSTEM};
                check_cover(encoding);
            end
            $display("CASE: source_use covers control's source registers");
            done = 1'b1;
        end
