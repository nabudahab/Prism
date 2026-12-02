// Each reservation set receives reserve, clear and invalidate operations. Check
// boundaries, overlap and same-edge priority for each pair of range sizes.
// Run: make sim source/core_tiles/common/reservation_set/component.toml BENCH=reservation_set_tb

        localparam int RESERVATION_BYTES = SIZES[trial];
        localparam int INVALIDATE_BYTES = REGIONS[trial];
        localparam word_t SET_BYTES = word_t'(RESERVATION_BYTES);
        // The aligned region invalidate names spans the set and the lookup region.
        localparam word_t OVERLAP_BYTES = word_t'(INVALIDATE_BYTES > RESERVATION_BYTES
            ? INVALIDATE_BYTES : RESERVATION_BYTES);
        logic clk = 1'b0;
        logic n_rst = 1'b0;
        logic reserve = 1'b0;
        logic clear = 1'b0;
        logic invalidate = 1'b0;
        word_t invalidate_address = '0;
        word_t address = '0;
        logic match;

        // Stop this fixture after its checks while the other trials complete.
        always #5 begin
            if (!done[trial]) begin
                clk = ~clk;
            end
        end
        reservation_set #(.RESERVATION_BYTES(RESERVATION_BYTES), .INVALIDATE_BYTES(INVALIDATE_BYTES)) DUT(
            .clk(clk),
            .n_rst(n_rst),
            .reserve(reserve),
            .clear(clear),
            .invalidate(invalidate),
            .invalidate_address(invalidate_address),
            .address(address),
            .match(match)
        );

        task automatic expect_match(input word_t probe, input logic expected, input string step);
            address = probe;
            #1;
            assert (match === expected)
            else begin
                $fatal(1, "RESERVATION_BYTES=%0d INVALIDATE_BYTES=%0d %s: address %h match=%b, expected %b",
                    RESERVATION_BYTES, INVALIDATE_BYTES, step, probe, match, expected);
            end
        endtask

        // Drive the controls after a falling edge and apply them at the next rising edge.
        task automatic apply(input logic reserve_value, input logic clear_value, input word_t value);
            @(negedge clk);
            reserve = reserve_value;
            clear = clear_value;
            address = value;
            @(posedge clk);
            #1;
            reserve = 1'b0;
            clear = 1'b0;
        endtask

        // Present an invalidate for one rising edge, with an optional reserve.
        task automatic apply_invalidate(input word_t snooped, input logic reserve_value, input word_t value);
            @(negedge clk);
            invalidate = 1'b1;
            invalidate_address = snooped;
            reserve = reserve_value;
            address = value;
            @(posedge clk);
            #1;
            invalidate = 1'b0;
            reserve = 1'b0;
        endtask

        initial begin
            word_t base;
            word_t other;
            // The set containing 0x12345678, and a set that differs only in bit 31.
            base = 32'h12345678 & ~(SET_BYTES - 1);
            other = base ^ 32'h80000000;
            repeat (2) begin
                @(negedge clk);
            end
            n_rst = 1'b1;
            expect_match(base, 1'b0, "after reset");

            apply(1'b1, 1'b0, base + SET_BYTES - 1);
            expect_match(base, 1'b1, "first byte of the reserved set");
            expect_match(base + SET_BYTES - 1, 1'b1, "last byte of the reserved set");
            expect_match(base - 1, 1'b0, "byte below the reserved set");
            expect_match(base + SET_BYTES, 1'b0, "byte above the reserved set");
            expect_match(other, 1'b0, "set differing in bit 31");

            apply(1'b0, 1'b1, other);
            expect_match(base, 1'b0, "after clear");

            apply(1'b1, 1'b1, other);
            expect_match(other, 1'b1, "reserve and clear on one edge");
            expect_match(base, 1'b0, "reserve and clear on one edge, previous set");

            apply(1'b1, 1'b0, base);
            expect_match(base, 1'b1, "second reserve");
            expect_match(other, 1'b0, "set replaced by the second reserve");

            apply_invalidate(other, 1'b0, base);
            expect_match(base, 1'b1, "invalidate of another region");
            apply_invalidate((base & ~(OVERLAP_BYTES - 1)) + OVERLAP_BYTES, 1'b0, base);
            expect_match(base, 1'b1, "invalidate of the next region");
            apply_invalidate((base & ~(OVERLAP_BYTES - 1)) + OVERLAP_BYTES - 1, 1'b0, base);
            expect_match(base, 1'b0, "invalidate at the far end of the overlapping region");
            apply(1'b1, 1'b0, base);
            apply_invalidate(base & ~(OVERLAP_BYTES - 1), 1'b0, base);
            expect_match(base, 1'b0, "invalidate at the start of the overlapping region");
            apply_invalidate(base, 1'b1, base);
            expect_match(base, 1'b1, "reserve and matching invalidate on one edge");
            // invalidate compares its region with the reserved set, not with the
            // address the hart presents on that edge.
            apply_invalidate(base, 1'b0, other);
            expect_match(base, 1'b0, "invalidate of the reserved set while address names another set");
            apply(1'b1, 1'b0, base);
            apply_invalidate(other, 1'b0, other);
            expect_match(base, 1'b1, "invalidate of the presented set while another set is reserved");

            // Reset between clock edges clears without waiting for one.
            @(negedge clk);
            #2;
            n_rst = 1'b0;
            expect_match(base, 1'b0, "asynchronous reset");
            n_rst = 1'b1;
            $display("CASE reservation_set RESERVATION_BYTES=%0d INVALIDATE_BYTES=%0d", RESERVATION_BYTES,
                INVALIDATE_BYTES);
            done[trial] = 1'b1;
        end
