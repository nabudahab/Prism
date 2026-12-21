`ifndef DIV_UNIT_SV
`define DIV_UNIT_SV
`include "pipeline_pkg.vh"
`include "execute_pkg.vh"
`include "operand_queue.sv"

// The divider functional unit's datapath (DIV, DIVU, REM, REMU). BITS, OP_LAT,
// SRC_LAT and ISSUE_LAT default to the package's DIV_BITS, DIV_OP_LAT,
// DIV_SRC_LAT and DIV_ISSUE_LAT.
//
// An issued operation waits in a one-entry operand queue (ISSUE_LAT >= OP_LAT
// keeps a second division out until the first has committed) and fires once
// the divider is idle and both operands are captured (with BYPASS, also in the
// cycle load_result carries the last missing one).
//
// With ITERATIONS = ceil(32 / BITS) >= 7 (including the default BITS = 5), the
// divider runs a 7-cycle Goldschmidt reciprocal pipeline using a 256x11
// initial LUT and a shared 35x34 multiplier split into four 18x17 DSP blocks:
//   cycle 1: abs, clz, divisor normalization, initial 11-bit reciprocal F0
//   cycle 2: D1 = (norm_d * F0) >> 8
//   cycle 3: D2 = (D1 * F1) >> 17, R2 = (F0 * F1) >> 1
//   cycle 4: R3 = (R2 * F2) >> 26  (35-bit reciprocal, error < 2^-33)
//   cycle 5: q_est = ((R3 * dividend_mag) >> (65 - shift)) clamped to 32 bits
//   cycle 6: prod = q_est * divisor_mag (33-bit exact product)
//   cycle 7: exact +-1 quotient/remainder correction and result sign on result
// With ITERATIONS < 7, minimal-redundant carry-save radix-4 SRT computes the
// 16 radix-4 digits across the available cycles.
//
// The result is on the bus CYCLES - 1 = ITERATIONS cycles after firing,
// whatever the operands are. CYCLES must fit the STAGES = OP_LAT -
// max(SRC_LAT, 1) cycles the scoreboard allows. Division by zero returns all
// ones and the dividend; signed overflow returns the dividend and zero.
//
// flush (stream change) drops the waiting operation and aborts a division in
// progress; the divider is idle from the next cycle.
// clk rising edge; n_rst asynchronous, active low.
module div_unit #(
    parameter int BITS = core_uarch_pkg::DIV_BITS,
    parameter int OP_LAT = core_uarch_pkg::DIV_OP_LAT,
    parameter int SRC_LAT = core_uarch_pkg::DIV_SRC_LAT,
    parameter int ISSUE_LAT = core_uarch_pkg::DIV_ISSUE_LAT,
    parameter bit BYPASS = core_uarch_pkg::LOAD_USE_BYPASS != 0,
    parameter bit STAGED_BUSES = 1'b0
) (
    input logic clk,
    input logic n_rst,
    input logic flush,
    input logic push,
    input execute_pkg::div_operation_t push_operation,
    input execute_pkg::operand_t [1:0] push_operands, // rs1 dividend, rs2 divisor
    input pipeline_pkg::result_t [execute_pkg::BUS_COUNT-1:0] buses,
    input pipeline_pkg::result_t load_result, // memory_result, the load data bus; read only with BYPASS
    output pipeline_pkg::result_t result
);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import pipeline_pkg::*;
    import execute_pkg::*;

    localparam int ITERATIONS = (32 + BITS - 1) / BITS;
    localparam int CYCLES = ITERATIONS + 1; // firing, then the iterations
    localparam int STAGES = OP_LAT - (SRC_LAT > 1 ? SRC_LAT : 1);
    localparam int STEP_W = $clog2(ITERATIONS + 1);
    localparam bit USE_GOLDSCHMIDT = ITERATIONS >= 7;

    if (BITS < 1 || BITS > 32) begin : illegal_div_bits
        $fatal(1, "DIV_BITS (%0d) must be between 1 and 32", BITS);
    end

    if (!(in_range(OP_LAT, 1, SIZE_MOST) && in_range(SRC_LAT, 0, SIZE_MOST) &&
            in_range(ISSUE_LAT, 1, SIZE_MOST))) begin : illegal_div_range
        $fatal(1, "DIV_OP_LAT (%0d) and DIV_ISSUE_LAT (%0d) must be from 1 to %0d and DIV_SRC_LAT (%0d) from 0 to %0d",
            OP_LAT, ISSUE_LAT, SIZE_MOST, SRC_LAT, SIZE_MOST);
    end

    if (CYCLES > STAGES) begin : illegal_div_cycles
        $fatal(1, "divider cycles (%0d) must not exceed DIV_OP_LAT - max(DIV_SRC_LAT, 1) (%0d): raise DIV_BITS or DIV_OP_LAT",
            CYCLES, STAGES);
    end

    if (ISSUE_LAT < OP_LAT) begin : illegal_div_issue_latency
        $fatal(1, "DIV_ISSUE_LAT (%0d) must be at least DIV_OP_LAT (%0d)", ISSUE_LAT, OP_LAT);
    end

    logic head_ready;
    div_operation_t operation;
    word_t [1:0] operands;
    logic fire;
    logic busy;
    logic [STEP_W-1:0] steps_left; // iterations still to run, the current one included
    (* max_fanout = 24 *) tag_t tag;
    logic signed_op_r;
    logic remainder_wanted;
    logic negative; // the wanted result is the negated magnitude
    logic div_by_zero;

    operand_queue #(
        .DEPTH(1),
        .payload_t(div_operation_t),
        .BYPASS(BYPASS),
        .STAGED_BUSES(STAGED_BUSES)
    ) waiting (
        .clk(clk),
        .n_rst(n_rst),
        .flush(flush),
        .push(push),
        .push_payload(push_operation),
        .push_operands(push_operands),
        .push_offset('0),
        .buses(buses),
        .bypass(load_result),
        .bypass_cache_valid(1'b0),
        .bypass_cache_live(1'b0),
        .bypass_cache_tag('0),
        .bypass_cache_value('0),
        .bypass_owed_value('0),
        .bypass_owed_valid(1'b0),
        .bypass_owed_tag('0),
        .pop(fire),
        .head_valid(),
        .head_ready(head_ready),
        .head_payload(operation),
        .head_values(operands),
        .head_non_cache_values(),
        .head_use_cache_bypass()
    );

    assign fire = head_ready && !busy;

    // Parallel 4-bit nibble CLZ: 2 LUT levels instead of a 4-level binary chain.
    function automatic logic [4:0] count_leading_zeros(input word_t value);
        logic [7:0] nz;
        logic [2:0] nib_idx;
        logic [3:0] nib;
        logic [1:0] sub_lz;

        for (int i = 0; i < 8; i++) begin
            nz[i] = |value[4 * i +: 4];
        end
        if (nz[7]) begin
            nib_idx = 3'd0;
            nib = value[31:28];
        end
        else if (nz[6]) begin
            nib_idx = 3'd1;
            nib = value[27:24];
        end
        else if (nz[5]) begin
            nib_idx = 3'd2;
            nib = value[23:20];
        end
        else if (nz[4]) begin
            nib_idx = 3'd3;
            nib = value[19:16];
        end
        else if (nz[3]) begin
            nib_idx = 3'd4;
            nib = value[15:12];
        end
        else if (nz[2]) begin
            nib_idx = 3'd5;
            nib = value[11:8];
        end
        else if (nz[1]) begin
            nib_idx = 3'd6;
            nib = value[7:4];
        end
        else begin
            nib_idx = 3'd7;
            nib = value[3:0];
        end
        if (nib[3]) begin
            sub_lz = 2'd0;
        end
        else if (nib[2]) begin
            sub_lz = 2'd1;
        end
        else if (nib[1]) begin
            sub_lz = 2'd2;
        end
        else begin
            sub_lz = 2'd3;
        end
        return {nib_idx, sub_lz};
    endfunction

    if (USE_GOLDSCHMIDT) begin : goldschmidt
        // Piecewise-linear reciprocal table for 1/x on [1, 2) indexed by
        // norm_d[30:23]: R1 = A[idx] - ((B[idx] * dx) >> 12) gives 18-bit
        // precision (|1 - x*R1| < 2^-16), so one parallel Goldschmidt step
        // reaches 32-bit exactness in 5 cycles and leaves a full cycle to
        // register the corrected and signed final result before steps_left == 1.
        function automatic logic [17:0] recip_lut_a(input logic [7:0] idx);
            case (idx)
            8'd0: begin return 18'd262143; end
            8'd1: begin return 18'd261124; end
            8'd2: begin return 18'd260112; end
            8'd3: begin return 18'd259108; end
            8'd4: begin return 18'd258111; end
            8'd5: begin return 18'd257122; end
            8'd6: begin return 18'd256141; end
            8'd7: begin return 18'd255167; end
            8'd8: begin return 18'd254200; end
            8'd9: begin return 18'd253241; end
            8'd10: begin return 18'd252289; end
            8'd11: begin return 18'd251344; end
            8'd12: begin return 18'd250406; end
            8'd13: begin return 18'd249475; end
            8'd14: begin return 18'd248551; end
            8'd15: begin return 18'd247634; end
            8'd16: begin return 18'd246724; end
            8'd17: begin return 18'd245820; end
            8'd18: begin return 18'd244923; end
            8'd19: begin return 18'd244032; end
            8'd20: begin return 18'd243148; end
            8'd21: begin return 18'd242270; end
            8'd22: begin return 18'd241399; end
            8'd23: begin return 18'd240534; end
            8'd24: begin return 18'd239675; end
            8'd25: begin return 18'd238822; end
            8'd26: begin return 18'd237975; end
            8'd27: begin return 18'd237134; end
            8'd28: begin return 18'd236299; end
            8'd29: begin return 18'd235470; end
            8'd30: begin return 18'd234646; end
            8'd31: begin return 18'd233829; end
            8'd32: begin return 18'd233017; end
            8'd33: begin return 18'd232211; end
            8'd34: begin return 18'd231410; end
            8'd35: begin return 18'd230615; end
            8'd36: begin return 18'd229825; end
            8'd37: begin return 18'd229040; end
            8'd38: begin return 18'd228261; end
            8'd39: begin return 18'd227488; end
            8'd40: begin return 18'd226719; end
            8'd41: begin return 18'd225956; end
            8'd42: begin return 18'd225198; end
            8'd43: begin return 18'd224444; end
            8'd44: begin return 18'd223696; end
            8'd45: begin return 18'd222953; end
            8'd46: begin return 18'd222215; end
            8'd47: begin return 18'd221481; end
            8'd48: begin return 18'd220753; end
            8'd49: begin return 18'd220029; end
            8'd50: begin return 18'd219310; end
            8'd51: begin return 18'd218596; end
            8'd52: begin return 18'd217886; end
            8'd53: begin return 18'd217181; end
            8'd54: begin return 18'd216480; end
            8'd55: begin return 18'd215784; end
            8'd56: begin return 18'd215093; end
            8'd57: begin return 18'd214405; end
            8'd58: begin return 18'd213722; end
            8'd59: begin return 18'd213044; end
            8'd60: begin return 18'd212370; end
            8'd61: begin return 18'd211700; end
            8'd62: begin return 18'd211034; end
            8'd63: begin return 18'd210373; end
            8'd64: begin return 18'd209715; end
            8'd65: begin return 18'd209062; end
            8'd66: begin return 18'd208413; end
            8'd67: begin return 18'd207767; end
            8'd68: begin return 18'd207126; end
            8'd69: begin return 18'd206489; end
            8'd70: begin return 18'd205855; end
            8'd71: begin return 18'd205226; end
            8'd72: begin return 18'd204600; end
            8'd73: begin return 18'd203978; end
            8'd74: begin return 18'd203360; end
            8'd75: begin return 18'd202746; end
            8'd76: begin return 18'd202135; end
            8'd77: begin return 18'd201528; end
            8'd78: begin return 18'd200925; end
            8'd79: begin return 18'd200325; end
            8'd80: begin return 18'd199729; end
            8'd81: begin return 18'd199136; end
            8'd82: begin return 18'd198547; end
            8'd83: begin return 18'd197961; end
            8'd84: begin return 18'd197379; end
            8'd85: begin return 18'd196800; end
            8'd86: begin return 18'd196225; end
            8'd87: begin return 18'd195653; end
            8'd88: begin return 18'd195084; end
            8'd89: begin return 18'd194518; end
            8'd90: begin return 18'd193956; end
            8'd91: begin return 18'd193397; end
            8'd92: begin return 18'd192842; end
            8'd93: begin return 18'd192289; end
            8'd94: begin return 18'd191740; end
            8'd95: begin return 18'd191193; end
            8'd96: begin return 18'd190650; end
            8'd97: begin return 18'd190110; end
            8'd98: begin return 18'd189573; end
            8'd99: begin return 18'd189039; end
            8'd100: begin return 18'd188508; end
            8'd101: begin return 18'd187980; end
            8'd102: begin return 18'd187455; end
            8'd103: begin return 18'd186933; end
            8'd104: begin return 18'd186414; end
            8'd105: begin return 18'd185897; end
            8'd106: begin return 18'd185384; end
            8'd107: begin return 18'd184873; end
            8'd108: begin return 18'd184365; end
            8'd109: begin return 18'd183860; end
            8'd110: begin return 18'd183358; end
            8'd111: begin return 18'd182858; end
            8'd112: begin return 18'd182361; end
            8'd113: begin return 18'd181867; end
            8'd114: begin return 18'd181375; end
            8'd115: begin return 18'd180886; end
            8'd116: begin return 18'd180400; end
            8'd117: begin return 18'd179917; end
            8'd118: begin return 18'd179435; end
            8'd119: begin return 18'd178957; end
            8'd120: begin return 18'd178481; end
            8'd121: begin return 18'd178008; end
            8'd122: begin return 18'd177537; end
            8'd123: begin return 18'd177068; end
            8'd124: begin return 18'd176602; end
            8'd125: begin return 18'd176139; end
            8'd126: begin return 18'd175678; end
            8'd127: begin return 18'd175219; end
            8'd128: begin return 18'd174763; end
            8'd129: begin return 18'd174309; end
            8'd130: begin return 18'd173857; end
            8'd131: begin return 18'd173408; end
            8'd132: begin return 18'd172961; end
            8'd133: begin return 18'd172516; end
            8'd134: begin return 18'd172074; end
            8'd135: begin return 18'd171634; end
            8'd136: begin return 18'd171196; end
            8'd137: begin return 18'd170760; end
            8'd138: begin return 18'd170327; end
            8'd139: begin return 18'd169896; end
            8'd140: begin return 18'd169467; end
            8'd141: begin return 18'd169040; end
            8'd142: begin return 18'd168615; end
            8'd143: begin return 18'd168193; end
            8'd144: begin return 18'd167772; end
            8'd145: begin return 18'd167354; end
            8'd146: begin return 18'd166937; end
            8'd147: begin return 18'd166523; end
            8'd148: begin return 18'd166111; end
            8'd149: begin return 18'd165701; end
            8'd150: begin return 18'd165293; end
            8'd151: begin return 18'd164887; end
            8'd152: begin return 18'd164483; end
            8'd153: begin return 18'd164080; end
            8'd154: begin return 18'd163680; end
            8'd155: begin return 18'd163282; end
            8'd156: begin return 18'd162886; end
            8'd157: begin return 18'd162491; end
            8'd158: begin return 18'd162099; end
            8'd159: begin return 18'd161708; end
            8'd160: begin return 18'd161319; end
            8'd161: begin return 18'd160933; end
            8'd162: begin return 18'd160548; end
            8'd163: begin return 18'd160164; end
            8'd164: begin return 18'd159783; end
            8'd165: begin return 18'd159403; end
            8'd166: begin return 18'd159026; end
            8'd167: begin return 18'd158650; end
            8'd168: begin return 18'd158276; end
            8'd169: begin return 18'd157903; end
            8'd170: begin return 18'd157533; end
            8'd171: begin return 18'd157164; end
            8'd172: begin return 18'd156796; end
            8'd173: begin return 18'd156431; end
            8'd174: begin return 18'd156067; end
            8'd175: begin return 18'd155705; end
            8'd176: begin return 18'd155345; end
            8'd177: begin return 18'd154986; end
            8'd178: begin return 18'd154629; end
            8'd179: begin return 18'd154273; end
            8'd180: begin return 18'd153919; end
            8'd181: begin return 18'd153567; end
            8'd182: begin return 18'd153217; end
            8'd183: begin return 18'd152868; end
            8'd184: begin return 18'd152520; end
            8'd185: begin return 18'd152174; end
            8'd186: begin return 18'd151830; end
            8'd187: begin return 18'd151487; end
            8'd188: begin return 18'd151146; end
            8'd189: begin return 18'd150806; end
            8'd190: begin return 18'd150468; end
            8'd191: begin return 18'd150132; end
            8'd192: begin return 18'd149797; end
            8'd193: begin return 18'd149463; end
            8'd194: begin return 18'd149131; end
            8'd195: begin return 18'd148800; end
            8'd196: begin return 18'd148471; end
            8'd197: begin return 18'd148143; end
            8'd198: begin return 18'd147817; end
            8'd199: begin return 18'd147492; end
            8'd200: begin return 18'd147169; end
            8'd201: begin return 18'd146847; end
            8'd202: begin return 18'd146526; end
            8'd203: begin return 18'd146207; end
            8'd204: begin return 18'd145889; end
            8'd205: begin return 18'd145572; end
            8'd206: begin return 18'd145257; end
            8'd207: begin return 18'd144944; end
            8'd208: begin return 18'd144631; end
            8'd209: begin return 18'd144320; end
            8'd210: begin return 18'd144010; end
            8'd211: begin return 18'd143702; end
            8'd212: begin return 18'd143395; end
            8'd213: begin return 18'd143089; end
            8'd214: begin return 18'd142785; end
            8'd215: begin return 18'd142482; end
            8'd216: begin return 18'd142180; end
            8'd217: begin return 18'd141879; end
            8'd218: begin return 18'd141580; end
            8'd219: begin return 18'd141282; end
            8'd220: begin return 18'd140985; end
            8'd221: begin return 18'd140689; end
            8'd222: begin return 18'd140395; end
            8'd223: begin return 18'd140102; end
            8'd224: begin return 18'd139810; end
            8'd225: begin return 18'd139519; end
            8'd226: begin return 18'd139230; end
            8'd227: begin return 18'd138942; end
            8'd228: begin return 18'd138655; end
            8'd229: begin return 18'd138369; end
            8'd230: begin return 18'd138084; end
            8'd231: begin return 18'd137801; end
            8'd232: begin return 18'd137518; end
            8'd233: begin return 18'd137237; end
            8'd234: begin return 18'd136957; end
            8'd235: begin return 18'd136678; end
            8'd236: begin return 18'd136400; end
            8'd237: begin return 18'd136123; end
            8'd238: begin return 18'd135848; end
            8'd239: begin return 18'd135573; end
            8'd240: begin return 18'd135300; end
            8'd241: begin return 18'd135028; end
            8'd242: begin return 18'd134757; end
            8'd243: begin return 18'd134487; end
            8'd244: begin return 18'd134218; end
            8'd245: begin return 18'd133950; end
            8'd246: begin return 18'd133683; end
            8'd247: begin return 18'd133417; end
            8'd248: begin return 18'd133153; end
            8'd249: begin return 18'd132889; end
            8'd250: begin return 18'd132626; end
            8'd251: begin return 18'd132365; end
            8'd252: begin return 18'd132104; end
            8'd253: begin return 18'd131845; end
            8'd254: begin return 18'd131586; end
            8'd255: begin return 18'd131329; end
            default: begin return 18'd131072; end
            endcase
        endfunction

        function automatic logic [9:0] recip_lut_b(input logic [7:0] idx);
            case (idx)
            8'd0: begin return 10'd1020; end
            8'd1: begin return 10'd1012; end
            8'd2: begin return 10'd1004; end
            8'd3: begin return 10'd997; end
            8'd4: begin return 10'd989; end
            8'd5: begin return 10'd981; end
            8'd6: begin return 10'd974; end
            8'd7: begin return 10'd967; end
            8'd8: begin return 10'd959; end
            8'd9: begin return 10'd952; end
            8'd10: begin return 10'd945; end
            8'd11: begin return 10'd938; end
            8'd12: begin return 10'd931; end
            8'd13: begin return 10'd924; end
            8'd14: begin return 10'd917; end
            8'd15: begin return 10'd910; end
            8'd16: begin return 10'd904; end
            8'd17: begin return 10'd897; end
            8'd18: begin return 10'd891; end
            8'd19: begin return 10'd884; end
            8'd20: begin return 10'd878; end
            8'd21: begin return 10'd871; end
            8'd22: begin return 10'd865; end
            8'd23: begin return 10'd859; end
            8'd24: begin return 10'd853; end
            8'd25: begin return 10'd847; end
            8'd26: begin return 10'd841; end
            8'd27: begin return 10'd835; end
            8'd28: begin return 10'd829; end
            8'd29: begin return 10'd823; end
            8'd30: begin return 10'd818; end
            8'd31: begin return 10'd812; end
            8'd32: begin return 10'd806; end
            8'd33: begin return 10'd801; end
            8'd34: begin return 10'd795; end
            8'd35: begin return 10'd790; end
            8'd36: begin return 10'd784; end
            8'd37: begin return 10'd779; end
            8'd38: begin return 10'd774; end
            8'd39: begin return 10'd769; end
            8'd40: begin return 10'd763; end
            8'd41: begin return 10'd758; end
            8'd42: begin return 10'd753; end
            8'd43: begin return 10'd748; end
            8'd44: begin return 10'd743; end
            8'd45: begin return 10'd738; end
            8'd46: begin return 10'd733; end
            8'd47: begin return 10'd729; end
            8'd48: begin return 10'd724; end
            8'd49: begin return 10'd719; end
            8'd50: begin return 10'd714; end
            8'd51: begin return 10'd710; end
            8'd52: begin return 10'd705; end
            8'd53: begin return 10'd701; end
            8'd54: begin return 10'd696; end
            8'd55: begin return 10'd692; end
            8'd56: begin return 10'd687; end
            8'd57: begin return 10'd683; end
            8'd58: begin return 10'd678; end
            8'd59: begin return 10'd674; end
            8'd60: begin return 10'd670; end
            8'd61: begin return 10'd666; end
            8'd62: begin return 10'd662; end
            8'd63: begin return 10'd657; end
            8'd64: begin return 10'd653; end
            8'd65: begin return 10'd649; end
            8'd66: begin return 10'd645; end
            8'd67: begin return 10'd641; end
            8'd68: begin return 10'd637; end
            8'd69: begin return 10'd633; end
            8'd70: begin return 10'd630; end
            8'd71: begin return 10'd626; end
            8'd72: begin return 10'd622; end
            8'd73: begin return 10'd618; end
            8'd74: begin return 10'd614; end
            8'd75: begin return 10'd611; end
            8'd76: begin return 10'd607; end
            8'd77: begin return 10'd603; end
            8'd78: begin return 10'd600; end
            8'd79: begin return 10'd596; end
            8'd80: begin return 10'd593; end
            8'd81: begin return 10'd589; end
            8'd82: begin return 10'd586; end
            8'd83: begin return 10'd582; end
            8'd84: begin return 10'd579; end
            8'd85: begin return 10'd575; end
            8'd86: begin return 10'd572; end
            8'd87: begin return 10'd569; end
            8'd88: begin return 10'd565; end
            8'd89: begin return 10'd562; end
            8'd90: begin return 10'd559; end
            8'd91: begin return 10'd556; end
            8'd92: begin return 10'd553; end
            8'd93: begin return 10'd549; end
            8'd94: begin return 10'd546; end
            8'd95: begin return 10'd543; end
            8'd96: begin return 10'd540; end
            8'd97: begin return 10'd537; end
            8'd98: begin return 10'd534; end
            8'd99: begin return 10'd531; end
            8'd100: begin return 10'd528; end
            8'd101: begin return 10'd525; end
            8'd102: begin return 10'd522; end
            8'd103: begin return 10'd519; end
            8'd104: begin return 10'd516; end
            8'd105: begin return 10'd514; end
            8'd106: begin return 10'd511; end
            8'd107: begin return 10'd508; end
            8'd108: begin return 10'd505; end
            8'd109: begin return 10'd502; end
            8'd110: begin return 10'd500; end
            8'd111: begin return 10'd497; end
            8'd112: begin return 10'd494; end
            8'd113: begin return 10'd492; end
            8'd114: begin return 10'd489; end
            8'd115: begin return 10'd486; end
            8'd116: begin return 10'd484; end
            8'd117: begin return 10'd481; end
            8'd118: begin return 10'd478; end
            8'd119: begin return 10'd476; end
            8'd120: begin return 10'd473; end
            8'd121: begin return 10'd471; end
            8'd122: begin return 10'd468; end
            8'd123: begin return 10'd466; end
            8'd124: begin return 10'd464; end
            8'd125: begin return 10'd461; end
            8'd126: begin return 10'd459; end
            8'd127: begin return 10'd456; end
            8'd128: begin return 10'd454; end
            8'd129: begin return 10'd452; end
            8'd130: begin return 10'd449; end
            8'd131: begin return 10'd447; end
            8'd132: begin return 10'd445; end
            8'd133: begin return 10'd442; end
            8'd134: begin return 10'd440; end
            8'd135: begin return 10'd438; end
            8'd136: begin return 10'd436; end
            8'd137: begin return 10'd433; end
            8'd138: begin return 10'd431; end
            8'd139: begin return 10'd429; end
            8'd140: begin return 10'd427; end
            8'd141: begin return 10'd425; end
            8'd142: begin return 10'd423; end
            8'd143: begin return 10'd420; end
            8'd144: begin return 10'd418; end
            8'd145: begin return 10'd416; end
            8'd146: begin return 10'd414; end
            8'd147: begin return 10'd412; end
            8'd148: begin return 10'd410; end
            8'd149: begin return 10'd408; end
            8'd150: begin return 10'd406; end
            8'd151: begin return 10'd404; end
            8'd152: begin return 10'd402; end
            8'd153: begin return 10'd400; end
            8'd154: begin return 10'd398; end
            8'd155: begin return 10'd396; end
            8'd156: begin return 10'd394; end
            8'd157: begin return 10'd392; end
            8'd158: begin return 10'd391; end
            8'd159: begin return 10'd389; end
            8'd160: begin return 10'd387; end
            8'd161: begin return 10'd385; end
            8'd162: begin return 10'd383; end
            8'd163: begin return 10'd381; end
            8'd164: begin return 10'd380; end
            8'd165: begin return 10'd378; end
            8'd166: begin return 10'd376; end
            8'd167: begin return 10'd374; end
            8'd168: begin return 10'd372; end
            8'd169: begin return 10'd371; end
            8'd170: begin return 10'd369; end
            8'd171: begin return 10'd367; end
            8'd172: begin return 10'd365; end
            8'd173: begin return 10'd364; end
            8'd174: begin return 10'd362; end
            8'd175: begin return 10'd360; end
            8'd176: begin return 10'd359; end
            8'd177: begin return 10'd357; end
            8'd178: begin return 10'd355; end
            8'd179: begin return 10'd354; end
            8'd180: begin return 10'd352; end
            8'd181: begin return 10'd351; end
            8'd182: begin return 10'd349; end
            8'd183: begin return 10'd347; end
            8'd184: begin return 10'd346; end
            8'd185: begin return 10'd344; end
            8'd186: begin return 10'd343; end
            8'd187: begin return 10'd341; end
            8'd188: begin return 10'd340; end
            8'd189: begin return 10'd338; end
            8'd190: begin return 10'd337; end
            8'd191: begin return 10'd335; end
            8'd192: begin return 10'd334; end
            8'd193: begin return 10'd332; end
            8'd194: begin return 10'd331; end
            8'd195: begin return 10'd329; end
            8'd196: begin return 10'd328; end
            8'd197: begin return 10'd326; end
            8'd198: begin return 10'd325; end
            8'd199: begin return 10'd323; end
            8'd200: begin return 10'd322; end
            8'd201: begin return 10'd321; end
            8'd202: begin return 10'd319; end
            8'd203: begin return 10'd318; end
            8'd204: begin return 10'd316; end
            8'd205: begin return 10'd315; end
            8'd206: begin return 10'd314; end
            8'd207: begin return 10'd312; end
            8'd208: begin return 10'd311; end
            8'd209: begin return 10'd310; end
            8'd210: begin return 10'd308; end
            8'd211: begin return 10'd307; end
            8'd212: begin return 10'd306; end
            8'd213: begin return 10'd304; end
            8'd214: begin return 10'd303; end
            8'd215: begin return 10'd302; end
            8'd216: begin return 10'd301; end
            8'd217: begin return 10'd299; end
            8'd218: begin return 10'd298; end
            8'd219: begin return 10'd297; end
            8'd220: begin return 10'd296; end
            8'd221: begin return 10'd294; end
            8'd222: begin return 10'd293; end
            8'd223: begin return 10'd292; end
            8'd224: begin return 10'd291; end
            8'd225: begin return 10'd289; end
            8'd226: begin return 10'd288; end
            8'd227: begin return 10'd287; end
            8'd228: begin return 10'd286; end
            8'd229: begin return 10'd285; end
            8'd230: begin return 10'd284; end
            8'd231: begin return 10'd282; end
            8'd232: begin return 10'd281; end
            8'd233: begin return 10'd280; end
            8'd234: begin return 10'd279; end
            8'd235: begin return 10'd278; end
            8'd236: begin return 10'd277; end
            8'd237: begin return 10'd276; end
            8'd238: begin return 10'd274; end
            8'd239: begin return 10'd273; end
            8'd240: begin return 10'd272; end
            8'd241: begin return 10'd271; end
            8'd242: begin return 10'd270; end
            8'd243: begin return 10'd269; end
            8'd244: begin return 10'd268; end
            8'd245: begin return 10'd267; end
            8'd246: begin return 10'd266; end
            8'd247: begin return 10'd265; end
            8'd248: begin return 10'd264; end
            8'd249: begin return 10'd263; end
            8'd250: begin return 10'd262; end
            8'd251: begin return 10'd261; end
            8'd252: begin return 10'd260; end
            8'd253: begin return 10'd259; end
            8'd254: begin return 10'd258; end
            8'd255: begin return 10'd257; end
            default: begin return 10'd256; end
            endcase
        endfunction

        // Pipeline state across ITERATIONS >= 7 cycles (steps_left = ITERATIONS down to 1).
        word_t div_mag_r;     // unsigned dividend magnitude
        word_t dvs_mag_r;     // unsigned divisor magnitude
        logic signed [34:0] div_plus_dvs_r;  // precomputed div_mag + dvs_mag
        logic signed [34:0] div_minus_dvs_r; // precomputed div_mag - dvs_mag
        word_t norm_d_r;      // left-normalized divisor
        logic [4:0] shift_r;  // leading-zero count of divisor magnitude
        logic [17:0] lut_a_r; // piecewise-linear intercept A[idx]
        logic [9:0] lut_b_r;  // piecewise-linear slope B[idx]
        logic [11:0] dx_r;    // sub-interval offset norm_d[22:11]
        logic [34:0] mul_a_r; // registered 35x34 multiplier input A (absorbed into DSP AREG)
        logic [33:0] mul_b_r; // registered 35x34 multiplier input B (absorbed into DSP BREG)
        word_t num_a_r;       // registered 32x18 numerator multiplier input A
        logic [17:0] num_b_r; // registered 32x18 numerator multiplier input B
        word_t q_est_r;       // 32-bit approximate quotient (within +-1 of exact)
        logic [32:0] prod_r;  // exact 33-bit product q_est_r * dvs_mag_r
        word_t final_value_r; // registered final signed/corrected output

        // Cycle 0 (fire): compute unsigned magnitudes, sign and div-by-zero
        // before registering so prep starts straight from unsigned dvs_mag_r.
        logic fire_signed;
        logic fire_rem;
        logic fire_div_neg;
        logic fire_dvs_neg;
        word_t fire_div_mag;
        word_t fire_dvs_mag;
        logic fire_by_zero;
        logic fire_neg;

        always_comb begin
            fire_signed = operation.op == DIV_SIGNED || operation.op == REM_SIGNED;
            fire_rem = operation.op == REM_SIGNED || operation.op == REM_UNSIGNED;
            fire_div_neg = fire_signed && operands[0][31];
            fire_dvs_neg = fire_signed && operands[1][31];
            fire_div_mag = fire_div_neg ? -operands[0] : operands[0];
            fire_dvs_mag = fire_dvs_neg ? -operands[1] : operands[1];
            fire_by_zero = operands[1] == '0;
            fire_neg = fire_rem ? fire_div_neg : (fire_div_neg != fire_dvs_neg) && !fire_by_zero;
        end

        // Stage 1 (prep): parallel CLZ, 3-stage explicit left-shift for norm_d,
        // and direct 12-bit leading-nibble window for recip_lut_a/b.
        logic [4:0] init_shift;
        word_t prep_s0;
        word_t prep_s1;
        word_t prep_norm_d;
        logic [11:0] prep_win12;
        (* max_fanout = 16 *) logic [7:0] prep_lut_idx;
        logic [17:0] prep_lut_a;
        logic [9:0] prep_lut_b;

        always_comb begin
            init_shift = count_leading_zeros(dvs_mag_r);
            case (init_shift[1:0])
                2'd0: begin
                    prep_s0 = dvs_mag_r;
                end

                2'd1: begin
                    prep_s0 = {dvs_mag_r[30:0], 1'b0};
                end

                2'd2: begin
                    prep_s0 = {dvs_mag_r[29:0], 2'b0};
                end

                default: begin
                    prep_s0 = {dvs_mag_r[28:0], 3'b0};
                end
            endcase
            case (init_shift[3:2])
                2'd0: begin
                    prep_s1 = prep_s0;
                end

                2'd1: begin
                    prep_s1 = {prep_s0[27:0], 4'b0};
                end

                2'd2: begin
                    prep_s1 = {prep_s0[23:0], 8'b0};
                end

                default: begin
                    prep_s1 = {prep_s0[19:0], 12'b0};
                end
            endcase
            prep_norm_d = init_shift[4] ? {prep_s1[15:0], 16'b0} : prep_s1;

            case (init_shift[4:2])
                3'd0: begin
                    prep_win12 = dvs_mag_r[31:20];
                end

                3'd1: begin
                    prep_win12 = dvs_mag_r[27:16];
                end

                3'd2: begin
                    prep_win12 = dvs_mag_r[23:12];
                end

                3'd3: begin
                    prep_win12 = dvs_mag_r[19:8];
                end

                3'd4: begin
                    prep_win12 = dvs_mag_r[15:4];
                end

                3'd5: begin
                    prep_win12 = dvs_mag_r[11:0];
                end

                3'd6: begin
                    prep_win12 = {dvs_mag_r[7:0], 4'b0};
                end

                default: begin
                    prep_win12 = {dvs_mag_r[3:0], 8'b0};
                end
            endcase
            case (init_shift[1:0])
                2'd0: begin
                    prep_lut_idx = prep_win12[10:3];
                end

                2'd1: begin
                    prep_lut_idx = prep_win12[9:2];
                end

                2'd2: begin
                    prep_lut_idx = prep_win12[8:1];
                end

                default: begin
                    prep_lut_idx = prep_win12[7:0];
                end
            endcase
            prep_lut_a = recip_lut_a(prep_lut_idx);
            prep_lut_b = recip_lut_b(prep_lut_idx);
        end

        // Stage 2 (r1): 18-bit reciprocal R1 = A - ((B * dx) >> 12) in one DSP.
        (* use_dsp = "yes", keep = "true" *) logic [21:0] lin_prod;
        logic [17:0] r1_next;

        assign lin_prod = lut_b_r * dx_r;
        assign r1_next = lut_a_r - {8'b0, lin_prod[21:12]};

        // Shared 35x34 multiplier split into four 18x17 DSP48E1 products, plus
        // parallel 32x18 numerator multiplier split into two 17x18 DSP48E1 products.
        logic [17:0] mul_a_lo;
        logic [16:0] mul_a_hi;
        logic [16:0] mul_b_lo;
        logic [16:0] mul_b_hi;
        (* use_dsp = "yes", keep = "true" *) logic [34:0] prod_ll;
        (* use_dsp = "yes", keep = "true" *) logic [34:0] prod_lh;
        (* use_dsp = "yes", keep = "true" *) logic [33:0] prod_hl;
        (* use_dsp = "yes", keep = "true" *) logic [33:0] prod_hh;
        logic [51:0] term0_hi;
        logic [51:0] term1_hi;
        logic [51:0] term2_hi;
        logic [51:0] csa_sum;
        logic [51:0] csa_carry;
        logic [68:0] mul_out;

        (* use_dsp = "yes", keep = "true" *) logic [34:0] num_prod_lo;
        (* use_dsp = "yes", keep = "true" *) logic [32:0] num_prod_hi;
        logic [49:0] num_out;
        logic [4:0] n1_rshift;
        logic [34:0] n1_s0;
        logic [34:0] n1_s1;
        logic [34:0] n1_q_next;
        word_t q_est_next;

        assign mul_a_lo = mul_a_r[17:0];
        assign mul_a_hi = mul_a_r[34:18];
        assign mul_b_lo = mul_b_r[16:0];
        assign mul_b_hi = mul_b_r[33:17];
        assign prod_ll = mul_a_lo * mul_b_lo;
        assign prod_lh = mul_a_lo * mul_b_hi;
        assign prod_hl = mul_a_hi * mul_b_lo;
        assign prod_hh = mul_a_hi * mul_b_hi;
        assign term0_hi = {prod_hh, prod_ll[34:17]};
        assign term1_hi = {17'b0, prod_lh};
        assign term2_hi = {17'b0, prod_hl, 1'b0};
        assign csa_sum = term0_hi ^ term1_hi ^ term2_hi;
        assign csa_carry = (term0_hi & term1_hi) | (term0_hi & term2_hi) | (term1_hi & term2_hi);
        assign mul_out = {csa_sum + {csa_carry[50:0], 1'b0}, prod_ll[16:0]};

        assign num_prod_lo = num_a_r[16:0] * num_b_r;
        assign num_prod_hi = num_a_r[31:17] * num_b_r;
        assign num_out = {num_prod_hi + {15'b0, num_prod_lo[34:17]}, num_prod_lo[16:0]};
        assign n1_rshift = 5'd31 - shift_r;
        assign q_est_next = mul_out[68] ? 32'hFFFF_FFFF : mul_out[67:36];

        // 3-stage explicit barrel right-shifter for (div_mag * R1) >> (46 - shift).
        always_comb begin
            logic [34:0] n1_raw;

            n1_raw = num_out[49:15];
            case (n1_rshift[1:0])
                2'd0: begin
                    n1_s0 = n1_raw;
                end

                2'd1: begin
                    n1_s0 = {1'b0, n1_raw[34:1]};
                end

                2'd2: begin
                    n1_s0 = {2'b0, n1_raw[34:2]};
                end

                default: begin
                    n1_s0 = {3'b0, n1_raw[34:3]};
                end
            endcase
            case (n1_rshift[3:2])
                2'd0: begin
                    n1_s1 = n1_s0;
                end

                2'd1: begin
                    n1_s1 = {4'b0, n1_s0[34:4]};
                end

                2'd2: begin
                    n1_s1 = {8'b0, n1_s0[34:8]};
                end

                default: begin
                    n1_s1 = {12'b0, n1_s0[34:12]};
                end
            endcase
            n1_q_next = n1_rshift[4] ? {16'b0, n1_s1[34:16]} : n1_s1;
        end

        // No async reset on multiplier input registers so synthesis absorbs them into DSP AREG/BREG.
        always_ff @(posedge clk) begin
            if (busy) begin
                case (steps_left)
                    STEP_W'(ITERATIONS - 1): begin // r1 -> d1_n1
                        mul_a_r <= {3'b000, norm_d_r};
                        mul_b_r <= {16'b0, r1_next};
                        num_a_r <= div_mag_r;
                        num_b_r <= r1_next;
                    end

                    STEP_W'(ITERATIONS - 2): begin // d1_n1 -> q_est (zero-carry 1's-complement F1)
                        mul_a_r <= n1_q_next;
                        mul_b_r <= ~mul_out[49:16];
                    end

                    STEP_W'(ITERATIONS - 3): begin // q_est -> rem_mul
                        mul_a_r <= {3'b000, q_est_next};
                        mul_b_r <= {2'b00, dvs_mag_r};
                    end

                    default: begin
                    end
                endcase
            end
        end

        // Keep flush on busy only so late flush_units does not gate the CEs of
        // the wide datapath registers.
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                busy <= 1'b0;
            end
            else if (flush) begin
                busy <= 1'b0;
            end
            else if (fire) begin
                busy <= 1'b1;
            end
            else if (busy && steps_left == STEP_W'(1)) begin
                busy <= 1'b0;
            end
        end

        // Exact +-1 remainder correction (three parallel subtractors using
        // precomputed div+-dvs) and sign negation registered at steps_left == ITERATIONS - 5,
        // so result.value exits straight from flip-flops at steps_left == 1.
        logic signed [34:0] rem0;
        logic signed [34:0] rem_plus;
        logic signed [34:0] rem_minus;
        word_t exact_q;
        word_t exact_r;
        word_t magnitude;
        word_t final_comb;

        always_comb begin
            rem0 = $signed({3'b000, div_mag_r}) - $signed({2'b00, prod_r});
            rem_plus = div_plus_dvs_r - $signed({2'b00, prod_r});
            rem_minus = div_minus_dvs_r - $signed({2'b00, prod_r});
            if (rem0[34]) begin
                exact_q = q_est_r - 32'd1;
                exact_r = rem_plus[31:0];
            end
            else if (!rem_minus[34]) begin
                exact_q = q_est_r + 32'd1;
                exact_r = rem_minus[31:0];
            end
            else begin
                exact_q = q_est_r;
                exact_r = rem0[31:0];
            end
            if (div_by_zero) begin
                magnitude = remainder_wanted ? div_mag_r : 32'hFFFF_FFFF;
            end
            else begin
                magnitude = remainder_wanted ? exact_r : exact_q;
            end
            final_comb = (magnitude ^ {32{negative}}) + word_t'(negative);
            result.valid = busy && steps_left == STEP_W'(1);
            result.tag = tag;
            result.value = final_value_r;
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                steps_left <= '0;
                tag <= '0;
                signed_op_r <= 1'b0;
                remainder_wanted <= 1'b0;
                negative <= 1'b0;
                div_by_zero <= 1'b0;
                div_mag_r <= '0;
                dvs_mag_r <= '0;
                div_plus_dvs_r <= '0;
                div_minus_dvs_r <= '0;
                norm_d_r <= '0;
                shift_r <= '0;
                lut_a_r <= '0;
                lut_b_r <= '0;
                dx_r <= '0;
                q_est_r <= '0;
                prod_r <= '0;
                final_value_r <= '0;
            end
            else if (fire) begin
                steps_left <= STEP_W'(ITERATIONS);
                tag <= operation.tag;
                signed_op_r <= fire_signed;
                remainder_wanted <= fire_rem;
                negative <= fire_neg;
                div_by_zero <= fire_by_zero;
                div_mag_r <= fire_div_mag;
                dvs_mag_r <= fire_dvs_mag;
            end
            else if (busy) begin
                case (steps_left)
                    STEP_W'(ITERATIONS): begin // prep
                        shift_r <= init_shift;
                        norm_d_r <= prep_norm_d;
                        lut_a_r <= prep_lut_a;
                        lut_b_r <= prep_lut_b;
                        dx_r <= prep_norm_d[22:11];
                        div_plus_dvs_r <= $signed({3'b000, div_mag_r}) + $signed({3'b000, dvs_mag_r});
                        div_minus_dvs_r <= $signed({3'b000, div_mag_r}) - $signed({3'b000, dvs_mag_r});
                    end

                    STEP_W'(ITERATIONS - 3): begin // q_est
                        q_est_r <= q_est_next;
                    end

                    STEP_W'(ITERATIONS - 4): begin // rem_mul
                        prod_r <= mul_out[32:0];
                    end

                    STEP_W'(ITERATIONS - 5): begin // correct_and_sign
                        final_value_r <= final_comb;
                    end

                    default: begin
                    end
                endcase
                steps_left <= steps_left - 1'b1;
            end
        end
    end
    else begin : srt
        // Short-latency configurations (ITERATIONS < 7, i.e. BITS >= 6):
        // minimal-redundant carry-save radix-4 SRT.
        localparam bit PREP_STAGE = ITERATIONS >= 3;
        localparam int TOTAL_STEPS = 16;
        localparam int WORK_STEPS = PREP_STAGE ? (TOTAL_STEPS - 1) : TOTAL_STEPS;
        localparam int WORK_CYCLES = PREP_STAGE ? (ITERATIONS - 2) : (ITERATIONS > 1 ? ITERATIONS - 1 : 1);
        localparam int BASE_STEPS = WORK_STEPS / WORK_CYCLES;
        localparam int EXTRA_CYCLES = WORK_STEPS % WORK_CYCLES;
        localparam int MAX_STEPS = EXTRA_CYCLES > 0 ? BASE_STEPS + 1 : BASE_STEPS;
        localparam int WORK_START = PREP_STAGE ? (ITERATIONS - 1) : ITERATIONS;

        typedef logic [35:0] rem_t;
        typedef logic [31:0] shift_bits_t;
        typedef enum logic [2:0] {
            DIG_ZERO = 3'd0,
            DIG_P1   = 3'd1,
            DIG_P2   = 3'd2,
            DIG_M1   = 3'd3,
            DIG_M2   = 3'd4
        } srt_digit_t;

        function automatic srt_digit_t select_digit(input logic [2:0] d_hi_in, input logic signed [6:0] est);
            case (d_hi_in)
                3'd0: begin
                    if (est >= 7'sd12) begin return DIG_P2; end
                    else if (est >= 7'sd4) begin return DIG_P1; end
                    else if (est >= -7'sd4) begin return DIG_ZERO; end
                    else if (est >= -7'sd13) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd1: begin
                    if (est >= 7'sd14) begin return DIG_P2; end
                    else if (est >= 7'sd5) begin return DIG_P1; end
                    else if (est >= -7'sd5) begin return DIG_ZERO; end
                    else if (est >= -7'sd15) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd2: begin
                    if (est >= 7'sd15) begin return DIG_P2; end
                    else if (est >= 7'sd5) begin return DIG_P1; end
                    else if (est >= -7'sd5) begin return DIG_ZERO; end
                    else if (est >= -7'sd16) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd3: begin
                    if (est >= 7'sd17) begin return DIG_P2; end
                    else if (est >= 7'sd6) begin return DIG_P1; end
                    else if (est >= -7'sd5) begin return DIG_ZERO; end
                    else if (est >= -7'sd17) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd4: begin
                    if (est >= 7'sd19) begin return DIG_P2; end
                    else if (est >= 7'sd7) begin return DIG_P1; end
                    else if (est >= -7'sd6) begin return DIG_ZERO; end
                    else if (est >= -7'sd19) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd5: begin
                    if (est >= 7'sd20) begin return DIG_P2; end
                    else if (est >= 7'sd7) begin return DIG_P1; end
                    else if (est >= -7'sd6) begin return DIG_ZERO; end
                    else if (est >= -7'sd20) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                3'd6: begin
                    if (est >= 7'sd22) begin return DIG_P2; end
                    else if (est >= 7'sd8) begin return DIG_P1; end
                    else if (est >= -7'sd6) begin return DIG_ZERO; end
                    else if (est >= -7'sd21) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end

                default: begin
                    if (est >= 7'sd24) begin return DIG_P2; end
                    else if (est >= 7'sd9) begin return DIG_P1; end
                    else if (est >= -7'sd7) begin return DIG_ZERO; end
                    else if (est >= -7'sd23) begin return DIG_M1; end
                    else begin return DIG_M2; end
                end
            endcase
        endfunction

        logic [4:0] shift_count;
        word_t norm_divisor;
        rem_t rem_sum;
        rem_t rem_carry;
        shift_bits_t dividend_bits;
        word_t quot_q;
        word_t quot_qm;

        word_t prep_dividend;
        word_t prep_divisor;
        logic prep_signed;
        logic prep_wants_rem;
        logic dividend_negative;
        logic divisor_negative;
        word_t dividend_magnitude;
        word_t divisor_magnitude;
        logic [4:0] init_shift;
        word_t prep_norm_d;
        logic [63:0] shifted_dividend;
        logic prep_fold;
        rem_t prep_init_sum;
        word_t prep_init_q;
        word_t prep_init_qm;
        rem_t prep_step_sum;
        rem_t prep_step_carry;
        shift_bits_t prep_step_bits;
        word_t prep_step_q;
        word_t prep_step_qm;
        logic prep_negative;
        logic prep_by_zero;

        always_comb begin
            logic [30:0] rem_hi;
            rem_t s_shift0;
            srt_digit_t dig0;
            rem_t add0;
            logic cin0;
            rem_t c_in0;
            rem_t p_d1;
            rem_t p_d2;

            if (PREP_STAGE) begin
                prep_dividend = dividend_bits;
                prep_divisor = norm_divisor;
                prep_signed = signed_op_r;
                prep_wants_rem = remainder_wanted;
            end
            else begin
                prep_dividend = operands[0];
                prep_divisor = operands[1];
                prep_signed = operation.op == DIV_SIGNED || operation.op == REM_SIGNED;
                prep_wants_rem = operation.op == REM_SIGNED || operation.op == REM_UNSIGNED;
            end
            dividend_negative = prep_signed && prep_dividend[31];
            divisor_negative = prep_signed && prep_divisor[31];
            dividend_magnitude = dividend_negative ? -prep_dividend : prep_dividend;
            divisor_magnitude = divisor_negative ? -prep_divisor : prep_divisor;
            init_shift = count_leading_zeros(divisor_magnitude);
            prep_norm_d = divisor_magnitude << init_shift;
            shifted_dividend = {32'd0, dividend_magnitude} << init_shift;
            prep_by_zero = prep_divisor == '0;
            prep_negative = prep_wants_rem ? dividend_negative :
                (dividend_negative != divisor_negative) && !prep_by_zero;

            rem_hi = shifted_dividend[62:32];
            prep_fold = !prep_by_zero && (rem_hi[30:28] >= prep_norm_d[31:29]);
            prep_init_sum = prep_by_zero ? {4'b0000, dividend_magnitude} :
                (prep_fold ? ({5'b00000, rem_hi} - {4'b0000, prep_norm_d}) : {5'b00000, rem_hi});
            prep_init_q = prep_fold ? 32'd1 : 32'd0;
            prep_init_qm = prep_fold ? 32'd0 : 32'hFFFF_FFFF;

            s_shift0 = {prep_init_sum[33:0], shifted_dividend[31:30]};
            dig0 = select_digit(prep_norm_d[30:28], $signed(s_shift0[34:28]));
            p_d1 = {4'b0000, prep_norm_d};
            p_d2 = {3'b000, prep_norm_d, 1'b0};
            case (dig0)
                DIG_P2: begin
                    add0 = ~p_d2;
                    cin0 = 1'b1;
                    prep_step_q = {prep_init_q[29:0], 2'b10};
                    prep_step_qm = {prep_init_q[29:0], 2'b01};
                end

                DIG_P1: begin
                    add0 = ~p_d1;
                    cin0 = 1'b1;
                    prep_step_q = {prep_init_q[29:0], 2'b01};
                    prep_step_qm = {prep_init_q[29:0], 2'b00};
                end

                DIG_ZERO: begin
                    add0 = '0;
                    cin0 = 1'b0;
                    prep_step_q = {prep_init_q[29:0], 2'b00};
                    prep_step_qm = {prep_init_qm[29:0], 2'b11};
                end

                DIG_M1: begin
                    add0 = p_d1;
                    cin0 = 1'b0;
                    prep_step_q = {prep_init_qm[29:0], 2'b11};
                    prep_step_qm = {prep_init_qm[29:0], 2'b10};
                end

                default: begin
                    add0 = p_d2;
                    cin0 = 1'b0;
                    prep_step_q = {prep_init_qm[29:0], 2'b10};
                    prep_step_qm = {prep_init_qm[29:0], 2'b01};
                end
            endcase
            c_in0 = {35'd0, cin0};
            if (prep_by_zero) begin
                prep_step_sum = {4'b0000, dividend_magnitude};
                prep_step_carry = '0;
            end
            else if (dig0 == DIG_ZERO) begin
                prep_step_sum = s_shift0;
                prep_step_carry = '0;
            end
            else begin
                prep_step_sum = s_shift0 ^ c_in0 ^ add0;
                prep_step_carry = ((s_shift0 & c_in0) | (s_shift0 & add0) | (c_in0 & add0)) << 1;
            end
            prep_step_bits = {shifted_dividend[29:0], 2'b00};
        end

        logic [2:0] d_hi;
        rem_t pos_d1;
        rem_t pos_d2;
        rem_t neg_d1;
        rem_t neg_d2;

        assign d_hi = norm_divisor[30:28];
        assign pos_d1 = {4'b0000, norm_divisor};
        assign pos_d2 = {3'b000, norm_divisor, 1'b0};
        assign neg_d1 = ~pos_d1;
        assign neg_d2 = ~pos_d2;

        for (genvar s = 0; s < MAX_STEPS; s++) begin : srt_steps
            rem_t in_sum;
            rem_t in_carry;
            shift_bits_t in_bits;
            word_t in_q;
            word_t in_qm;
            rem_t s_shift;
            rem_t c_shift;
            logic signed [6:0] est;
            srt_digit_t digit;
            rem_t addend;
            logic neg_cin;
            rem_t c_in;
            rem_t csa_sum;
            rem_t csa_carry;
            rem_t out_sum;
            rem_t out_carry;
            shift_bits_t out_bits;
            word_t out_q;
            word_t out_qm;

            if (s == 0) begin : from_regs
                assign in_sum = rem_sum;
                assign in_carry = rem_carry;
                assign in_bits = dividend_bits;
                assign in_q = quot_q;
                assign in_qm = quot_qm;
            end
            else begin : from_prev
                assign in_sum = srt_steps[s - 1].out_sum;
                assign in_carry = srt_steps[s - 1].out_carry;
                assign in_bits = srt_steps[s - 1].out_bits;
                assign in_q = srt_steps[s - 1].out_q;
                assign in_qm = srt_steps[s - 1].out_qm;
            end

            assign s_shift = {in_sum[33:0], in_bits[31:30]};
            assign c_shift = {in_carry[33:0], 2'b00};
            assign est = $signed(s_shift[34:28] + c_shift[34:28]);
            assign digit = select_digit(d_hi, est);

            always_comb begin
                case (digit)
                    DIG_P2: begin
                        addend = neg_d2;
                        neg_cin = 1'b1;
                        out_q = {in_q[29:0], 2'b10};
                        out_qm = {in_q[29:0], 2'b01};
                    end

                    DIG_P1: begin
                        addend = neg_d1;
                        neg_cin = 1'b1;
                        out_q = {in_q[29:0], 2'b01};
                        out_qm = {in_q[29:0], 2'b00};
                    end

                    DIG_ZERO: begin
                        addend = '0;
                        neg_cin = 1'b0;
                        out_q = {in_q[29:0], 2'b00};
                        out_qm = {in_qm[29:0], 2'b11};
                    end

                    DIG_M1: begin
                        addend = pos_d1;
                        neg_cin = 1'b0;
                        out_q = {in_qm[29:0], 2'b11};
                        out_qm = {in_qm[29:0], 2'b10};
                    end

                    default: begin
                        addend = pos_d2;
                        neg_cin = 1'b0;
                        out_q = {in_qm[29:0], 2'b10};
                        out_qm = {in_qm[29:0], 2'b01};
                    end
                endcase
            end

            assign c_in = {in_carry[33:0], 1'b0, neg_cin};
            assign csa_sum = s_shift ^ c_in ^ addend;
            assign csa_carry = ((s_shift & c_in) | (s_shift & addend) | (c_in & addend)) << 1;
            assign out_sum = digit == DIG_ZERO ? s_shift : csa_sum;
            assign out_carry = digit == DIG_ZERO ? c_shift : csa_carry;
            assign out_bits = {in_bits[29:0], 2'b00};
        end

        logic use_extra;
        rem_t next_sum;
        rem_t next_carry;
        shift_bits_t next_bits;
        word_t next_q;
        word_t next_qm;

        assign use_extra = EXTRA_CYCLES > 0 && int'(steps_left) > WORK_START - EXTRA_CYCLES;
        if (BASE_STEPS == 0) begin : sparse_steps
            assign next_sum = use_extra ? srt_steps[MAX_STEPS - 1].out_sum : rem_sum;
            assign next_carry = use_extra ? srt_steps[MAX_STEPS - 1].out_carry : rem_carry;
            assign next_bits = use_extra ? srt_steps[MAX_STEPS - 1].out_bits : dividend_bits;
            assign next_q = use_extra ? srt_steps[MAX_STEPS - 1].out_q : quot_q;
            assign next_qm = use_extra ? srt_steps[MAX_STEPS - 1].out_qm : quot_qm;
        end
        else begin : dense_steps
            assign next_sum = use_extra ? srt_steps[MAX_STEPS - 1].out_sum : srt_steps[BASE_STEPS - 1].out_sum;
            assign next_carry = use_extra ? srt_steps[MAX_STEPS - 1].out_carry : srt_steps[BASE_STEPS - 1].out_carry;
            assign next_bits = use_extra ? srt_steps[MAX_STEPS - 1].out_bits : srt_steps[BASE_STEPS - 1].out_bits;
            assign next_q = use_extra ? srt_steps[MAX_STEPS - 1].out_q : srt_steps[BASE_STEPS - 1].out_q;
            assign next_qm = use_extra ? srt_steps[MAX_STEPS - 1].out_qm : srt_steps[BASE_STEPS - 1].out_qm;
        end

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                busy <= 1'b0;
                steps_left <= '0;
                tag <= '0;
                signed_op_r <= 1'b0;
                remainder_wanted <= 1'b0;
                negative <= 1'b0;
                div_by_zero <= 1'b0;
                shift_count <= '0;
                norm_divisor <= '0;
                rem_sum <= '0;
                rem_carry <= '0;
                dividend_bits <= '0;
                quot_q <= '0;
                quot_qm <= '0;
            end
            else if (flush) begin
                busy <= 1'b0;
            end
            else if (fire) begin
                busy <= 1'b1;
                steps_left <= STEP_W'(ITERATIONS);
                tag <= operation.tag;
                signed_op_r <= operation.op == DIV_SIGNED || operation.op == REM_SIGNED;
                remainder_wanted <= operation.op == REM_SIGNED || operation.op == REM_UNSIGNED;
                if (PREP_STAGE) begin
                    dividend_bits <= operands[0];
                    norm_divisor <= operands[1];
                    rem_sum <= '0;
                    rem_carry <= '0;
                    quot_q <= '0;
                    quot_qm <= 32'hFFFF_FFFF;
                end
                else begin
                    negative <= prep_negative;
                    div_by_zero <= prep_by_zero;
                    shift_count <= init_shift;
                    norm_divisor <= prep_norm_d;
                    rem_sum <= prep_init_sum;
                    rem_carry <= '0;
                    dividend_bits <= shifted_dividend[31:0];
                    quot_q <= prep_init_q;
                    quot_qm <= prep_init_qm;
                end
            end
            else if (busy) begin
                if (PREP_STAGE && steps_left == STEP_W'(ITERATIONS)) begin
                    negative <= prep_negative;
                    div_by_zero <= prep_by_zero;
                    shift_count <= init_shift;
                    norm_divisor <= prep_norm_d;
                    rem_sum <= prep_step_sum;
                    rem_carry <= prep_step_carry;
                    dividend_bits <= prep_step_bits;
                    quot_q <= prep_step_q;
                    quot_qm <= prep_step_qm;
                end
                else if (!div_by_zero && steps_left > STEP_W'(1)) begin
                    rem_sum <= next_sum;
                    rem_carry <= next_carry;
                    dividend_bits <= next_bits;
                    quot_q <= next_q;
                    quot_qm <= next_qm;
                end
                steps_left <= steps_left - 1'b1;
                if (steps_left == STEP_W'(1)) begin
                    busy <= 1'b0;
                end
            end
        end

        rem_t final_sum_in;
        rem_t final_carry_in;
        word_t final_q_in;
        word_t final_qm_in;
        rem_t rem_assimilated;
        logic rem_negative;
        word_t restored_rem;
        word_t final_rem;
        word_t final_quot;
        word_t magnitude;

        assign final_sum_in = ITERATIONS == 1 ? srt_steps[MAX_STEPS - 1].out_sum : rem_sum;
        assign final_carry_in = ITERATIONS == 1 ? srt_steps[MAX_STEPS - 1].out_carry : rem_carry;
        assign final_q_in = ITERATIONS == 1 ? srt_steps[MAX_STEPS - 1].out_q : quot_q;
        assign final_qm_in = ITERATIONS == 1 ? srt_steps[MAX_STEPS - 1].out_qm : quot_qm;
        assign rem_assimilated = final_sum_in + final_carry_in;
        assign rem_negative = rem_assimilated[35];
        assign restored_rem = rem_negative ? rem_assimilated[31:0] + norm_divisor : rem_assimilated[31:0];
        assign final_rem = restored_rem >> shift_count;
        assign final_quot = rem_negative ? final_qm_in : final_q_in;

        always_comb begin
            if (div_by_zero) begin
                magnitude = remainder_wanted ? rem_sum[31:0] : 32'hFFFF_FFFF;
            end
            else begin
                magnitude = remainder_wanted ? final_rem : final_quot;
            end
            result.valid = busy && steps_left == STEP_W'(1);
            result.tag = tag;
            result.value = (magnitude ^ {32{negative}}) + word_t'(negative);
        end
    end
endmodule
`endif // DIV_UNIT_SV
