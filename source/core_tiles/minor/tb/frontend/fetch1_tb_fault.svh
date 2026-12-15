// fetch1_tb case fault: line 0x200 faults. After the fault line, no request
// is made (fetch1.cc:557-567, FetchWaitingForPC) until a prediction for the
// stream restarts fetch (changeStream sets FetchRunning, fetch1.cc:489-511).
// SUSPEND stops fetch until the next execute redirect; HALT ignores
// predictions until the next execute redirect, which the module header
// states for this core (gem5 ignores even execute redirects while halted,
// fetch1.cc:595-598).
// Run: make sim source/core_tiles/minor/core.toml BENCH=fetch1_tb

task automatic case_fault();
    int previous;
    logic seen;

    reset_case("fault");
    fault_low = 32'h200;
    fault_high = 32'h208;
    set_execute(BRANCH_INTERRUPT, 32'h1f8, 0);
    idle(10);
    seen = 1'b0;
    foreach (line_log[index]) begin
        if (line_log[index].address == 32'h200) begin
            seen = line_log[index].fault;
        end
    end
    if (seen !== 1'b1) begin
        fail("line 0x200 did not arrive with access_fault");
    end
    previous = reserves;
    idle(LIMIT + 8);
    if (reserves !== previous || fetch_idle !== 1'b1) begin
        fail("fetch continued after a fault line");
    end
    set_prediction(model_stream, 32'h100);
    idle(4);
    if (reserves === previous) begin
        fail("a prediction did not restart fetch after a fault");
    end

    set_execute(BRANCH_SUSPEND, 32'h120, model_prediction);
    idle(4);
    previous = reserves;
    idle(8);
    if (reserves !== previous) begin
        fail("fetch continued after SUSPEND");
    end
    set_execute(BRANCH_INTERRUPT, 32'h140, model_prediction);
    idle(4);
    if (reserves === previous) begin
        fail("an execute redirect did not end SUSPEND");
    end

    set_execute(BRANCH_HALT, 32'h160, model_prediction);
    idle(4);
    previous = reserves;
    set_prediction(model_stream, 32'h180);
    idle(8);
    if (reserves !== previous) begin
        fail("a prediction restarted fetch after HALT");
    end
    set_execute(BRANCH_INTERRUPT, 32'h1a0, model_prediction);
    idle(4);
    if (reserves === previous) begin
        fail("an execute redirect did not end HALT");
    end
    idle(6);
    $display("fetch1_tb fault: %0d lines", line_log.size());
endtask
