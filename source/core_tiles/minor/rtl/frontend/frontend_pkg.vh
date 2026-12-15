`ifndef FRONTEND_PKG_VH
`define FRONTEND_PKG_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "pipeline_pkg.vh"

// Control-flow classification that fetch2's predictor and decode share, so a
// micro-op's is_call/is_return always match the predictor record fetch2 made
// for it.
package frontend_pkg;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;

    // The gem5 StaticInst flags that BPredUnit::predict reads. They follow
    // gem5's decoder, which marks some encodings that trap as illegal here: a
    // fetched instruction takes a prediction record, and can train a counter,
    // without ever executing.
    typedef struct packed {
        logic predicted; // isControl() || isSyscall(): fetch2 calls the predictor
        logic conditional; // isCondCtrl(): the direction comes from the counters
        logic is_call; // pushes pc + size onto the RAS
        logic is_return; // pops the RAS, unless is_call is also set
    } control_flags_t;

    // A 16-bit parcel exists only with C; without C every instruction is a
    // 32-bit word, and a word whose low bits are not 2'b11 is illegal.
    function automatic logic is_compressed(input logic [15:0] parcel);
        return C_EXTENSION && parcel[1:0] != 2'b11;
    endfunction

    function automatic logic is_link(input regidx_t register);
        return register == 5'd1 || register == 5'd5;
    endfunction

    localparam logic [6:0] OP_V = 7'b1010111; // vector opcode, illegal here

    // instruction is a 32-bit word, or a parcel in [15:0] with [31:16] zero.
    // predicted covers every encoding that gem5 decodes as a control transfer
    // or a system call (src/arch/riscv/isa/decoder.isa; IsControl also follows
    // from a write of the PC state, isa/operands.isa), with the decoder
    // configured for RV32IMAC. The decoder ignores the register fields of
    // SYSTEM encodings, and it has no RV32E check. A core without C splits no
    // word into parcels, so it predicts no word whose low bits are not 2'b11.
    //
    // Calls and returns (JumpConstructor, isa/formats/standard.isa): JAL and
    // JALR are calls when rd is x1 or x5; JALR is a return when rs1 is a link
    // and rd is not, or when both are links that differ; c.jr is a return
    // through x1 or x5; c.jalr is always a call and also a return through x5;
    // cm.jalt is a call; the xRET instructions are returns.
    function automatic control_flags_t control_flags(input word_t instruction);
        control_flags_t flags;
        regidx_t rd;
        regidx_t rs1;
        regidx_t parcel_rs1;

        flags = '0;
        rd = instruction[11:7];
        rs1 = instruction[19:15];
        parcel_rs1 = instruction[11:7];
        if (is_compressed(instruction[15:0])) begin
            case ({instruction[1:0], instruction[15:13]})
                // c.jal
                5'b01_001: begin
                    flags.predicted = 1'b1;
                    flags.is_call = 1'b1;
                end

                // c.j
                5'b01_101: begin
                    flags.predicted = 1'b1;
                end

                // c.beqz, c.bnez
                5'b01_110, 5'b01_111: begin
                    flags.predicted = 1'b1;
                    flags.conditional = 1'b1;
                end

                // With rs2 = x0: c.jr (bit 12 clear), the reserved rs1 = x0
                // included, and c.jalr (bit 12 set), where rs1 = x0 is
                // c.ebreak. The other encodings are c.mv and c.add.
                5'b10_100: begin
                    if (instruction[6:2] == 5'd0) begin
                        if (!instruction[12]) begin
                            flags.predicted = 1'b1;
                            flags.is_return = is_link(parcel_rs1);
                        end
                        else if (parcel_rs1 != 5'd0) begin
                            flags.predicted = 1'b1;
                            flags.is_call = 1'b1;
                            flags.is_return = parcel_rs1 == 5'd5;
                        end
                    end
                end

                // Zcmt, which gem5 decodes when Zcd is absent: cm.jt (table
                // index below 32) and cm.jalt.
                5'b10_101: begin
                    flags.predicted = instruction[12:10] == 3'b000;
                    flags.is_call = flags.predicted && instruction[9:7] != 3'b000;
                end

                default: begin
                end
            endcase
        end
        else begin
            case (instruction[6:0])
                // funct3 010 and 011 are reserved.
                BTYPE: begin
                    flags.predicted = instruction[14:13] != 2'b01;
                    flags.conditional = flags.predicted;
                end

                JAL: begin
                    flags.predicted = 1'b1;
                    flags.is_call = is_link(rd);
                end

                JALR: begin
                    flags.predicted = instruction[14:12] == 3'b000;
                    flags.is_call = flags.predicted && is_link(rd);
                    flags.is_return = flags.predicted && is_link(rs1) && (!is_link(rd) || rs1 != rd);
                end

                // vsetvli, vsetivli and vsetvl write the vector part of gem5's
                // PC state.
                OP_V: begin
                    flags.predicted = instruction[14:12] == 3'b111;
                end

                SYSTEM: begin
                    if (instruction[14:12] == 3'b000) begin
                        case (instruction[31:25])
                            // ecall
                            7'h00: begin
                                flags.predicted = instruction[24:20] == 5'd0;
                            end

                            // sret
                            7'h08: begin
                                flags.predicted = instruction[24:20] == 5'd2;
                                flags.is_return = flags.predicted;
                            end

                            // mret and mnret, whatever the rs2 field holds
                            7'h18, 7'h38: begin
                                flags.predicted = 1'b1;
                                flags.is_return = 1'b1;
                            end

                            default: begin
                            end
                        endcase
                    end
                end

                default: begin
                end
            endcase
        end
        return flags;
    endfunction
endpackage
`endif // FRONTEND_PKG_VH
