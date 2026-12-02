`ifndef BRANCH_PRED
`define BRANCH_PRED
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"
`include "branch_pred_if.vh"

// Untagged direction/target predictor with 1 << BTB_INDEX_W entries indexed
// by PC[BTB_INDEX_W+1:2]. Untrained entries predict backward BTYPE and all JAL
// instructions taken using fetch PC plus the decoded immediate. Trained entries
// use a two-bit saturating counter and the saved target; matching indices alias.
// With C, c.beqz/c.bnez count as BTYPE and c.j/c.jal as JAL, two 16-bit
// instructions in one word share an entry, and targets keep bit 1.
// Lookup is combinational under branch_pred_if.vh. A rising clk edge captures
// enabled EX feedback and the next edge trains the table from that register,
// so the EX completion strobe drives one flip-flop instead of the table
// write enables. Asynchronous active-low n_rst clears targets, tracking and
// the captured feedback.
module branch_pred (
    input clk,
    input n_rst,
    branch_pred_if.bp bpif
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    logic [BTB_INDEX_W-1:0] fetch_index; // Low word-PC bits select an entry without a tag check.
    datapath_packets_pkg::branch_feedback_t training; // Feedback captured at the preceding edge; trains at this edge.
    logic [BTB_INDEX_W-1:0] resolve_index; // Feedback PC selects the entry trained by a surviving EX branch.
    logic resolve_branch; // Train only enabled BTYPE/JAL feedback.
    logic resolve_taken;
    logic fetch_branch; // Only BTYPE/JAL opcodes consume learned direction and target.
    logic fetch_jump;
    logic fetch_compressed; // With C, the instruction is a 16-bit parcel in bits [15:0]
    logic compressed_jump; // c.j or c.jal
    logic compressed_branch; // c.beqz or c.bnez
    logic offset_negative; // Sign of the BTYPE or c.beqz/c.bnez offset
    word_t fetch_target;
    btb_entry_t [(1 << BTB_INDEX_W)-1:0] btb;
    btb_entry_t [(1 << BTB_INDEX_W)-1:0] btb_next;
    bht_entry_t [(1 << BTB_INDEX_W)-1:0] bht;
    bht_entry_t [(1 << BTB_INDEX_W)-1:0] bht_next;

    assign fetch_index = bpif.fetch.pc[BTB_INDEX_W+1:2];
    assign resolve_index = training.pc[BTB_INDEX_W+1:2];
    assign resolve_branch = training.enable &&
        (training.opcode == JAL || training.opcode == BTYPE);
    assign resolve_taken = training.action == BRANCH;
    // Quadrant 1 holds c.jal (funct3 001), c.j (101), c.beqz (110) and c.bnez (111).
    assign fetch_compressed = C_EXTENSION && bpif.fetch.instruction.raw[1:0] != 2'b11;
    assign compressed_jump = fetch_compressed && bpif.fetch.instruction.raw[1:0] == 2'b01 &&
        bpif.fetch.instruction.raw[14:13] == 2'b01;
    assign compressed_branch = fetch_compressed && bpif.fetch.instruction.raw[1:0] == 2'b01 &&
        bpif.fetch.instruction.raw[15:14] == 2'b11;
    assign fetch_jump = bpif.fetch.instruction.r.opcode == JAL || compressed_jump;
    assign fetch_branch = fetch_jump || bpif.fetch.instruction.r.opcode == BTYPE || compressed_branch;
    assign offset_negative = fetch_compressed ? bpif.fetch.instruction.raw[12] : bpif.fetch.instruction.raw[31];

    // fetch_target is the fetch PC plus the instruction's PC-relative offset,
    // meaningful with fetch_branch. Bit 31, or bit 12 of a parcel, supplies
    // the offset's sign.
    generate
        if (C_EXTENSION) begin : format_targets
            // One adder per offset format: the instruction bits that choose
            // the format then select among finished sums instead of gating
            // the adder's operand. keep stops synthesis from sharing the
            // four adders behind an operand multiplexer.
            (* keep = "true" *) word_t jal_target;
            (* keep = "true" *) word_t branch_target;
            (* keep = "true" *) word_t compressed_jump_target; // c.j, c.jal
            (* keep = "true" *) word_t compressed_branch_target; // c.beqz, c.bnez

            assign jal_target = bpif.fetch.pc + {{12{bpif.fetch.instruction.raw[31]}},
                bpif.fetch.instruction.raw[19:12], bpif.fetch.instruction.raw[20],
                bpif.fetch.instruction.raw[30:21], 1'b0};
            assign branch_target = bpif.fetch.pc + {{19{bpif.fetch.instruction.raw[31]}},
                bpif.fetch.instruction.raw[31], bpif.fetch.instruction.raw[7],
                bpif.fetch.instruction.raw[30:25], bpif.fetch.instruction.raw[11:8], 1'b0};
            assign compressed_jump_target = bpif.fetch.pc + {{21{bpif.fetch.instruction.raw[12]}},
                bpif.fetch.instruction.raw[8], bpif.fetch.instruction.raw[10:9],
                bpif.fetch.instruction.raw[6], bpif.fetch.instruction.raw[7],
                bpif.fetch.instruction.raw[2], bpif.fetch.instruction.raw[11],
                bpif.fetch.instruction.raw[5:3], 1'b0};
            assign compressed_branch_target = bpif.fetch.pc + {{24{bpif.fetch.instruction.raw[12]}},
                bpif.fetch.instruction.raw[6:5], bpif.fetch.instruction.raw[2],
                bpif.fetch.instruction.raw[11:10], bpif.fetch.instruction.raw[4:3], 1'b0};

            // Only a fetch_branch instruction consumes the target, so the
            // format comes from the bits that separate those encodings:
            // bit 14 sets c.beqz/c.bnez apart from c.j/c.jal, and bit 3 JAL
            // from BTYPE.
            always_comb begin : select_target
                if (fetch_compressed && bpif.fetch.instruction.raw[14]) begin
                    fetch_target = compressed_branch_target;
                end
                else if (fetch_compressed) begin
                    fetch_target = compressed_jump_target;
                end
                else if (bpif.fetch.instruction.raw[3]) begin
                    fetch_target = jal_target;
                end
                else begin
                    fetch_target = branch_target;
                end
            end
        end
        else begin : opcode_target
            word_t fetch_offset;

            always_comb begin : fetch_immediate
                fetch_offset = '0;
                case (bpif.fetch.instruction.r.opcode)
                    BTYPE: begin
                        fetch_offset = {{19{bpif.fetch.instruction.raw[31]}},
                            bpif.fetch.instruction.raw[31], bpif.fetch.instruction.raw[7],
                            bpif.fetch.instruction.raw[30:25], bpif.fetch.instruction.raw[11:8], 1'b0};
                    end

                    JAL: begin
                        fetch_offset = {{12{bpif.fetch.instruction.raw[31]}},
                            bpif.fetch.instruction.raw[19:12], bpif.fetch.instruction.raw[20],
                            bpif.fetch.instruction.raw[30:21], 1'b0};
                    end

                    default: begin
                    end
                endcase
            end
            assign fetch_target = bpif.fetch.pc + fetch_offset;
        end
    endgenerate

    always_ff @(posedge clk, negedge n_rst) begin
        if (~n_rst) begin
            btb <= 'b0;
            bht <= 'b0;
            training <= '0;
        end
        else begin
            btb <= btb_next;
            bht <= bht_next;
            training <= bpif.feedback;
        end
    end

    always_comb begin : populate
        bht_next = bht;
        btb_next = btb;

        // Every accepted branch writes its aligned target, even if untaken.
        // bht_path_t is a saturating direction counter:
        // STAY_S (strong sequential) <-> STAY_W (weak sequential) <->
        // TAKE_W (weak taken) <-> TAKE_S (strong taken). BRANCH steps right;
        // other resolved actions step left. A held EX branch trains only when
        // the datapath enables its advancing feedback.
        if (resolve_branch) begin
            btb_next[resolve_index].next_pc = training.target[31:PC_ZERO_BITS];
            bht_next[resolve_index].tracked = 1'b1;
            // The first result selects a weak state so one opposite outcome
            // can reverse direction; later results saturate at the endpoints.
            if (!bht[resolve_index].tracked) begin
                bht_next[resolve_index].path = resolve_taken ? TAKE_W : STAY_W;
            end
            else if (resolve_taken) begin
                case (bht[resolve_index].path)
                    STAY_W: begin
                        bht_next[resolve_index].path = TAKE_W;
                    end

                    STAY_S: begin
                        bht_next[resolve_index].path = STAY_W;
                    end

                    TAKE_W: begin
                        bht_next[resolve_index].path = TAKE_S;
                    end

                    TAKE_S: begin
                        bht_next[resolve_index].path = TAKE_S;
                    end

                    default: begin
                        bht_next[resolve_index].path = TAKE_W;
                    end
                endcase
            end
            else begin
                case (bht[resolve_index].path)
                    TAKE_W: begin
                        bht_next[resolve_index].path = STAY_W;
                    end

                    TAKE_S: begin
                        bht_next[resolve_index].path = TAKE_W;
                    end

                    STAY_W: begin
                        bht_next[resolve_index].path = STAY_S;
                    end

                    STAY_S: begin
                        bht_next[resolve_index].path = STAY_S;
                    end

                    default: begin
                        bht_next[resolve_index].path = STAY_W;
                    end
                endcase
            end
        end
    end

    // JALR follows CONTINUE and redirects when resolved in EX. A trained
    // alias uses the saved target even when this fetch has a different offset.
    always_comb begin : read_table
        bpif.prediction.action = CONTINUE;
        bpif.prediction.target = {btb[fetch_index].next_pc, PC_ZERO_BITS'(0)};
        if (fetch_branch) begin
            if (bht[fetch_index].tracked) begin
                if (bht[fetch_index].path == TAKE_S || bht[fetch_index].path == TAKE_W) begin
                    bpif.prediction.action = BRANCH;
                end
            end
            else begin
                bpif.prediction.target = fetch_target;
                if (fetch_jump || offset_negative) begin
                    bpif.prediction.action = BRANCH;
                end
            end
        end
    end
endmodule
`endif // BRANCH_PRED
