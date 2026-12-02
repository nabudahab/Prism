// The generated system holds every clock domain in reset for 32 host edges. Check that
// each SoC reports its halt output clear.
// Run: make sim configs/system.toml BENCH=prism_system_tb CASE=reset

        initial begin
            repeat (32) begin
                @(negedge clk);
            end
            for (int i = 0; i < COUNT; i++) begin
                if (halted[i] !== 0) begin
                    $fatal(1, "SoC %0d reports halted during reset", i);
                end
            end
            $display("PASS prism_system_tb CASE=reset");
            $finish;
        end
