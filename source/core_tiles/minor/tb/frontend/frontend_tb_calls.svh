// frontend_tb case calls: a six-iteration loop calls one function with jal
// and another with c.jal; they return with jalr x0, 0(x1) and c.jr x1. The
// return-address stack predicts every return from the first call, the BTB
// predicts each call from its second execution, and the loop branch learns
// as LocalBP's two-bit counter allows. Squashes of wrong-path calls after
// each mispredict must leave the stack intact. In a BTB of 8 entries, the
// smallest, the call at 0x008 and the loop branch at 0x010 replace each
// other's entry, so neither ever finds its own.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_calls();
    reset_case("calls", 1'b1);
    load_calls();
    run_case();
    if (BTB_ENTRIES > 8) begin
        expect_outcomes(32'h008, 1, 5, 0, 0);
        expect_outcomes(32'h010, 2, 3, 1, 0);
    end
    else begin
        expect_outcomes(32'h008, 6, 0, 0, 0);
        expect_outcomes(32'h010, 5, 0, 0, 0);
    end
    expect_outcomes(32'h00c, 1, 5, 0, 0);
    expect_outcomes(32'h044, 0, 6, 0, 0);
    expect_outcomes(32'h062, 0, 6, 0, 0);
    expect_register(6, 32'd18);
endtask
