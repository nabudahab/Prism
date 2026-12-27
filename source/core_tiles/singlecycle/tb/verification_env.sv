`include "coherent_bus_if.vh"
`timescale 1ns/1ps
`include "memory_map_pkg.vh"
`include "icache_if.vh"
`include "dcache_if.vh"
`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"

// Singlecycle program harness: USE_TILE=0 gives ideal fetch and delayed data;
// USE_TILE=1 drives the manifest-selected tile with independent delayed beat agents.
// Checks contiguous retirement order and terminal halt/flush before dumping RAM.
// Memory spans the installed RAM. Interrupt inputs stay low.
// Run via core_tile_tb: make sim verification/configs/singlecycle.toml BENCH=core_tile_tb.sv PROGRAM=verification/programs/wfi_finish.asm
// Required +IMAGE/+TRACE; optional +DUMP/+LATENCY/+MAX_CYCLES configure the model.
module verification_env #(parameter bit USE_TILE = 0);
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_report_pkg::*;
    logic clk=0;
    logic n_rst=0;

    always #5 clk=~clk;
    import memory_map_pkg::RAM_BASE;
    localparam int WORDS = `PRISM_RAM_BYTES / 4;
    word_t memory[0:WORDS-1];
    icache_if fetch();
    dcache_if data();
    cache_fabric_if bus();
    coherent_bus_if coherent();
    assign coherent.shared = 1'b0;
    assign coherent.upgrade_wait = 1'b0;
    assign coherent.lock_wait = 1'b0;
    assign coherent.snoop_command = coherence_pkg::SNOOP_NONE;
    assign coherent.snoop_address = '0;
    datapath_report_if observed();
    logic halted;
    logic flushed;
    logic invalidate_instruction;
    int latency=2;
    int max_cycles=50000;
    int cycles=0;
    int i_age=0; // edges spent on the held instruction beat
    int d_age=0; // edges spent on the held data operation/address
    logic [31:0] i_address=0;
    logic [31:0] d_address=0;
    logic [1:0] d_operation=0;
    string image_path, trace_path, dump_path;
    int trace_file;
    logic [63:0] expected_order=0;
    bit saw_terminal=0;
    wire i_ready = bus.instruction_read && bus.instruction_address == i_address && i_age >= latency;
    wire d_ready = (bus.data_read || bus.data_write) && bus.data_address == d_address &&
        {bus.data_write,bus.data_read} == d_operation && d_age >= latency;
    function automatic int unsigned word_index(input word_t address);
        return (address - RAM_BASE) >> 2;
    endfunction

    // Each completed beat resets its age, allowing an identical following
    // transaction to incur its own delay and side effect exactly once.
    if (USE_TILE) begin : tile
        core_tile #(.RESET_PC(RAM_BASE)) core(.clk(clk),.n_rst(n_rst),.cache_bus(bus), .coherent(coherent),.report(observed),
            .halted(halted),.flushed(flushed),.soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0));
        assign bus.instruction_wait = !i_ready;
        assign bus.instruction_error = 0;
        assign bus.instruction_data = {memory[word_index(bus.instruction_address)+1],memory[word_index(bus.instruction_address)]};
        assign bus.data_wait = !d_ready;
        assign bus.data_error = 0;
        assign bus.data_read_data = {memory[word_index(bus.data_address)+1],memory[word_index(bus.data_address)]};

        always @(posedge clk) begin
            if(n_rst) begin
                if (i_ready && word_index(bus.instruction_address) >= WORDS) begin
                    $fatal(1, "Tile fetch outside RAM at %08x", bus.instruction_address);
                end
                if (d_ready && word_index(bus.data_address) >= WORDS) begin
                    $fatal(1, "Tile data access outside RAM at %08x", bus.data_address);
                end

                if(!bus.instruction_read || i_ready) begin
                    i_age <= 0;
                end
                else if(bus.instruction_address != i_address) begin
                    i_address <= bus.instruction_address;
                    i_age <= 1;
                end
                else begin
                    i_age <= i_age + 1;
                end

                if(!(bus.data_read || bus.data_write) || d_ready) begin
                    d_age <= 0;
                end
                else if(bus.data_address != d_address || {bus.data_write,bus.data_read} != d_operation) begin
                    d_address <= bus.data_address;
                    d_operation <= {bus.data_write,bus.data_read};
                    d_age <= 1;
                end
                else begin
                    d_age <= d_age + 1;
                end

                if(bus.data_write && d_ready) begin
                    for(int lane=0;lane<8;lane++) begin
                        if(bus.data_mask[lane]) begin
                            memory[word_index(bus.data_address)+(lane/4)][8*(lane%4)+:8] <= bus.data_write_data[8*lane+:8];
                        end
                    end
                end
            end
        end
    end
    else begin : direct
        logic lock_granted;
        logic locked_write_done;
        datapath #(.PC_INIT(RAM_BASE)) core(.clk(clk),.n_rst(n_rst),.fetch(fetch),.data(data),.report(observed),
            .soft_irq(1'b0),.timer_irq(1'b0),.external_irq(1'b0),.halted(halted),.invalidate_instruction(invalidate_instruction));
        wire active = data.read_enable || data.write_enable;
        wire ready = active && data.address == d_address && {data.write_enable,data.read_enable} == d_operation && d_age >= latency;
        assign fetch.hit = n_rst && fetch.read_enable && !fetch.invalidate; // caches hit only after reset
        assign fetch.invalidate_done = fetch.invalidate;
        assign data.clean_done = data.clean;
        assign fetch.access_fault = 0;
        assign fetch.read_data = memory[word_index(fetch.address)];
        assign fetch.read_beat = {memory[word_index(fetch.address & ~32'h7) + 1],
            memory[word_index(fetch.address & ~32'h7)]};
        assign data.hit = ready;
        assign data.access_fault = 0;
        assign data.flushed = 1;
        assign data.writeback_failed = 0;
        assign data.writeback_failed_line = 0;
        assign data.lock_wait = !lock_granted || locked_write_done;
        assign data.snooped = 1'b0;
        assign data.snooped_address = '0;
        assign data.read_data = memory[word_index(data.address)] >> (8*data.address[1:0]);
        assign flushed = halted;

        // The RAM model grants a held lock on the next edge and publishes the
        // write on its completion edge. There are no other requesters.
        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                lock_granted <= 1'b0;
                locked_write_done <= 1'b0;
            end
            else begin
                lock_granted <= data.lock;
                locked_write_done <= data.lock && data.write_enable && data.hit;
            end
        end

        always @(posedge clk) begin
            if(n_rst) begin
                if (fetch.hit && word_index(fetch.address) >= WORDS) begin
                    $fatal(1, "Datapath fetch outside RAM at %08x", fetch.address);
                end
                if (ready && word_index(data.address) >= WORDS) begin
                    $fatal(1, "Datapath data access outside RAM at %08x", data.address);
                end

                if(!active || ready) begin
                    d_age <= 0;
                end
                else if(data.address != d_address || {data.write_enable,data.read_enable} != d_operation) begin
                    d_address <= data.address;
                    d_operation <= {data.write_enable,data.read_enable};
                    d_age <= 1;
                end
                else begin
                    d_age <= d_age + 1;
                end

                if(data.write_enable && ready) begin
                    for(int lane=0;lane<4;lane++) begin
                        if((data.size == ACCESS_WORD || lane < (data.size == ACCESS_HALF ? 2 : 1))) begin
                            memory[word_index(data.address)][8*(int'(data.address[1:0])+lane)+:8] <= data.write_data[8*lane+:8];
                        end
                    end
                end
            end
        end
    end

    // The runner provides a flat word image and a retirement CSV destination.
    initial begin
        if(!$value$plusargs("IMAGE=%s",image_path) || !$value$plusargs("TRACE=%s",trace_path)) begin
            $fatal(1,"Supply IMAGE/TRACE");
        end

        void'($value$plusargs("DUMP=%s",dump_path));
        void'($value$plusargs("LATENCY=%d",latency));
        void'($value$plusargs("MAX_CYCLES=%d",max_cycles));
        $readmemh(image_path,memory);
        trace_file=$fopen(trace_path,"w");
        if(!trace_file) begin
            $fatal(1,"Cannot open trace");
        end

        $fdisplay(trace_file,"order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt");
        repeat(4) @(negedge clk);
        n_rst=1;
    end

    always @(negedge clk) begin
        retirement_t entry;
        #2;
        if(n_rst) begin
            cycles++;
            entry=observed.retired[0];
            if(entry.valid) begin
                if(entry.order != expected_order) begin
                    $fatal(1,"Repeated/missing retirement");
                end

                expected_order++;
                saw_terminal |= entry.halt;
                $fdisplay(trace_file,"%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x,%0x",
                    entry.order,entry.pc,entry.instruction,entry.pc_after,entry.rd_write,entry.rd,entry.rd_value,
                    entry.memory_completed,entry.memory_address,entry.read_mask,entry.write_mask,entry.read_value,entry.write_value,
                    entry.trap,entry.cause,entry.halt);
                $fflush(trace_file);
            end

            // Dump only after the terminal instruction and all dirty writes
            // are externally complete, so final RAM includes cached stores.
            if(saw_terminal && halted && flushed) begin
                int stream;
                if(dump_path != "") begin
                    stream=$fopen(dump_path,"w");
                    if(!stream) begin
                        $fatal(1,"Cannot open RAM dump");
                    end

                    for(int i=0;i<WORDS;i++) begin
                        $fdisplay(stream,"%08x",memory[i]);
                    end
                    $fclose(stream);
                end

                $fclose(trace_file);
                $display("PASS singlecycle program: %0d retirements, %0d clocks",expected_order,cycles);
                $finish;
            end

            if(cycles > max_cycles) begin
                $fatal(1,"Singlecycle program timed out");
            end
        end
    end
endmodule
