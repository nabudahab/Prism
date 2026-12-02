// Each decoder receives all compressed parcels and assembler vectors. Check expanded
// operands, control fields, E-register legality and the illegal parcel count.
// Run: make sim source/core_tiles/common/compressed_control/component.toml BENCH=compressed_control_tb

        localparam bit E_EXTENSION = trial == 1;
        logic [15:0] parcel;
        compressed_decode_t decode;

        compressed_control #(.E_EXTENSION(E_EXTENSION)) DUT(.parcel(parcel), .decode(decode));

        // Compare one parcel with reference(expansion). Register fields and
        // the immediate are compared only where the expansion uses them.
        task automatic check_parcel(input logic [15:0] encoding, input word_t expansion);
            reference_t expected;

            parcel = encoding;
            expected = reference(expansion, E_EXTENSION);
            #1;
            assert (decode.illegal === expected.decode.illegal && decode.ebreak === expected.decode.ebreak)
            else begin
                $fatal(1, "E=%0d parcel %h (expansion %h): illegal=%b ebreak=%b expected %b %b", E_EXTENSION,
                    encoding, expansion, decode.illegal, decode.ebreak, expected.decode.illegal,
                    expected.decode.ebreak);
            end

            if (!expected.decode.illegal && !expected.decode.ebreak) begin
                assert (decode.opcode === expected.decode.opcode)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): opcode=%s expected=%s", encoding, expansion,
                        decode.opcode.name(), expected.decode.opcode.name());
                end

                assert (!expected.uses_funct3 || decode.funct3 === expected.decode.funct3)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): funct3=%0d expected=%0d", encoding, expansion,
                        decode.funct3, expected.decode.funct3);
                end

                assert (!expected.uses_alternate || decode.alternate === expected.decode.alternate)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): alternate=%b expected=%b", encoding, expansion,
                        decode.alternate, expected.decode.alternate);
                end

                assert (!expected.writes_rd || decode.rd === expected.decode.rd)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): rd=%0d expected=%0d", encoding, expansion,
                        decode.rd, expected.decode.rd);
                end

                assert (!expected.reads_rs1 || decode.rs1 === expected.decode.rs1)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): rs1=%0d expected=%0d", encoding, expansion,
                        decode.rs1, expected.decode.rs1);
                end

                assert (!expected.reads_rs2 || decode.rs2 === expected.decode.rs2)
                else begin
                    $fatal(1, "Parcel %h (expansion %h): rs2=%0d expected=%0d", encoding, expansion,
                        decode.rs2, expected.decode.rs2);
                end

                assert (expected.decode.opcode == COMPRESSED_OP || (expected.shift
                        ? decode.imm[4:0] === expected.decode.imm[4:0] : decode.imm === expected.decode.imm))
                else begin
                    $fatal(1, "Parcel %h (expansion %h): imm=%h expected=%h", encoding, expansion,
                        decode.imm, expected.decode.imm);
                end
            end
        endtask

        initial begin
            int illegal_count;
            int spike_illegal_count;

            foreach (ASSEMBLER_PAIRS[index]) begin
                assert (expand(ASSEMBLER_PAIRS[index].parcel) === ASSEMBLER_PAIRS[index].expansion)
                else begin
                    $fatal(1, "expand(%h)=%h, GNU as gives %h", ASSEMBLER_PAIRS[index].parcel,
                        expand(ASSEMBLER_PAIRS[index].parcel), ASSEMBLER_PAIRS[index].expansion);
                end

                check_parcel(ASSEMBLER_PAIRS[index].parcel, ASSEMBLER_PAIRS[index].expansion);
            end

            illegal_count = 0;
            spike_illegal_count = E_EXTENSION ? 27481 : 20329;
            for (int encoding = 0; encoding < 65536; encoding++) begin
                if (encoding[1:0] != 2'b11) begin
                    check_parcel(encoding[15:0], expand(encoding[15:0]));
                    if (decode.illegal) begin
                        illegal_count++;
                    end
                end
            end
            assert (illegal_count == spike_illegal_count)
            else begin
                $fatal(1, "E=%0d: %0d illegal parcels, Spike rejects %0d", E_EXTENSION, illegal_count,
                    spike_illegal_count);
            end
            $display("CASE compressed decode under %s", E_EXTENSION ? "E" : "I");
            done[trial] = 1'b1;
        end
