// A DMA and watchdog bank drives a stalled master target. Check reset before and after
// acceptance and successful DMA recovery on direct and crossed clocks. A nonzero
// DMA_HALF_PS runs the DMA alone on its own clock, which needs ASYNC_MASTERS=1.
// Run: make sim verification/configs/base_peripherals.toml BENCH=soc_peripherals_tb CASE=dma_reset_crossed
module soc_peripherals_dma_trial #(
    parameter bit ASYNC_MASTERS = 1,
    parameter int DMA_HALF_PS = 0
);
    if (1) begin : dma_reset
        localparam int DEVICES = `PRISM_PERIPHERAL_PORTS;
        localparam int EXEMPT_WORDS = `PRISM_EXEMPT_WORDS;
        logic clk = 0;
        logic target_clk = 0;
        logic board_n_rst = 0;
        wire memory_clk = ASYNC_MASTERS ? target_clk : clk;
        logic fabric_n_rst;
        logic transport_n_rst;
        logic reset_active;
        logic reset_acknowledge;
        logic reset_request;
        logic cpu_hold;
        logic [EXEMPT_WORDS-1:0][31:0] exempt;
        logic [EXEMPT_WORDS-1:0][31:0] exempt_snapshot;
        logic [DEVICES+1:0] observed;
        logic [DEVICES+1:0] released;
        logic target_ready = 0;
        int reads = 0;
        int writes = 0;
        int command_writes = 0;
        logic [31:0] value;
        wire dma_irq;
        mmio_if bus();
        mmio_if external_bus();
        localparam int MASTER_PORTS = `PRISM_NUM_MASTERS > 0 ? `PRISM_NUM_MASTERS : 1;
        mmio_if masters[MASTER_PORTS]();
        mmio_if target();

        always #5 begin
            clk = !clk;
        end
        always #7 begin
            target_clk = !target_clk;
        end
`include "system_tb_dma_clock.svh"
        assign bus.clk = clk;
        assign bus.n_rst = transport_n_rst;
        assign external_bus.ready = 1'b1;
        assign external_bus.error = 1'b1;
        assign external_bus.read_data = '0;
        assign target.ready = target_ready;
        assign target.error = 1'b0;
        assign target.read_data = 64'h0123456789abcdef;
        for (genvar master = 0; master < MASTER_PORTS; master++) begin : idle_targets
            if (master != `BENCH_DMA_MASTER_INDEX) begin : unused_target
                assign masters[master].ready = 1'b0;
                assign masters[master].error = 1'b0;
                assign masters[master].read_data = '0;
            end
        end

        soc_peripherals #(.ASYNC_DEVICES(ASYNC_DEVICES)) dut (
            .private_clk({DEVICES{dma_clk}}), .private_n_rst({DEVICES{board_n_rst}}),
            .bus(bus), .external_bus(external_bus), .masters(masters),
            .board_n_rst(board_n_rst), .source_n_rst(board_n_rst),
            .reset_active(reset_active), .reset_acknowledge(reset_acknowledge),
            .exempt_snapshot(exempt_snapshot), .watchdog_exempt(exempt),
            .reset_observed(observed[DEVICES-1:0]),
            .reset_released(released[DEVICES-1:0]), .soc_reset_request(reset_request),
`include "soc_bench_connections.vh"
            .machine_software_irq(), .machine_timer_irq(), .machine_external_irq(dma_irq)
        );

        soc_reset_controller #(.BLOCKS(DEVICES + 2), .EXEMPT_WORDS(EXEMPT_WORDS)) sequencer (
            .clk(clk), .board_n_rst(board_n_rst), .request(reset_request),
            .exempt(exempt), .observed(observed), .released(released),
            .cpu_observed(1'b1), .cpu_released(1'b1), .exempt_snapshot(exempt_snapshot),
            .reset_active(reset_active), .cpu_hold(cpu_hold), .acknowledge(reset_acknowledge)
        );
        soc_reset_leaf fabric_reset (
            .clk(memory_clk), .source_n_rst(board_n_rst), .board_n_rst(board_n_rst),
            .hold_reset(reset_active), .n_rst(fabric_n_rst),
            .observed(observed[DEVICES]), .released(released[DEVICES])
        );
        soc_reset_leaf transport_reset (
            .clk(clk), .source_n_rst(board_n_rst), .board_n_rst(board_n_rst),
            .hold_reset(reset_active), .n_rst(transport_n_rst),
            .observed(observed[DEVICES+1]), .released(released[DEVICES+1])
        );

        if (ASYNC_MASTERS) begin : crossing
            mmio_cdc bridge (.cpu(masters[`BENCH_DMA_MASTER_INDEX]), .peripheral_clk(memory_clk),
                .peripheral_n_rst(fabric_n_rst), .peripheral(target));
        end
        else begin : same_clock
            assign target.clk = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].clk;
            assign target.n_rst = fabric_n_rst;
            assign target.valid = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].valid;
            assign target.write = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].write;
            assign target.address = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].address;
            assign target.write_data = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].write_data;
            assign target.byte_enable = soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].byte_enable;
            assign soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].ready = soc_peripherals_dma_trial.dma_reset.target.ready;
            assign soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].error = soc_peripherals_dma_trial.dma_reset.target.error;
            assign soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].read_data = soc_peripherals_dma_trial.dma_reset.target.read_data;
        end

        always @(posedge memory_clk) begin
            if (fabric_n_rst && soc_peripherals_dma_trial.dma_reset.target.valid && target_ready) begin
                if (soc_peripherals_dma_trial.dma_reset.target.write) begin
                    assert (soc_peripherals_dma_trial.dma_reset.target.write_data[31:0] == 32'h89abcdef &&
                        soc_peripherals_dma_trial.dma_reset.target.byte_enable == 8'h0f)
                    else begin
                        $fatal(1, "DMA reset recovery payload");
                    end
                    writes++;
                end
                else begin
                    reads++;
                end
            end
        end
        always @(negedge clk) begin
            if (board_n_rst && dma_irq) begin
                assert (writes == command_writes + 1)
                else begin
                    $fatal(1, "DMA reports success without a destination operation");
                end
            end
        end

        task automatic access(input bit writing, input logic [31:0] address,
            input logic [31:0] data, output logic [31:0] result);
            @(negedge clk);
            soc_peripherals_dma_trial.dma_reset.bus.valid = 1;
            soc_peripherals_dma_trial.dma_reset.bus.write = writing;
            soc_peripherals_dma_trial.dma_reset.bus.address = address & 32'hfffffff8;
            soc_peripherals_dma_trial.dma_reset.bus.byte_enable = address[2] ? 8'hf0 : 8'h0f;
            soc_peripherals_dma_trial.dma_reset.bus.write_data = address[2] ? {data, 32'b0} : {32'b0, data};
            do begin
                @(posedge clk);
            end while (!soc_peripherals_dma_trial.dma_reset.bus.ready);
            assert (!soc_peripherals_dma_trial.dma_reset.bus.error)
            else begin
                $fatal(1, "DMA reset register access %h", address);
            end
            result = address[2] ? soc_peripherals_dma_trial.dma_reset.bus.read_data[63:32] : soc_peripherals_dma_trial.dma_reset.bus.read_data[31:0];
            @(negedge clk);
            soc_peripherals_dma_trial.dma_reset.bus.valid = 0;
        endtask

        task automatic write32(input logic [31:0] address, input logic [31:0] data);
            logic [31:0] ignored;
            access(1, address, data, ignored);
        endtask

        task automatic start_dma;
            write32(`BENCH_IRQ_BASE + 4, `BENCH_IRQ_DMA_MASK);
            write32(`BENCH_DMA_BASE + 64, 1); // IRQ_ENABLE.CHANNEL0.
            write32(`BENCH_DMA_BASE, memory_map_pkg::RAM_BASE + 32'h1000);
            write32(`BENCH_DMA_BASE + 4, memory_map_pkg::RAM_BASE + 32'h2000);
            write32(`BENCH_DMA_BASE + 8, 1);
            command_writes = writes;
            write32(`BENCH_DMA_BASE + 12, 5); // ENABLE and SIZE=2: one four-byte unit.
        endtask

        initial begin
            soc_peripherals_dma_trial.dma_reset.bus.valid = 0;
            soc_peripherals_dma_trial.dma_reset.bus.write = 0;
            soc_peripherals_dma_trial.dma_reset.bus.address = 0;
            soc_peripherals_dma_trial.dma_reset.bus.byte_enable = 0;
            soc_peripherals_dma_trial.dma_reset.bus.write_data = 0;
            repeat (4) begin
                @(negedge clk);
            end
            board_n_rst = 1;
            wait (!cpu_hold && transport_n_rst && fabric_n_rst && soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].n_rst);
            repeat (4) begin
                @(negedge clk);
            end
            for (int phase = 0; phase < 4; phase++) begin
                int reads_before;
                int writes_before;
                reads_before = reads;
                writes_before = writes;
                target_ready = 0;
                write32(`BENCH_WATCHDOG_BASE + 36, 32'hffffffff);
                write32(`BENCH_WATCHDOG_BASE + 4, 10000); // Keep expiry beyond register setup.
                write32(`BENCH_WATCHDOG_BASE, 3); // ENABLE and RESET_ENABLE.
                start_dma();
                wait (soc_peripherals_dma_trial.dma_reset.target.valid);
                assert (!soc_peripherals_dma_trial.dma_reset.target.write)
                else begin
                    $fatal(1, "DMA does not begin with a read");
                end
                // Phases 0/1 reset a read; 2/3 reset a write after its source read.
                if (phase >= 2) begin
                    @(negedge memory_clk);
                    target_ready = 1;
                    @(posedge memory_clk);
                    #1;
                    target_ready = 0;
                    wait (soc_peripherals_dma_trial.dma_reset.target.valid && soc_peripherals_dma_trial.dma_reset.target.write);
                end
                // The sequencer asserts reset two peripheral edges after request.
                // Accept on the next target edge so a crossed reply is in flight
                // when reset arrives; same-clock trials consume it before reset.
                if (phase[0]) begin
                    wait (reset_request);
                    target_ready = 1;
                    @(posedge memory_clk);
                    #1;
                    target_ready = 0;
                    assert (!reset_active)
                    else begin
                        $fatal(1, "Target acceptance misses the pre-reset interval");
                    end
                end
                wait (reset_active);
                #1;
                assert (!soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].n_rst && !fabric_n_rst)
                else begin
                    $fatal(1, "DMA and fabric reset assertion disagree");
                end
                wait (!reset_active && !cpu_hold && transport_n_rst && fabric_n_rst && soc_peripherals_dma_trial.dma_reset.masters[`BENCH_DMA_MASTER_INDEX].n_rst);
                repeat (12) begin
                    @(negedge clk);
                end
                access(0, `BENCH_DMA_BASE + 16, 0, value);
                assert (value == 0 && !soc_peripherals_dma_trial.dma_reset.target.valid)
                else begin
                    $fatal(1, "Interrupted DMA survives reset or reports completion");
                end
                assert (reads == reads_before + (phase == 0 ? 0 : 1) &&
                    writes == writes_before + (phase == 3 ? 1 : 0))
                else begin
                    $fatal(1, "Reset replays or loses an accepted operation phase=%0d", phase);
                end
                target_ready = 1;
                start_dma();
                do begin
                    access(0, `BENCH_DMA_BASE + 16, 0, value);
                end while (value[0]);
                assert (value == 2) // STATUS.DONE without BUSY or error flags.
                else begin
                    $fatal(1, "DMA recovery status=%h", value);
                end
                assert (reads == reads_before + (phase == 0 ? 1 : 2) &&
                    writes == writes_before + (phase == 3 ? 2 : 1))
                else begin
                    $fatal(1, "DMA cannot recover after reset phase=%0d", phase);
                end
                write32(`BENCH_DMA_BASE + 16, 2); // STATUS.DONE W1C.
                $display("PASS DMA watchdog reset ASYNC_MASTERS=%0d phase=%0d", ASYNC_MASTERS, phase);
            end
            $display("PASS soc_peripherals_tb DMA reset");
            $finish;
        end
        initial begin
            #1000000;
            $fatal(1, "DMA watchdog reset timeout");
        end
    end
endmodule
