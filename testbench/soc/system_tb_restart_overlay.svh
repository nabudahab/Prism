// A system with ENABLE_APP_RESTART=1 receives test-port ROM reads while the CPU
// stays in reset. Forcing rom_storageif models a same-edge (0-wait) ROM target,
// then releasing it exercises the installed registered ROM. Forcing
// DUT.restart_entry_fetched stands in for cpu.sv's report that a hart
// completed its fetch of the restart entry at offset +0x40. Checks that both
// targets return the restart jump at offset 0 while restart is active and
// preserve other offsets; that a test-port read of +0x40 leaves the overlay
// armed; that the overlay stays armed until every hart has reported its entry
// fetch, one hart at a time; that normal ROM data returns when restart is
// inactive or cleared; and that a source reset with the board reset high, as
// from a UART bridge LOAD, discards an overlay whose restart never ran.
// Run: make sim configs/base.toml BENCH=system_tb CASE=directed

            bit case_done = 0;
            assign done[5] = case_done;
            import riscv_pkg::*;
            import memory_bus_pkg::*;
            import memory_map_pkg::*;
            localparam logic [31:0] OVERLAY_RESTART_PC = BOOT_ROM_BASE + 32'h40;
            localparam logic [31:0] OVERLAY_RESTART_LUI =
                ((OVERLAY_RESTART_PC + 32'h800) & 32'hfffff000) | 32'h000002b7; // lui t0, %hi(RESTART_PC)
            localparam logic [31:0] OVERLAY_RESTART_JALR =
                {OVERLAY_RESTART_PC[11:0], 5'd5, 3'b000, 5'd0, 7'b1100111}; // jalr x0, %lo(RESTART_PC)(t0)
            localparam beat_t OVERLAY_JUMP_BEAT = {OVERLAY_RESTART_JALR, OVERLAY_RESTART_LUI};
            localparam beat_t FAST_ROM_BEAT_0 = 64'hdead_beef_cafe_babe;
            localparam beat_t FAST_ROM_BEAT_8 = 64'h1122_3344_5566_7788;
            localparam beat_t FAST_ROM_BEAT_40 = 64'h99aa_bbcc_ddee_ff00;
            localparam int HARTS = `PRISM_NUM_HARTS;

            logic clk = 0;
            logic n_rst = 0;
            logic board_n_rst = 0;
            logic restart_application = 1'b0;
            always #5 clk = !clk;

            memory_port_if test_port();
            mmio_if mmio();
            assign system_tb.directed.restart_overlay.mmio.ready = 1'b0;
            assign system_tb.directed.restart_overlay.mmio.error = 1'b1;
            assign system_tb.directed.restart_overlay.mmio.read_data = '0;

            system #(.MEM_INIT_FILE(""), .ENABLE_SERIAL(0), .ENABLE_APP_RESTART(1),
                .SEPARATE_BOARD_RESET(1)) DUT (
                `include "soc_default_connections.vh"
                .clk(clk), .n_rst(n_rst), .board_n_rst(board_n_rst), .test_port(test_port), .halted(),
                .dbg_addr('0), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(),
                .mmio(mmio), .RESTART_APPLICATION(restart_application)
            );

            // Drive a same-edge (0-wait) response on rom_storageif when enabled.
            bit fast_rom_mode = 1'b0;

            // A force can outlive the task that supplies its value.
            logic [HARTS-1:0] reported_harts;
            beat_t forced_rom_data;

            function automatic beat_t fast_rom_word(input word_t offset);
                case (offset)
                    32'h0000_0000: begin
                        return FAST_ROM_BEAT_0;
                    end

                    32'h0000_0008: begin
                        return FAST_ROM_BEAT_8;
                    end

                    32'h0000_0040: begin
                        return FAST_ROM_BEAT_40;
                    end

                    default: begin
                        return 64'h0000_0013_0000_0013; // nop; nop
                    end
                endcase
            endfunction

            task automatic reset_dut(input logic restart_mode);
                @(negedge clk);
                system_tb.directed.restart_overlay.test_port.valid = 1'b0;
                restart_application = restart_mode;
                n_rst = 1'b0;
                force system_tb.directed.restart_overlay.DUT.cpu_n_rst = 1'b0;
                repeat (4) begin
                    @(negedge clk);
                end
                n_rst = 1'b1;
                wait (system_tb.directed.restart_overlay.DUT.bus_n_rst &&
                    system_tb.directed.restart_overlay.DUT.rom_n_rst);
                repeat (6) begin
                    @(negedge clk);
                end
            endtask

            // Report the restart-entry fetch of the harts in mask for one clk cycle.
            task automatic report_entry_fetch(input logic [HARTS-1:0] mask);
                @(negedge clk);
                reported_harts = mask;
                force system_tb.directed.restart_overlay.DUT.restart_entry_fetched = reported_harts;
                @(negedge clk);
                // The CPU stays in reset, so it may never drive another value after release.
                force system_tb.directed.restart_overlay.DUT.restart_entry_fetched = '0;
                @(posedge clk);
                assert (system_tb.directed.restart_overlay.DUT.restart_entry_fetched === '0)
                    else begin
                        $fatal(1, "FAIL: restart entry fetch persisted beyond one cycle for mask %h", mask);
                    end
            endtask

            // Report each hart's entry fetch in turn; the overlay clears only
            // with the last report.
            task automatic report_every_hart(input string label);
                for (int hart = 0; hart < HARTS; hart++) begin
                    assert (system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                        else begin
                            $fatal(1, "FAIL (%s): overlay cleared before hart %0d fetched +0x40", label, hart);
                        end
                    report_entry_fetch(HARTS'(1) << hart);
                end
                assert (!system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (%s): overlay did not clear after every hart fetched +0x40", label);
                    end
            endtask

            task automatic read_rom_beat(
                input word_t offset,
                input beat_t expected_data,
                input int expected_edges,
                input string label
            );
                bit completed;
                int edges;
                beat_t observed;
                @(negedge clk);
                system_tb.directed.restart_overlay.test_port.address = BOOT_ROM_BASE + offset;
                system_tb.directed.restart_overlay.test_port.byte_enable = 8'hff;
                system_tb.directed.restart_overlay.test_port.operation = MEMORY_FETCH;
                system_tb.directed.restart_overlay.test_port.write_data = '0;
                system_tb.directed.restart_overlay.test_port.valid = 1'b1;
                if (fast_rom_mode) begin
                    forced_rom_data = fast_rom_word(offset);
                    force system_tb.directed.restart_overlay.DUT.rom_storageif.complete = 1'b1;
                    force system_tb.directed.restart_overlay.DUT.rom_storageif.error = 1'b0;
                    force system_tb.directed.restart_overlay.DUT.rom_storageif.read_data = forced_rom_data;
                end
                completed = 1'b0;
                edges = 0;
                observed = '0;
                for (int cycle = 0; cycle < 16; cycle++) begin
                    @(posedge clk);
                    edges++;
                    if (system_tb.directed.restart_overlay.test_port.complete) begin
                        assert (!system_tb.directed.restart_overlay.test_port.error)
                            else begin
                                $fatal(1, "FAIL (%s): unexpected ROM error at offset %08x", label, offset);
                            end
                        observed = system_tb.directed.restart_overlay.test_port.read_data;
                        completed = 1'b1;
                        break;
                    end
                end
                assert (completed)
                    else begin
                        $fatal(1, "FAIL (%s): ROM read timed out at offset %08x", label, offset);
                    end
                assert (edges == expected_edges)
                    else begin
                        $fatal(1, "FAIL (%s): completion latency %0d != %0d at offset %08x",
                            label, edges, expected_edges, offset);
                    end
                assert (observed === expected_data)
                    else begin
                        $fatal(1, "FAIL (%s): beat at offset %08x got %016x expected %016x",
                            label, offset, observed, expected_data);
                    end
                @(negedge clk);
                system_tb.directed.restart_overlay.test_port.valid = 1'b0;
                if (fast_rom_mode) begin
                    force system_tb.directed.restart_overlay.DUT.rom_storageif.complete = 1'b0;
                end
            endtask

            initial begin
                system_tb.directed.restart_overlay.test_port.valid = 1'b0;
                system_tb.directed.restart_overlay.test_port.address = '0;
                system_tb.directed.restart_overlay.test_port.write_data = '0;
                system_tb.directed.restart_overlay.test_port.byte_enable = 8'hff;
                system_tb.directed.restart_overlay.test_port.operation = MEMORY_FETCH;

                // Same-edge (0-wait) ROM target with restart active.
                fast_rom_mode = 1'b1;
                force system_tb.directed.restart_overlay.DUT.rom_storageif.complete = 1'b0;
                force system_tb.directed.restart_overlay.DUT.rom_storageif.error = 1'b0;
                force system_tb.directed.restart_overlay.DUT.rom_storageif.read_data = FAST_ROM_BEAT_0;

                repeat (4) begin
                    @(negedge clk);
                end
                board_n_rst = 1'b1;
                reset_dut(1'b1);
                assert (system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (same-edge restart): restart_redirect_active did not latch");
                    end

                read_rom_beat(32'h0000_0000, OVERLAY_JUMP_BEAT, 1, "same-edge restart beat 0");
                read_rom_beat(32'h0000_0008, FAST_ROM_BEAT_8, 1, "same-edge restart beat +0x08");
                assert (system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (same-edge restart): overlay cleared before +0x40");
                    end
                read_rom_beat(32'h0000_0000, OVERLAY_JUMP_BEAT, 1, "same-edge restart repeat beat 0");
                read_rom_beat(32'h0000_0040, FAST_ROM_BEAT_40, 1, "same-edge restart entry +0x40");
                report_every_hart("same-edge restart");
                read_rom_beat(32'h0000_0000, FAST_ROM_BEAT_0, 1, "same-edge post-clear beat 0");

                // Same-edge ROM target without restart active.
                reset_dut(1'b0);
                assert (!system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (same-edge normal): restart_redirect_active set without restart");
                    end
                read_rom_beat(32'h0000_0000, FAST_ROM_BEAT_0, 1, "same-edge normal beat 0");

                // A LOAD reset arrives before any hart fetches the restart entry.
                reset_dut(1'b1);
                assert (system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (interrupted restart): restart_redirect_active did not latch");
                    end
                reset_dut(1'b0);
                assert (!system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (interrupted restart): overlay survived a reset without restart");
                    end
                read_rom_beat(32'h0000_0000, FAST_ROM_BEAT_0, 1, "interrupted restart beat 0");

                // Installed registered (multi-cycle) ROM target with restart active.
                fast_rom_mode = 1'b0;
                release system_tb.directed.restart_overlay.DUT.rom_storageif.complete;
                release system_tb.directed.restart_overlay.DUT.rom_storageif.error;
                release system_tb.directed.restart_overlay.DUT.rom_storageif.read_data;

                reset_dut(1'b1);
                assert (system_tb.directed.restart_overlay.DUT.restart_redirect_active)
                    else begin
                        $fatal(1, "FAIL (registered restart): restart_redirect_active did not latch");
                    end
                read_rom_beat(32'h0000_0000, OVERLAY_JUMP_BEAT, 3, "registered restart beat 0");
                read_rom_beat(32'h0000_0040, 64'h0000_0013_0000_0013, 3, "registered restart entry +0x40");
                report_every_hart("registered restart");
                read_rom_beat(32'h0000_0000, 64'h0000_0013_0000_006f, 3, "registered post-clear beat 0");

                release system_tb.directed.restart_overlay.DUT.restart_entry_fetched;
                release system_tb.directed.restart_overlay.DUT.cpu_n_rst;
                $display("PASS: ROM restart overlay on same-edge and registered ROM targets");
                case_done = 1'b1;
            end

            initial begin
                #100000;
                if (!case_done) begin
                    $fatal(1, "ROM restart overlay test timeout");
                end
            end
