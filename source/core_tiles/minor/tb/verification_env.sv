`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "tile_selection.vh"
`include "memory_map_pkg.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "branch_predictor_reference.sv"

// Minor program harness. USE_TILE = 1 runs the manifest-selected core_tile on
// independent delayed instruction and data beat agents over the installed RAM;
// USE_TILE = 0 runs the datapath alone on icache_if and dcache_if models that
// answer every lookup and access +LATENCY cycles after it starts, as caches
// that always miss, with clean, invalidate and halt answered after the same
// delay. Interrupt inputs stay low.
// Checks that every lane's records continue one retirement order (lane 0 oldest),
// writes them to +TRACE, and dumps RAM to +DUMP after the terminal record, halted and
// flushed. Required plusargs: +IMAGE, +TRACE; optional +DUMP, +LATENCY (default 2)
// and +MAX_CYCLES (default 50000).
// +COMMIT_TRACE=<path> writes one line per retired instruction in commit order,
// "CYCLE PC WORD" (decimal cycle from reset release, 0x + 8 hex digits, 8 or 4
// hex digits), the format of the gem5 harness's commit traces. With
// +ROI_BEGIN=<hex pc> and +ROI_END=<hex pc> it holds only the window (C0, C1]:
// C0 is the cycle in which ROI_BEGIN first retires, its lines prefixed "#C0 ",
// and C1 the cycle in which ROI_END next retires.
// branch_predictor_reference runs beside the core's predictor and the run ends
// with a PREDICTOR line: allocated lookups and those whose taken flag or target
// differ from gem5's, split by the predictor status high in the lookup cycle.
// Run via core_tile_tb: make sim configs/minor.toml BENCH=core_tile_tb CASE=assembly_lat7/test_alu_fwd
// Run via datapath_tb: make sim source/core_tiles/minor/core.toml BENCH=datapath_tb CASE=assembly_lat7/test_alu_fwd
module verification_env #(
    parameter bit USE_TILE = 1
);
    import datapath_report_pkg::*;
    import memory_map_pkg::RAM_BASE;

    localparam int WORDS = `PRISM_RAM_BYTES / 4;

    logic clk = 0;
    logic n_rst = 0;
    logic [31:0] memory [0:WORDS-1];
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) observed();
    logic halted;
    logic flushed;
    int latency = 2;
    int max_cycles = 50000;
    int cycles = 0;
    string image_path;
    string trace_path;
    string dump_path;
    int trace_file;
    logic [63:0] expected_order = 0;
    bit saw_terminal = 0;
    string commit_path;
    int commit_file = 0;
    logic [31:0] roi_begin;
    logic [31:0] roi_end;
    bit roi_window = 1'b0; // ROI_BEGIN and ROI_END were supplied
    int roi_state = 0; // 0 before C0, 1 inside the window, 2 after C1
    int roi_c0 = 0;
    int roi_c1 = 0;
    int roi_instructions = 0;

    always #5 clk = !clk;

    function automatic int unsigned word_index(input logic [31:0] address);
        return (address - RAM_BASE) >> 2;
    endfunction

    if (USE_TILE) begin : hart
        cache_fabric_if bus();
        coherent_bus_if coherent();
        int i_age = 0; // edges spent on the held instruction beat
        int d_age = 0; // edges spent on the held data operation/address
        logic [31:0] i_address = 0;
        logic [31:0] d_address = 0;
        logic [1:0] d_operation = 0;

        assign coherent.shared = 1'b0;
        assign coherent.upgrade_wait = 1'b0;
        assign coherent.lock_wait = 1'b0;
        assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent.snoop_address = '0;

        wire i_ready = bus.instruction_read && bus.instruction_address == i_address && i_age >= latency;
        wire d_ready = (bus.data_read || bus.data_write) && bus.data_address == d_address &&
            {bus.data_write, bus.data_read} == d_operation && d_age >= latency;

        core_tile #(.RESET_PC(RAM_BASE)) core (
            .clk(clk),
            .n_rst(n_rst),
            .cache_bus(bus),
            .coherent(coherent),
            .report(observed),
            .halted(halted),
            .flushed(flushed),
            .soft_irq(1'b0),
            .timer_irq(1'b0),
            .external_irq(1'b0)
        );

        assign bus.instruction_wait = !i_ready;
        assign bus.instruction_error = 1'b0;
        assign bus.instruction_data = {memory[word_index(bus.instruction_address) + 1],
            memory[word_index(bus.instruction_address)]};
        assign bus.data_wait = !d_ready;
        assign bus.data_error = 1'b0;
        assign bus.data_read_data = {memory[word_index(bus.data_address) + 1], memory[word_index(bus.data_address)]};

        // Each completed beat resets its age, so an identical following transaction
        // incurs its own delay and its side effect exactly once.
        always @(posedge clk) begin
            if (n_rst) begin
                if (i_ready && word_index(bus.instruction_address) >= WORDS) begin
                    $fatal(1, "Tile fetch outside RAM at %08x", bus.instruction_address);
                end

                if (d_ready && word_index(bus.data_address) >= WORDS) begin
                    $fatal(1, "Tile data access outside RAM at %08x", bus.data_address);
                end

                if (!bus.instruction_read || i_ready) begin
                    i_age <= 0;
                end
                else if (bus.instruction_address != i_address) begin
                    i_address <= bus.instruction_address;
                    i_age <= 1;
                end
                else begin
                    i_age <= i_age + 1;
                end

                if (!(bus.data_read || bus.data_write) || d_ready) begin
                    d_age <= 0;
                end
                else if (bus.data_address != d_address || {bus.data_write, bus.data_read} != d_operation) begin
                    d_address <= bus.data_address;
                    d_operation <= {bus.data_write, bus.data_read};
                    d_age <= 1;
                end
                else begin
                    d_age <= d_age + 1;
                end

                // Beat lane l writes byte l%4 of word (address+l)/4.
                if (bus.data_write && d_ready) begin
                    for (int lane = 0; lane < 8; lane++) begin
                        if (bus.data_mask[lane]) begin
                            memory[word_index(bus.data_address) + (lane / 4)][8*(lane % 4) +: 8] <=
                                bus.data_write_data[8*lane +: 8];
                        end
                    end
                end
            end
        end
    end
    else begin : hart
        icache_if fetch();
        dcache_if data();
        int fetch_age = 0; // edges the lookup has waited at fetch_address
        logic [31:0] fetch_address = 0;
        int data_age = 0; // edges the enabled access has waited
        int clean_age = 0;
        int invalidate_age = 0;
        int halt_age = 0;
        logic data_flushed = 1'b0;
        logic [31:0] data_word;
        logic [31:0] data_shifted; // the addressed bytes at bit 0
        logic [3:0] data_mask; // bytes of the addressed word
        logic [31:0] data_value; // store data positioned in the word

        // The block name keeps the datapath at hart.core.core, its path in a tile.
        if (1) begin : core
            datapath #(.RESET_PC(RAM_BASE)) core (
                .clk(clk),
                .n_rst(n_rst),
                .icache(fetch),
                .dcache(data),
                .report(observed),
                .soft_irq(1'b0),
                .timer_irq(1'b0),
                .external_irq(1'b0)
            );
        end

        wire fetch_ready = fetch.read_enable && !fetch.invalidate && fetch.address == fetch_address &&
            fetch_age >= latency;
        wire data_active = data.read_enable || data.write_enable;
        wire data_ready = data_active && data_age >= latency;

        assign fetch.hit = fetch_ready;
        assign fetch.access_fault = 1'b0;
        assign fetch.read_beat = {memory[word_index(fetch.address & ~32'h7) + 1], memory[word_index(fetch.address & ~32'h7)]};
        assign fetch.read_data = memory[word_index(fetch.address)];
        assign fetch.invalidate_done = fetch.invalidate && invalidate_age >= latency;

        assign data_word = memory[word_index(data.address)];
        assign data_shifted = data_word >> (8 * data.address[1:0]);
        always_comb begin
            case (data.size)
                core_memory_pkg::ACCESS_BYTE: begin
                    data_mask = 4'b0001 << data.address[1:0];
                end

                core_memory_pkg::ACCESS_HALF: begin
                    data_mask = 4'b0011 << data.address[1:0];
                end

                default: begin
                    data_mask = 4'b1111;
                end
            endcase
        end

        assign data_value = data.write_data << (8 * data.address[1:0]);
        assign data.hit = data_ready;
        assign data.access_fault = 1'b0;
        assign data.read_data = data.size == core_memory_pkg::ACCESS_BYTE ? {24'h0, data_shifted[7:0]} :
            data.size == core_memory_pkg::ACCESS_HALF ? {16'h0, data_shifted[15:0]} : data_word;
        assign data.clean_done = data.clean && clean_age >= latency;
        assign data.flushed = data_flushed;
        assign data.lock_wait = 1'b0;
        assign data.snooped = 1'b0;
        assign data.snooped_address = '0;
        assign data.writeback_failed = 1'b0;
        assign data.writeback_failed_line = '0;

        // Blocking responses: no miss is deferred and no paired access is answered.
        assign fetch.deferred = 1'b0;
        assign fetch.completion = 1'b0;
        assign fetch.completion_fault = 1'b0;
        assign fetch.completion_beat = '0;
        assign data.deferred = 1'b0;
        assign data.completion = 1'b0;
        assign data.completion_id = '0;
        assign data.completion_fault = 1'b0;
        assign data.completion_data = '0;
        assign data.next_hit = 1'b0;
        assign data.next_deferred = 1'b0;
        assign data.next_read_data = '0;

        assign halted = data.halt;
        assign flushed = data_flushed && !fetch.read_enable;

        always @(posedge clk) begin
            if (n_rst) begin
                if (fetch_ready && word_index(fetch.address) >= WORDS) begin
                    $fatal(1, "Datapath fetch outside RAM at %08x", fetch.address);
                end

                if (data_ready && word_index(data.address) >= WORDS) begin
                    $fatal(1, "Datapath data access outside RAM at %08x", data.address);
                end

                if (!fetch.read_enable || fetch_ready) begin
                    fetch_age <= 0;
                end
                else if (fetch.address != fetch_address) begin
                    fetch_address <= fetch.address;
                    fetch_age <= 1;
                end
                else begin
                    fetch_age <= fetch_age + 1;
                end

                data_age <= data_active && !data_ready ? data_age + 1 : 0;
                if (data_ready && data.write_enable) begin
                    for (int lane = 0; lane < 4; lane++) begin
                        if (data_mask[lane]) begin
                            memory[word_index(data.address)][8*lane +: 8] <= data_value[8*lane +: 8];
                        end
                    end
                end

                clean_age <= data.clean ? clean_age + 1 : 0;
                invalidate_age <= fetch.invalidate ? invalidate_age + 1 : 0;
                halt_age <= data.halt ? halt_age + 1 : 0;
                if (data.halt && halt_age >= latency) begin
                    data_flushed <= 1'b1;
                end
            end
        end
    end
    // One commit-trace line per retired instruction, inside the ROI window
    // when one was supplied.
    task automatic commit_line(input retirement_t entry);
        string prefix;
        string word;
        prefix = "";
        if (roi_window) begin
            if (roi_state == 0 && entry.pc == roi_begin) begin
                roi_state = 1;
                roi_c0 = cycles;
            end
            else if (roi_state == 1 && roi_c1 == 0 && entry.pc == roi_end) begin
                roi_c1 = cycles;
            end

            if (roi_state != 1) begin
                return;
            end

            if (cycles == roi_c0) begin
                prefix = "#C0 ";
            end
            else begin
                roi_instructions++;
            end
        end

        if (commit_file == 0) begin
            return;
        end

        word = entry.instruction[1:0] == 2'b11 ? $sformatf("%08x", entry.instruction) :
            $sformatf("%04x", entry.instruction[15:0]);
        $fdisplay(commit_file, "%s%0d 0x%08x %s", prefix, cycles, entry.pc, word);
    endtask

    // gem5's predictor beside the tile's, fed from the predictor's own ports.
    localparam int PREDICTOR_LANES = core_uarch_pkg::DECODE_WIDTH;
    logic [PREDICTOR_LANES-1:0] expected_valid;
    riscv_pkg::word_t [PREDICTOR_LANES-1:0] expected_pc;
    logic [PREDICTOR_LANES-1:0] expected_taken;
    riscv_pkg::word_t [PREDICTOR_LANES-1:0] expected_target;
    int unsigned unmatched_outcomes;

    branch_predictor_reference model (
        .clk(clk),
        .n_rst(n_rst),
        .lookup_valid(hart.core.core.front.fetch2_stage.predictor.lookup_valid),
        .lookup_pc(hart.core.core.front.fetch2_stage.predictor.lookup_pc),
        .lookup_compressed(hart.core.core.front.fetch2_stage.predictor.lookup_compressed),
        .lookup_flags(hart.core.core.front.fetch2_stage.predictor.lookup_flags),
        .predict_id(hart.core.core.front.fetch2_stage.predictor.predict_id),
        .allocate(hart.core.core.front.fetch2_stage.predictor.allocate),
        .outcome(hart.core.core.front.fetch2_stage.predictor.outcome),
        .expected_valid(expected_valid),
        .expected_pc(expected_pc),
        .expected_taken(expected_taken),
        .expected_target(expected_target),
        .unmatched_outcomes(unmatched_outcomes)
    );

    // Lookup classes: 0 none of the status signals, 1 commit_backlog,
    // 2 undo_backlog, 3 history_inexact (a higher class takes precedence).
    logic [PREDICTOR_LANES-1:0] seen_valid;
    riscv_pkg::word_t [PREDICTOR_LANES-1:0] seen_pc;
    logic [PREDICTOR_LANES-1:0] seen_taken;
    riscv_pkg::word_t [PREDICTOR_LANES-1:0] seen_target;
    int seen_class;
    int lookups [4];
    int differences [4];
    int pc_mismatches = 0;

    always @(posedge clk) begin
        seen_valid <= n_rst ? hart.core.core.front.fetch2_stage.predictor.lookup_valid &
            hart.core.core.front.fetch2_stage.predictor.allocate : '0;
        seen_pc <= hart.core.core.front.fetch2_stage.predictor.lookup_pc;
        seen_taken <= hart.core.core.front.fetch2_stage.predictor.predict_taken;
        seen_target <= hart.core.core.front.fetch2_stage.predictor.predict_target;
        if (hart.core.core.front.fetch2_stage.predictor.history_inexact) begin
            seen_class <= 3;
        end
        else if (hart.core.core.front.fetch2_stage.predictor.undo_backlog) begin
            seen_class <= 2;
        end
        else if (hart.core.core.front.fetch2_stage.predictor.commit_backlog) begin
            seen_class <= 1;
        end
        else begin
            seen_class <= 0;
        end
    end

    always @(negedge clk) begin
        if (n_rst) begin
            for (int lane = 0; lane < PREDICTOR_LANES; lane++) begin
                if (seen_valid[lane]) begin
                    lookups[seen_class]++;
                    if (!expected_valid[lane] || seen_pc[lane] != expected_pc[lane]) begin
                        pc_mismatches++;
                    end
                    else if (seen_taken[lane] != expected_taken[lane] ||
                            (expected_taken[lane] && seen_target[lane] != expected_target[lane])) begin
                        differences[seen_class]++;
                    end
                end
            end
        end
    end

    task automatic predictor_report();
        $display("PREDICTOR lookups %0d differ %0d; none %0d/%0d commit_backlog %0d/%0d undo_backlog %0d/%0d history_inexact %0d/%0d; unmatched_outcomes %0d lane_mismatches %0d",
            lookups[0] + lookups[1] + lookups[2] + lookups[3],
            differences[0] + differences[1] + differences[2] + differences[3], differences[0], lookups[0],
            differences[1], lookups[1], differences[2], lookups[2], differences[3], lookups[3], unmatched_outcomes,
            pc_mismatches);
    endtask

    initial begin
        if (!$value$plusargs("IMAGE=%s", image_path) || !$value$plusargs("TRACE=%s", trace_path)) begin
            $fatal(1, "Supply IMAGE and TRACE; make sim with PROGRAM supplies them");
        end

        void'($value$plusargs("DUMP=%s", dump_path));
        void'($value$plusargs("LATENCY=%d", latency));
        void'($value$plusargs("MAX_CYCLES=%d", max_cycles));
        if ($value$plusargs("COMMIT_TRACE=%s", commit_path)) begin
            commit_file = $fopen(commit_path, "w");
            if (commit_file == 0) begin
                $fatal(1, "Cannot open commit trace");
            end
        end

        roi_window = $value$plusargs("ROI_BEGIN=%h", roi_begin) && $value$plusargs("ROI_END=%h", roi_end);
        for (int i = 0; i < WORDS; i++) begin
            memory[i] = 0;
        end

        $readmemh(image_path, memory);
        trace_file = $fopen(trace_path, "w");
        if (trace_file == 0) begin
            $fatal(1, "Cannot open retirement trace");
        end

        $fdisplay(trace_file, "order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
        repeat (4) begin
            @(negedge clk);
        end

        n_rst = 1;
    end

    always @(negedge clk) begin
        #2; // falling-edge updates settle
        if (n_rst) begin
            cycles++;
            for (int lane = 0; lane < $size(observed.retired); lane++) begin
                automatic retirement_t entry = observed.retired[lane];
                if (entry.valid) begin
                    if (entry.order != expected_order) begin
                        $fatal(1, "Retirement order %0d in lane %0d, expected %0d", entry.order, lane, expected_order);
                    end

                    if ($isunknown(entry)) begin
                        $fatal(1, "Unknown retirement field at order %0d", entry.order);
                    end

                    expected_order++;
                    saw_terminal |= entry.halt;
                    if (!entry.trap) begin
                        commit_line(entry);
                    end
                    $fdisplay(trace_file, "%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x",
                        entry.order, entry.pc, entry.instruction, entry.pc_after, entry.rd_write, entry.rd,
                        entry.rd_value, entry.memory_completed, entry.memory_address, entry.read_mask,
                        entry.write_mask, entry.read_value, entry.write_value, entry.trap, entry.cause, entry.halt);
                end
            end
            $fflush(trace_file);
            if (roi_state == 1 && roi_c1 != 0) begin
                roi_state = 2;
            end

            // Dump only after the terminal record and the cleanup that writes every
            // dirty line back, so the final RAM holds cached stores.
            if (saw_terminal && halted && flushed) begin
                if (dump_path != "") begin
                    int stream;
                    stream = $fopen(dump_path, "w");
                    if (stream == 0) begin
                        $fatal(1, "Cannot open RAM dump");
                    end

                    for (int i = 0; i < WORDS; i++) begin
                        $fdisplay(stream, "%08x", memory[i]);
                    end
                    $fclose(stream);
                end

                $fclose(trace_file);
                if (commit_file != 0) begin
                    $fclose(commit_file);
                end

                if (roi_window) begin
                    $display("ROI cycles %0d instructions %0d (C0 %0d, C1 %0d)", roi_c1 - roi_c0, roi_instructions,
                        roi_c0, roi_c1);
                end

                predictor_report();
                $display("PASS minor program: %0d retirements, %0d clocks", expected_order, cycles);
                $finish;
            end

            if (cycles > max_cycles) begin
                $fatal(1, "Minor program timed out: terminal=%0b halted=%0b flushed=%0b", saw_terminal, halted, flushed);
            end
        end
    end
endmodule
