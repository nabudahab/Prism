`timescale 1ns/1ps
`include "mmio_if.vh"

// One rayflex with its generated UnifiedDatapath, a register host and a 64 KiB
// memory device on the master port with programmable waits and beat errors. The
// memory aliases every address into 64 KiB. The device checks each beat's address
// and byte enables, that a record is read before its result is written, that no
// read follows a failure and no write follows a failed write, and that a stalled
// request stays stable. Results are compared with a model in real arithmetic.
// Coordinates are small integers and directions are zero or a power of two, so
// every intermediate value is exact in binary32 and the comparison needs no
// tolerance.
// Cases run in order, each from reset:
// registers: reset values, byte merging, byte-0 effects, illegal accesses.
// boxes: random box records with and without memory waits, checked for hit, distance and order.
// triangles: random triangles from both sides, checked for hit and distance fraction.
// throughput: immediate first read, read progress during slow writes and consecutive results after the last read.
// control: refused and empty starts, busy-write protection, stop and restart, irq.
// stop_timing: a stop in any cycle finishes exactly the records whose first read was on the port.
// errors: read and write failures on the first and last beat keep the failed record's registers.
// interrupted_runs: random stops and failures leave the state of a one-record-at-a-time engine.
// reset_run: asynchronous reset during a read, a computation and a write.
// batch: compare masks to full results, check issue rate, stalls, faults, stop, restart and reset.
// Case files beside this bench use rayflex_tb_<case>.svh.
// Run: make sim source/soc/peripherals/rayflex/component.toml BENCH=rayflex_tb
module rayflex_tb;
    localparam int MEMORY_BYTES = 65536;
    localparam int CONTROL = 'h00;
    localparam int STATUS = 'h04;
    localparam int SOURCE = 'h08;
    localparam int DESTINATION = 'h0c;
    localparam int COUNT = 'h10;
    localparam int IRQ_ENABLE = 'h14;
    localparam int IRQ_PENDING = 'h18;
    localparam int GEOMETRY = 'h1c;
    localparam int RECORDS = 'h20;
    localparam logic [31:0] SCENE = 32'h8000_0000;
    localparam logic [31:0] RAYS = 32'h8000_7000;
    localparam logic [31:0] MASKS = 32'h8000_8000;
    localparam logic [31:0] FULL = 32'h8000_b000;
    localparam int RAY = 'h40; // ORIGIN_X; 13 ray words follow
    localparam int AXES = 'h74;
    localparam logic [31:0] INFINITY = 32'h7f80_0000;

    logic clk = 0;
    logic n_rst = 0;
    logic irq;
    mmio_if bus();
    mmio_if memory();
    assign bus.clk = clk;
    assign bus.n_rst = n_rst;
    always #5 begin
        clk = !clk;
    end

    rayflex dut(bus, memory, irq);

    // Memory device
    logic [31:0] storage[MEMORY_BYTES / 4];
    int wait_cycles = 0;
    int write_waits = 0; // extra wait cycles on each result beat
    bit random_waits = 0;
    int age = 0;
    int reads = 0; // read beats completed since the last start
    int writes = 0; // write beats completed since the last start
    int fail_read = -1; // read beat that completes with error
    int fail_write = -1; // write beat that completes with error
    int begun_at_stop = -1; // records whose first read was on the port by the first stop, or -1
    bit reserved_at_stop = 0; // that stop met a write with a record left to read
    bit boundary_at_stop = 0; // that stop met the last read beat of a record
    int last_read_waits = 0; // extra wait cycles on each record's last read beat
    int idle_cycles = 0; // cycles without a request between a run's first and last read
    bit stalled = 0;
    logic [31:0] held_address;
    logic [63:0] held_data;
    bit held_write;

    // Expected run
    logic [31:0] run_source = 0;
    logic [31:0] run_destination = 0;
    int run_count = 0;
    int read_beats = 12;
    int write_beats = 3;
    int scene_beats = 0; // geometry prefix before the ray reads of a batch
    int cycles;
    int issues;
    int first_issue;
    int last_issue;

    // Measure accepted jobs at the generated datapath, including ray boundaries.
    always @(posedge clk) begin
        if (!n_rst || dut.start) begin
            cycles = 0;
            issues = 0;
            first_issue = 0;
            last_issue = 0;
        end
        else if (dut.busy) begin
            cycles++;
            if (dut.datapath.in_valid && dut.datapath.in_ready) begin
                if (issues == 0) begin
                    first_issue = cycles;
                end
                issues++;
                last_issue = cycles;
            end
        end
    end

    // Ray in the model's arithmetic
    real origin[3];
    real direction[3];
    real inverse[3];
    real shear[3];
    real extent;
    int axis[3]; // the ray's X, Y and Z axes

    logic [31:0] seed = 32'h1d2c_3b4a;
    string trial = "initial reset";
    int hits = 0;
    int misses = 0;

    function automatic logic [31:0] random_word();
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        return seed;
    endfunction

    function automatic int random_range(input int low, input int high);
        return low + int'(random_word() % 32'(high - low + 1));
    endfunction

    // The conversions cover zero, normal values and infinity.
    function automatic logic [31:0] to_binary32(input real value);
        logic [63:0] bits;
        bits = $realtobits(value);
        if (bits[62:0] == 0) begin
            return {bits[63], 31'b0};
        end
        if (bits[62:52] == 11'h7ff) begin
            return {bits[63], INFINITY[30:0]};
        end
        return {bits[63], 8'(int'(bits[62:52]) - 1023 + 127), bits[51:29]};
    endfunction

    function automatic real from_binary32(input logic [31:0] bits);
        if (bits[30:0] == 0) begin
            return 0.0;
        end
        if (bits[30:23] == 8'hff) begin
            return $bitstoreal({bits[31], 11'h7ff, 52'b0});
        end
        return $bitstoreal({bits[31], 11'(int'(bits[30:23]) - 127 + 1023), bits[22:0], 29'b0});
    endfunction

    task automatic check(input bit condition, input string message);
        if (!condition) begin
            $fatal(1, "rayflex_tb trial=%s t=%0t reads=%0d writes=%0d: %s", trial, $time, reads, writes, message);
        end
    endtask

    always_comb begin
        int waits;
        waits = wait_cycles;
        if (memory.write) begin
            waits += write_waits;
        end
        else if (reads % read_beats == read_beats - 1) begin
            waits += last_read_waits;
        end
        memory.ready = age >= waits;
        memory.error = memory.write ? writes == fail_write : reads == fail_read;
        memory.read_data = {storage[(memory.address % MEMORY_BYTES) / 4 + 1], storage[(memory.address % MEMORY_BYTES) / 4]};
    end

    // CONTROL is at offset 0, so byte 0 of its beat holds ENABLE.
    always @(posedge clk) begin : stop_monitor
        if (n_rst && begun_at_stop < 0 && bus.valid && bus.write && bus.address[6:0] == 7'(CONTROL) &&
            bus.byte_enable[0] && !bus.write_data[0]) begin
            int inputs;
            inputs = reads - scene_beats;
            begun_at_stop = inputs <= 0 ? 0 : (inputs + read_beats - 1) / read_beats;
            if (inputs >= 0 && memory.valid && !memory.write && inputs % read_beats == 0) begin
                begun_at_stop++;
            end
            reserved_at_stop = memory.valid && memory.write && reads % read_beats == 0 && reads < run_count * read_beats;
            boundary_at_stop = memory.valid && !memory.write && memory.ready && reads % read_beats == read_beats - 1 &&
                reads < run_count * read_beats - 1;
        end
    end

    always @(posedge clk) begin : memory_device
        logic [31:0] expected;
        if (!n_rst) begin
            age = 0;
            stalled = 0;
        end
        else if (memory.valid) begin
            if (memory.write) begin
                expected = run_destination + 32'(8 * writes);
                check(writes / write_beats < (reads - scene_beats) / read_beats, "a result is written before its record is read");
                check(fail_write < 0 || writes <= fail_write, "a write follows a failed write");
            end
            else begin
                if (reads < scene_beats) begin
                    expected = SCENE + 32'(8 * reads);
                end
                else begin
                    expected = run_source + 32'(8 * (reads - scene_beats));
                end
                check(reads < scene_beats + run_count * read_beats, "a read passes the last record");
                check(fail_read < 0 || reads <= fail_read, "a read follows a failed read");
                check(fail_write < 0 || writes <= fail_write, "a read follows a failed write");
            end
            check(memory.address == expected, $sformatf("beat address got=%h expected=%h", memory.address, expected));
            check(memory.byte_enable == 8'hff, "beat byte enables");
            if (stalled) begin
                check(memory.address == held_address && memory.write == held_write && memory.write_data == held_data,
                    "request changed before completion");
            end
            held_address = memory.address;
            held_write = memory.write;
            held_data = memory.write_data;
            stalled = !memory.ready;
            if (memory.ready) begin
                if (memory.write && !memory.error) begin
                    storage[(held_address % MEMORY_BYTES) / 4] <= held_data[31:0];
                    storage[(held_address % MEMORY_BYTES) / 4 + 1] <= held_data[63:32];
                end
                // Target responses change after every participant samples this edge.
                #1;
                if (held_write) begin
                    writes++;
                end
                else begin
                    reads++;
                end
                age = 0;
                if (random_waits) begin
                    wait_cycles = random_range(0, 5);
                end
            end
            else begin
                #1;
                age++;
            end
        end
        else begin
            check(!stalled, "valid withdrawn before completion");
            if (reads > 0 && reads < run_count * read_beats) begin
                idle_cycles++;
            end
        end
    end

    task automatic raw_access(input bit writing, input logic [31:0] address, input logic [7:0] lanes,
        input logic [63:0] value, output logic [63:0] result, input bit error = 0, input bit back_to_back = 0);
        if (!back_to_back) begin
            @(negedge clk);
        end
        bus.valid = 1;
        bus.write = writing;
        bus.address = address;
        bus.byte_enable = lanes;
        bus.write_data = value;
        #1;
        check(bus.ready && bus.error == error, $sformatf("register completion/error at %h lanes %b", address, lanes));
        result = bus.read_data;
        @(posedge clk);
        @(negedge clk);
        bus.valid = 0;
    endtask

    task automatic write_word(input int offset, input logic [31:0] value, input logic [3:0] lanes = 4'hf);
        logic [63:0] ignored;
        raw_access(1, 32'(offset) & 32'hffff_fff8, offset[2] ? {lanes, 4'b0} : {4'b0, lanes},
            offset[2] ? {value, 32'b0} : {32'b0, value}, ignored);
    endtask

    task automatic read_word(input int offset, output logic [31:0] value);
        logic [63:0] result;
        raw_access(0, 32'(offset) & 32'hffff_fff8, offset[2] ? 8'hf0 : 8'h0f, 0, result);
        value = offset[2] ? result[63:32] : result[31:0];
    endtask

    task automatic expect_word(input int offset, input logic [31:0] value);
        logic [31:0] result;
        read_word(offset, result);
        check(result == value, $sformatf("register offset=%h got=%h expected=%h", offset, result, value));
    endtask

    task automatic reset_case(input string name);
        trial = name;
        @(negedge clk);
        n_rst = 0;
        bus.valid = 0;
        #1;
        check(!irq && !memory.valid, "reset output levels");
        repeat (2) begin
            @(negedge clk);
        end
        reads = 0;
        writes = 0;
        scene_beats = 0;
        fail_read = -1;
        fail_write = -1;
        wait_cycles = 0;
        write_waits = 0;
        last_read_waits = 0;
        random_waits = 0;
        n_rst = 1;
    endtask

    // Choose a ray and derive the registers that firmware computes. Even origins and
    // odd box corners keep a zero direction from meeting a box face, where the
    // product of zero and infinity has no value.
    task automatic write_random_ray(input real limit);
        do begin
            for (int i = 0; i < 3; i++) begin
                origin[i] = 2.0 * random_range(-4, 4);
                direction[i] = random_range(0, 1) == 0 ? 1.0 : -1.0;
                case (random_range(0, 3))
                    0: begin
                        direction[i] = 0.0;
                    end

                    1: begin
                        direction[i] *= 2.0;
                    end

                    2: begin
                        direction[i] *= 4.0;
                    end

                    default: begin
                    end
                endcase
            end
        end while (direction[0] == 0.0 && direction[1] == 0.0 && direction[2] == 0.0);
        extent = limit;
        axis[2] = 0;
        for (int i = 0; i < 3; i++) begin
            inverse[i] = direction[i] == 0.0 ? from_binary32(INFINITY) : 1.0 / direction[i];
            if (magnitude(direction[i]) > magnitude(direction[axis[2]])) begin
                axis[2] = i;
            end
        end
        axis[0] = (axis[2] + (direction[axis[2]] < 0.0 ? 2 : 1)) % 3;
        axis[1] = 3 - axis[0] - axis[2];
        shear[0] = direction[axis[0]] / direction[axis[2]];
        shear[1] = direction[axis[1]] / direction[axis[2]];
        shear[2] = 1.0 / direction[axis[2]];
        for (int i = 0; i < 3; i++) begin
            write_word(RAY + 4 * i, to_binary32(origin[i]));
            write_word(RAY + 12 + 4 * i, to_binary32(direction[i]));
            write_word(RAY + 24 + 4 * i, to_binary32(inverse[i]));
            write_word(RAY + 40 + 4 * i, to_binary32(shear[i]));
        end
        write_word(RAY + 36, to_binary32(extent));
        write_word(AXES, 32'(axis[0] | (axis[1] << 2) | (axis[2] << 4)));
    endtask

    function automatic real magnitude(input real value);
        return value < 0.0 ? -value : value;
    endfunction

    // Fill records at a byte address. Triangle vertices are integers within limit of
    // a point on the ray at distance 0 to 3, so many triangles cross the ray. Box
    // corners are odd integers between -limit and limit, each minimum below its maximum.
    task automatic fill(input logic [31:0] address, input int count, input bit triangle, input int limit);
        int word;
        int low;
        int high;
        real distance;
        word = int'(address % MEMORY_BYTES) / 4;
        if (triangle) begin
            for (int number = 0; number < count; number++) begin
                distance = random_range(0, 3);
                for (int i = 0; i < 9; i++) begin
                    storage[word + 10 * number + i] = to_binary32(origin[i % 3] + distance * direction[i % 3] +
                        random_range(-limit, limit));
                end
            end
        end
        else begin
            for (int box = 0; box < 4 * count; box++) begin
                for (int i = 0; i < 3; i++) begin
                    low = random_range(-limit / 2, limit / 2 - 1);
                    high = random_range(low + 1, limit / 2);
                    storage[word + 6 * box + i] = to_binary32(2.0 * low + 1.0);
                    storage[word + 6 * box + 3 + i] = to_binary32(2.0 * high + 1.0);
                end
            end
        end
    endtask

    task automatic start(input logic [31:0] source, input logic [31:0] destination, input int count, input bit triangle);
        scene_beats = 0;
        run_source = source;
        run_destination = destination;
        read_beats = triangle ? 5 : 12;
        write_beats = triangle ? 2 : 3;
        run_count = count;
        reads = 0;
        writes = 0;
        idle_cycles = 0;
        begun_at_stop = -1;
        write_word(SOURCE, source);
        write_word(DESTINATION, destination);
        write_word(COUNT, 32'(count));
        write_word(CONTROL, {30'b0, triangle, 1'b1});
    endtask

    task automatic await_stop(input logic [31:0] status, input int records_done, input int records_left);
        logic [31:0] value;
        int polls;
        polls = 0;
        do begin
            read_word(STATUS, value);
            polls++;
            // A full scene takes up to 3,072 reads before the first mask.
            check(polls < (scene_beats == 0 && run_count <= 32 ? 5000 : 50000), "engine stop timeout");
            check(!value[0] || value[4:1] == 0, "a flag sets before BUSY clears");
        end while (value[0]);
        check(value == status, $sformatf("final STATUS got=%h expected=%h", value, status));
        expect_word(SOURCE, run_source + 32'(8 * read_beats * records_done));
        expect_word(DESTINATION, run_destination + 32'(8 * write_beats * records_done));
        expect_word(COUNT, 32'(records_left));
        expect_word(IRQ_PENDING, 32'(status[4:1] != 0));
    endtask

    // Entries with equal distances may appear in either order, so each entry is
    // checked against the box that it names.
    task automatic check_boxes(input logic [31:0] source, input logic [31:0] destination, input int count);
        real near[4];
        real far;
        real first; // distance to the face where the ray enters
        real second;
        real swap;
        logic [31:0] flags;
        logic [3:0] named;
        int from;
        int to;
        int box;
        for (int number = 0; number < count; number++) begin
            from = int'(source % MEMORY_BYTES) / 4 + 24 * number;
            to = int'(destination % MEMORY_BYTES) / 4 + 6 * number;
            for (int i = 0; i < 4; i++) begin
                near[i] = 0.0;
                far = extent;
                for (int j = 0; j < 3; j++) begin
                    first = (from_binary32(storage[from + 6 * i + j]) - origin[j]) * inverse[j];
                    second = (from_binary32(storage[from + 6 * i + 3 + j]) - origin[j]) * inverse[j];
                    if (direction[j] < 0.0) begin
                        swap = first;
                        first = second;
                        second = swap;
                    end
                    near[i] = first > near[i] ? first : near[i];
                    far = second < far ? second : far;
                end
                if (near[i] < far) begin
                    hits++;
                end
                else begin
                    misses++;
                    near[i] = from_binary32(INFINITY);
                end
            end
            flags = storage[to + 4];
            named = 0;
            for (int entry = 0; entry < 4; entry++) begin
                box = int'(flags[8 + 2 * entry +: 2]);
                named[box] = 1;
                check(flags[entry] == (to_binary32(near[box]) != INFINITY), $sformatf("record %0d box %0d hit", number, box));
                check(from_binary32(storage[to + entry]) == near[box], $sformatf("record %0d box %0d distance got=%h expected=%h",
                    number, box, storage[to + entry], to_binary32(near[box])));
                check(entry == 0 || from_binary32(storage[to + entry - 1]) <= from_binary32(storage[to + entry]),
                    $sformatf("record %0d entries are out of order", number));
            end
            check(named == 4'hf && (flags & 32'hffff_00f0) == 0 && storage[to + 5] == 0, $sformatf("record %0d flags %h", number, flags));
        end
    endtask

    // Watertight test of Woop, Benthin and Wald with back faces culled.
    task automatic check_triangles(input logic [31:0] source, input logic [31:0] destination, input int count);
        real relative[3];
        real corner[3][3]; // vertex, then X, Y and Z in the ray's axes
        real u;
        real v;
        real w;
        real numerator;
        real denominator;
        bit hit;
        int from;
        int to;
        for (int number = 0; number < count; number++) begin
            from = int'(source % MEMORY_BYTES) / 4 + 10 * number;
            to = int'(destination % MEMORY_BYTES) / 4 + 4 * number;
            for (int vertex = 0; vertex < 3; vertex++) begin
                for (int i = 0; i < 3; i++) begin
                    relative[i] = from_binary32(storage[from + 3 * vertex + i]) - origin[i];
                end
                corner[vertex][0] = relative[axis[0]] - shear[0] * relative[axis[2]];
                corner[vertex][1] = relative[axis[1]] - shear[1] * relative[axis[2]];
                corner[vertex][2] = shear[2] * relative[axis[2]];
            end
            u = corner[2][0] * corner[1][1] - corner[2][1] * corner[1][0];
            v = corner[0][0] * corner[2][1] - corner[0][1] * corner[2][0];
            w = corner[1][0] * corner[0][1] - corner[1][1] * corner[0][0];
            denominator = u + v + w;
            numerator = u * corner[0][2] + v * corner[1][2] + w * corner[2][2];
            hit = u >= 0.0 && v >= 0.0 && w >= 0.0 && denominator != 0.0 && numerator >= 0.0;
            check(storage[to + 2] == 32'(hit) && storage[to + 3] == 0, $sformatf("triangle %0d hit got=%h expected=%0d",
                number, storage[to + 2], hit));
            if (hit) begin
                hits++;
                check(from_binary32(storage[to]) == numerator && from_binary32(storage[to + 1]) == denominator,
                    $sformatf("triangle %0d distance got=%h/%h expected=%h/%h", number, storage[to], storage[to + 1],
                    to_binary32(numerator), to_binary32(denominator)));
            end
            else begin
                misses++;
            end
        end
    endtask

    // A restart uses the current SOURCE, DESTINATION and COUNT. Only the
    // memory model restarts its beat counters for the geometry reload.
    task automatic batch_start(input bit triangle, input int records, input int rays, input int completed = 0,
        input bit restart = 0);
        read_beats = 7;
        write_beats = triangle ? (records + 63) / 64 : (records + 15) / 16;
        scene_beats = records * (triangle ? 5 : 12);
        run_source = RAYS + 56 * completed;
        run_destination = MASKS + 8 * write_beats * completed;
        run_count = rays - completed;
        reads = 0;
        writes = 0;
        begun_at_stop = -1;
        if (!restart) begin
            write_word(GEOMETRY, SCENE);
            write_word(RECORDS, records);
            write_word(SOURCE, RAYS);
            write_word(DESTINATION, MASKS);
            write_word(COUNT, rays);
        end
        write_word(CONTROL, {29'b0, 1'b1, triangle, 1'b1});
    endtask

    initial begin : stimulus
        logic [63:0] result;
        logic [31:0] value;
        logic [31:0] merged;
        int outcomes[8]; // interrupted runs by STATUS[3:1]
        bus.valid = 0;
        bus.write = 0;
        bus.address = 0;
        bus.byte_enable = 0;
        bus.write_data = 0;
        for (int i = 0; i < MEMORY_BYTES / 4; i++) begin
            storage[i] = random_word();
        end
        `include "rayflex_tb_registers.svh"
        `include "rayflex_tb_boxes.svh"
        `include "rayflex_tb_triangles.svh"
        `include "rayflex_tb_throughput.svh"
        `include "rayflex_tb_control.svh"
        `include "rayflex_tb_stop_timing.svh"
        `include "rayflex_tb_errors.svh"
        `include "rayflex_tb_interrupted_runs.svh"
        `include "rayflex_tb_reset_run.svh"
        `include "rayflex_tb_batch.svh"
        $display("PASS rayflex_tb");
        $finish;
    end

    initial begin
        #30000000;
        check(0, "bench timeout");
    end
endmodule
