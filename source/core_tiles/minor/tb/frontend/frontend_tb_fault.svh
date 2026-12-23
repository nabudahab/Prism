// frontend_tb case fault: a jump to FAULT_BASE delivers a fetch fault with
// mtval FAULT_BASE; the trap handler at TRAP_VECTOR then jumps to a 32-bit
// instruction at FAULT_BASE-2, whose second half faults, so the fault carries
// pc FAULT_BASE-2 and mtval FAULT_BASE. Fetch stops after each fault until
// the trap entry redirects it.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb

task automatic case_fault();
    int faults;

    reset_case("fault", 1'b1);
    load_fault();
    run_case();
    faults = 0;
    foreach (arrival_log[index]) begin
        if (arrival_log[index].pc == FAULT_BASE || arrival_log[index].pc == FAULT_BASE - 2) begin
            faults++;
        end
    end
    if (faults !== 2) begin
        fail($sformatf("%0d fetch faults reached execute, expected 2", faults));
    end
    expect_register(9, 32'd1);
    expect_register(10, 32'd0);
endtask
