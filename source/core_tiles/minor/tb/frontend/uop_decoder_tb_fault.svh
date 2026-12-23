// uop_decoder_tb case fault: a fetch fault from fetch2.
// Run: make sim source/core_tiles/minor/core.toml BENCH=uop_decoder_tb

// A fetch fault keeps fetch2's mtval as imm and carries no encoding.
task automatic check_fault();
    decode("fetch fault at a line start", 32'h0000_1234);
    fetched.access_fault = 1'b1;
    #1;
    if (uop.kind !== KIND_FAULT || uop.fault_cause !== trap_causes_pkg::INSTRUCTION_ACCESS_FAULT[7:0] ||
        uop.imm !== 32'h0000_1234 || uop.any_unit !== 1'b1 || uop.no_cost !== 1'b0 || uop.instruction !== '0 ||
        uop.compressed !== 1'b0 || uop.read_rs1 !== 1'b0 || uop.read_rs2 !== 1'b0 || uop.write_rd !== 1'b0 ||
        uop.serialize_after !== 1'b0 || uop.is_call !== 1'b0 || uop.is_return !== 1'b0) begin
        fail($sformatf("fetch fault: kind %s cause %0d imm %h any_unit %b no_cost %b", uop.kind.name(), uop.fault_cause,
            uop.imm, uop.any_unit, uop.no_cost));
    end
    if (uop.pc !== fetched.pc || uop.stream !== fetched.stream) begin
        fail("a fetch fault keeps pc and stream");
    end
endtask
