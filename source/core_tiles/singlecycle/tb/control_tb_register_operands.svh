// The Singlecycle decoder receives register and parcel encodings. Check operand legality
// under I and E and reserved compressed encodings when C is disabled.
// Run: make sim verification/configs/singlecycle.toml BENCH=control_tb

    control_if cif();
    control DUT(cif);

    task automatic check_decode(input word_t encoding, input bit illegal);
        cif.instruction = encoding;
        #1;
        assert (cif.control.illegal === illegal)
        else begin
            $fatal(1, "Decode %h: illegal=%b expected=%b", encoding, cif.control.illegal, illegal);
        end
    endtask

    task automatic check_operands(input word_t encoding, input bit rd, input bit rs1, input bit rs2);
        word_t trial;
        for (int field_index = 0; field_index < 3; field_index++) begin
            if ((field_index == 0 && rd) || (field_index == 1 && rs1) || (field_index == 2 && rs2)) begin
                for (int r = 0; r < 32; r++) begin
                    trial = encoding;
                    case (field_index)
                        0: begin
                            trial[11:7] = regidx_t'(r);
                        end

                        1: begin
                            trial[19:15] = regidx_t'(r);
                        end

                        default: begin
                            trial[24:20] = regidx_t'(r);
                        end
                    endcase
                    check_decode(trial, E_EXTENSION && r >= 16);
                end
            end
        end
    endtask

    // Each 16-bit parcel, with its complement as the upper half.
    task automatic check_compressed_encodings();
        for (int parcel = 0; parcel < 65536; parcel++) begin
            if (parcel[1:0] != 2'b11) begin
                check_decode({~parcel[15:0], parcel[15:0]}, 1);
            end
        end
    endtask

    initial begin
        check_operands(32'h002081b3, 1, 1, 1); // add x3,x1,x2
        check_operands(32'hfff08193, 1, 1, 0); // addi x3,x1,-1
        check_operands(32'h01f0d193, 1, 1, 0); // srli x3,x1,31
        check_operands(32'hffc0a183, 1, 1, 0); // lw x3,-4(x1)
        check_operands(32'hfe20ae23, 0, 1, 1); // sw x2,-4(x1)
        check_operands(32'hfe208ee3, 0, 1, 1); // beq x1,x2,-4
        check_operands(32'hfffff1b7, 1, 0, 0); // lui x3,0xfffff
        check_operands(32'hfffff197, 1, 0, 0); // auipc x3,0xfffff
        check_operands(32'hffdff1ef, 1, 0, 0); // jal x3,-4
        check_operands(32'hfff081e7, 1, 1, 0); // jalr x3,-1(x1)
        check_operands(32'h340091f3, 1, 1, 0); // csrrw x3,mscratch,x1
        check_operands(32'h3400a1f3, 1, 1, 0); // csrrs x3,mscratch,x1
        check_operands(32'h3400b1f3, 1, 1, 0); // csrrc x3,mscratch,x1
        check_operands(32'h340fd1f3, 1, 0, 0); // csrrwi x3,mscratch,31
        check_operands(32'h340fe1f3, 1, 0, 0); // csrrsi x3,mscratch,31
        check_operands(32'h340ff1f3, 1, 0, 0); // csrrci x3,mscratch,31
        check_decode(32'hffff8f8f, 0); // fence with ignored fm/pred/succ/rs1/rd fields
        check_decode(32'hffff9f8f, 0); // fence.i with ignored immediate/rs1/rd fields
        if (!C_EXTENSION) begin
            check_compressed_encodings();
        end
        wait (atomics.done);
        $display("PASS: Singlecycle register operand decode under %s", E_EXTENSION ? "E" : "I");
        $finish;
    end
