// Private SoCs run their ROM programs with a shared GPIO input. Check independent
// outputs, RAM signatures and reset.
// Run: make sim verification/configs/system_composition.toml BENCH=prism_system_tb CASE=composition

        // The ROM fixture uses seeds 0x11/0x22/0x33, addends 3/7/13 and enables
        // 0x81/0x42/0x24 for the one/three-SoC trials; each index has private state.
        function automatic int seed(input int index);
            return ((index + 1) * 17) & 255;
        endfunction

        function automatic int delta(input int index);
            return index * index + 3 * index + 3;
        endfunction

        function automatic int mask(input int index);
            return (128 >> (index % 8)) | (1 << (index % 8));
        endfunction

        task automatic read_check(input int word_index, input int sample,
            input bit initial_image);
            int expected_value;
            debug_address = word_index;
            repeat (20) begin
                @(negedge clk);
            end
            for (int i = 0; i < COUNT; i++) begin
                expected_value = 0;
                if (word_index == 0) begin
                    expected_value = seed(i);
                end
                else if (!initial_image) begin
                    case (word_index)
                        1: begin
                            expected_value = (seed(i) ^ sample) + delta(i);
                        end

                        2: begin
                            expected_value = sample;
                        end

                        3: begin
                            expected_value = delta(i);
                        end

                        4: begin
                            expected_value = mask(i);
                        end

                        default: begin
                            $fatal(1, "Unknown composition word %0d", word_index);
                        end
                    endcase
                end
                if (debug_data[i] !== 32'(expected_value)) begin
                    $fatal(1, "SoC %0d RAM[%0d]=%h expected %h", i, word_index,
                        debug_data[i], expected_value);
                end
            end
        endtask

        task automatic await_results(input int sample);
            bit complete;
            complete = 0;
            for (int cycle = 0; cycle < 20000; cycle++) begin
                @(negedge clk);
                complete = 1;
                for (int i = 0; i < COUNT; i++) begin
                    if (outputs[i] !== 8'((seed(i) ^ sample) + delta(i)) ||
                        enables[i] !== 8'(mask(i))) begin
                        complete = 0;
                    end
                end
                if (complete) begin
                    break;
                end
            end
            if (!complete) begin
                $fatal(1, "GPIO timeout for %0d SoCs, input=%h", COUNT, sample);
            end
            // The final RAM marker follows the GPIO stores in the fixture program.
            repeat (1000) begin
                @(negedge clk);
            end
            for (int word_index = 0; word_index < 5; word_index++) begin
                read_check(word_index, sample, 0);
            end
            for (int i = 0; i < COUNT; i++) begin
                if (halted[i]) begin
                    $fatal(1, "Unexpected halt in SoC %0d", i);
                end
            end
        endtask

        initial begin
            repeat (32) begin
                @(negedge clk);
            end
            for (int i = 0; i < COUNT; i++) begin
                if (outputs[i] !== 0 || enables[i] !== 0) begin
                    $fatal(1, "GPIO side effect during reset in SoC %0d", i);
                end
            end
            for (int word_index = 0; word_index < 5; word_index++) begin
                read_check(word_index, 0, 1);
            end
            @(negedge clk);
            n_rst = 1;
            await_results(32'h50);
            shared_input = 8'ha5;
            await_results(32'ha5);
            @(negedge clk);
            n_rst = 0;
            shared_input = 8'h3c;
            repeat (100) begin
                @(negedge clk);
            end
            for (int i = 0; i < COUNT; i++) begin
                if (outputs[i] !== 0 || enables[i] !== 0) begin
                    $fatal(1, "GPIO reset failure in SoC %0d", i);
                end
            end
            for (int word_index = 0; word_index < 5; word_index++) begin
                read_check(word_index, 32'ha5, 0);
            end
            @(negedge clk);
            n_rst = 1;
            await_results(32'h3c);
            $display("PASS prism_system_tb CASE=composition COUNT=%0d", COUNT);
            $finish;
        end

        initial begin
            #2000000; // 2 ms of simulated time
            $fatal(1, "System composition timeout");
        end
