`timescale 1ps/1ps

// One AMD CARRY4 from Vivado's simprims_ver timing library, annotated with
// carry4_tb.sdf: slow-corner input-to-O delays from one routed CARRY4, with
// every pulse accepted. O drives a scalar and a bus slice beside another
// driver of the same bus. No Prism RTL or script takes part.
// Stimulus: S[2] and S[3] pulse for 108 ps and 199 ps, and CI pulses for 18 ps
// while their path events are pending; DI, S and CI then stay 0.
// Property: after all inputs settle, O equals its zero-delay value
// S ^ carry = 4'b0000. A model that keeps a stale O bit fails with $fatal.
// Run: sh verification/gate_level/carry4_reproducer/run.sh
module carry4_tb;
    logic carry_in = 1'b0;
    logic [3:0] select_value = 4'b0000;
    logic [3:0] data_value = 4'b1111;
    wire high_sum;
    wire [31:0] sum_bus;

    assign sum_bus[31] = 1'b0;
    assign sum_bus[27:0] = {7{select_value}};

    CARRY4 carry (
        .CI(carry_in),
        .CYINIT(1'b0),
        .DI(data_value),
        .S(select_value),
        .CO(),
        .O({high_sum, sum_bus[30:28]})
    );

    initial begin
        // Changing DI exercises its paths before the overlapping trial.
        #1000;
        data_value = 4'b0000;
        // 9 ns exceeds the longest annotated path of 618 ps.
        #9000;
        if ({high_sum, sum_bus[30:28]} !== 4'b0000) begin
            $fatal(1, "CARRY4 O fails to settle before the trial");
        end
        select_value = 4'b1100;
        #108;
        select_value = 4'b1000;
        // CI rises 10 ps after S[2] falls, while S[2]'s path events are pending.
        #10;
        carry_in = 1'b1;
        #18;
        carry_in = 1'b0;
        // 108 + 10 + 18 + 63 = 199 ps for the S[3] pulse.
        #63;
        select_value = 4'b0000;
        // 20 ns exceeds every annotated path, including overlapping events.
        #20000;
        if ({high_sum, sum_bus[30:28]} !== 4'b0000) begin
            $fatal(1, "CARRY4 O = %b after all inputs settle; expected 0000",
                   {high_sum, sum_bus[30:28]});
        end
        $display("PASS: CARRY4 O settles to its zero-delay value");
        $finish;
    end
endmodule
