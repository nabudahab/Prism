`include "mmio_if.vh"

// RayFlex ray tracing accelerator: tests one ray against records in RAM.
// Firmware writes the ray, a source address, a destination address and a record
// count. For each record the engine reads it through the bus master port, runs
// it through RayFlex's UnifiedDatapath and writes one result record. A record is
// four boxes, or one triangle with CONTROL.TRIANGLE set.
// bus (mmio_if.vh) carries the registers and supplies clk and the asynchronous
// active-low n_rst, which must stay low through one rising clk edge because
// UnifiedDatapath resets synchronously. memory is the master port: mmio_if.vh
// with this device as host, in the bus.clk domain. irq is a level.
//
// Offset  Name          Access  Fields and side effects
// 0x00    CONTROL       RW      [0] ENABLE: writing 1 clears the STATUS flags
//                               and starts. Clears when COUNT reaches zero or an
//                               error stops the engine. Writing 0 stops it after
//                               the record in flight.
//                               [1] TRIANGLE: records are triangles, else boxes.
// 0x04    STATUS        RO/W1C  [0] BUSY (RO): ENABLE is set or a record is in
//                               flight.
//                               [1] DONE (W1C): COUNT reached zero.
//                               [2] READ_ERROR (W1C): a source beat failed.
//                               [3] WRITE_ERROR (W1C): a destination beat failed.
//                               [4] CONFIGURATION_ERROR (W1C): a start was
//                               refused.
// 0x08    SOURCE        RW      [31:0] ADDRESS of the next record. Advances by
//                               96 bytes per box record, 40 per triangle.
// 0x0C    DESTINATION   RW      [31:0] ADDRESS of the next result. Advances by
//                               24 bytes per box result, 16 per triangle.
// 0x10    COUNT         RW      [31:0] RECORDS left.
// 0x14    IRQ_ENABLE    RW      [0] COMPLETION enables irq.
// 0x18    IRQ_PENDING   RO      [0] COMPLETION: STATUS holds DONE or an error.
// 0x40    ORIGIN_X      RW      [31:0] VALUE, binary32: ray origin, x coordinate.
// 0x44    ORIGIN_Y      RW      [31:0] VALUE, binary32: ray origin, y coordinate.
// 0x48    ORIGIN_Z      RW      [31:0] VALUE, binary32: ray origin, z coordinate.
// 0x4C    DIRECTION_X   RW      [31:0] VALUE, binary32: ray direction, x component.
// 0x50    DIRECTION_Y   RW      [31:0] VALUE, binary32: ray direction, y component.
// 0x54    DIRECTION_Z   RW      [31:0] VALUE, binary32: ray direction, z component.
// 0x58    INVERSE_X     RW      [31:0] VALUE, binary32: 1 / DIRECTION_X, or
//                               +infinity for 0 and -0.
// 0x5C    INVERSE_Y     RW      [31:0] VALUE, binary32: 1 / DIRECTION_Y, or
//                               +infinity for 0 and -0.
// 0x60    INVERSE_Z     RW      [31:0] VALUE, binary32: 1 / DIRECTION_Z, or
//                               +infinity for 0 and -0.
// 0x64    EXTENT        RW      [31:0] VALUE, binary32: largest distance at which
//                               a box counts as hit.
// 0x68    SHEAR_X       RW      [31:0] VALUE, binary32: direction along AXES.X /
//                               direction along AXES.Z.
// 0x6C    SHEAR_Y       RW      [31:0] VALUE, binary32: direction along AXES.Y /
//                               direction along AXES.Z.
// 0x70    SHEAR_Z       RW      [31:0] VALUE, binary32: 1 / direction along AXES.Z.
// 0x74    AXES          RW      [1:0] X, [3:2] Y, [5:4] Z: axis numbers, 0 for x to
//                               2 for z. Z names the largest direction component.
//
// Records and results, as 32-bit words in address order:
// Box record     min x, y, z, max x, y, z for box 0, then boxes 1, 2 and 3.
// Triangle       vertex A x, y, z, then B, then C, then one ignored word.
// Box result     four entry distances, nearest first; a flags word with one hit
//                bit per entry in [3:0] and each entry's box number in [15:8], two
//                bits per entry; a zero word. A missed box has distance +infinity.
// Triangle result  distance numerator, distance denominator, HIT in bit 0, zero.
//
// A start is refused when SOURCE or DESTINATION is not a multiple of 8. A start
// with COUNT zero sets DONE at once. While BUSY is set, a CONTROL write can only
// clear ENABLE and writes to SOURCE, DESTINATION, COUNT and the ray are ignored.
// An error stops the engine with SOURCE, DESTINATION and COUNT naming the failed
// record. A write merges each enabled byte; the effects of ENABLE, TRIANGLE, AXES,
// the W1C flags and IRQ_ENABLE need byte 0. An access that enables no bytes, spans
// two words or addresses an offset outside the table completes with error and
// has no effect.
module rayflex (
    mmio_if.device bus,
    mmio_if.host memory,
    output logic irq
);
    localparam logic [4:0] CONTROL_INDEX = 5'd0;
    localparam logic [4:0] STATUS_INDEX = 5'd1;
    localparam logic [4:0] SOURCE_INDEX = 5'd2;
    localparam logic [4:0] DESTINATION_INDEX = 5'd3;
    localparam logic [4:0] COUNT_INDEX = 5'd4;
    localparam logic [4:0] IRQ_ENABLE_INDEX = 5'd5;
    localparam logic [4:0] IRQ_PENDING_INDEX = 5'd6;
    localparam logic [4:0] RAY_INDEX = 5'd16; // offset 0x40
    localparam logic [4:0] AXES_INDEX = 5'd29; // offset 0x74

    localparam int RAY_WORDS = 13; // the binary32 registers from ORIGIN_X to SHEAR_Z
    localparam int RECORD_BEATS = 12; // the larger record: 4 boxes * 24 bytes / 8

    // UnifiedDatapathOpCode in RayFlex's IOSpec.scala.
    localparam logic [1:0] OP_TRIANGLE = 2'd0;
    localparam logic [1:0] OP_QUADBOX = 2'd1;

    typedef enum logic [2:0] {
        IDLE,
        READ,   // Record beats from SOURCE.
        ISSUE,  // Offer the record to the datapath.
        RESULT, // Wait for its result.
        WRITE   // Result beats to DESTINATION.
    } state_t;

    // Register access, narrowed to one 32-bit word. The CPU is the requester.
    logic upper; // the access is to the upper word of the 64-bit beat
    logic [3:0] lanes; // byte enables within that word
    logic [4:0] index; // word number, offset / 4
    logic ray_word; // the word is a binary32 ray register
    logic [3:0] ray_index;
    logic legal;
    logic register_write; // a legal write completes on this edge
    logic [31:0] write_data; // CPU to device
    logic [31:0] byte_mask; // enabled bytes of write_data
    logic [31:0] read_data; // device to CPU

    // Registers
    logic enable;
    logic triangle;
    logic done;
    logic read_error;
    logic write_error;
    logic configuration_error;
    logic irq_enable;
    logic [31:0] source;
    logic [31:0] destination;
    logic [31:0] count;
    logic [31:0] ray[RAY_WORDS]; // register order from ORIGIN_X
    logic [5:0] axes;
    logic busy; // STATUS.BUSY
    logic pending; // IRQ_PENDING.COMPLETION

    logic start;
    logic stop;
    logic refused;

    // Engine
    state_t state;
    logic [3:0] beat; // beat of the current record or result
    logic [3:0] last_beat;
    logic beat_done; // the current memory beat completes on this edge
    logic [63:0] record[RECORD_BEATS];
    logic [63:0] result[3];
    logic [31:0] value[2*RECORD_BEATS]; // the record as words in address order

    // Datapath handshake and result
    logic issue_ready;
    logic result_valid;
    logic [31:0] distance[4];
    logic [3:0] box_hit;
    logic [7:0] box_order;
    logic [31:0] numerator;
    logic [31:0] denominator;
    logic triangle_hit;

    // The bus delivers 8-byte-aligned beats. Offset +4 arrives at the same beat
    // address with byte_enable[7:4], so the enabled half selects the word.
    // Only address[6:0] is decoded: the upstream decoder keeps requests inside
    // this device's 120-byte window.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign index = {bus.address[6:3], upper};
    assign ray_word = index >= RAY_INDEX && index < AXES_INDEX;
    assign ray_index = index[3:0]; // RAY_INDEX is a multiple of 16
    assign legal = (|lanes) && !(upper && |bus.byte_enable[3:0]) && bus.address[2:0] == 0 &&
        (index <= IRQ_PENDING_INDEX || ray_word || index == AXES_INDEX);
    assign write_data = upper ? bus.write_data[63:32] : bus.write_data[31:0];
    for (genvar lane = 0; lane < 4; lane++) begin : write_lanes
        assign byte_mask[8*lane +: 8] = {8{lanes[lane]}};
    end

    // Every access completes in the cycle it is presented. An illegal one
    // completes with error and reaches no register.
    assign bus.ready = 1'b1;
    assign bus.error = !legal;
    assign register_write = bus.valid && bus.write && legal;

    // Return the word in the half it was requested from.
    assign bus.read_data = upper ? {read_data, 32'b0} : {32'b0, read_data};

    assign busy = enable || state != IDLE;
    assign pending = done || read_error || write_error || configuration_error;
    assign irq = bus.n_rst && pending && irq_enable;

    // Read multiplexer. The CPU samples read_data when a load completes.
    always_comb begin
        read_data = 32'b0;
        if (ray_word) begin
            read_data = ray[ray_index];
        end
        else begin
            case (index)
                CONTROL_INDEX: begin
                    read_data = {30'b0, triangle, enable};
                end

                STATUS_INDEX: begin
                    read_data = {27'b0, configuration_error, write_error, read_error, done, busy};
                end

                SOURCE_INDEX: begin
                    read_data = source;
                end

                DESTINATION_INDEX: begin
                    read_data = destination;
                end

                COUNT_INDEX: begin
                    read_data = count;
                end

                IRQ_ENABLE_INDEX: begin
                    read_data = {31'b0, irq_enable};
                end

                IRQ_PENDING_INDEX: begin
                    read_data = {31'b0, pending};
                end

                AXES_INDEX: begin
                    read_data = {26'b0, axes};
                end

                default: begin
                    read_data = 32'b0;
                end
            endcase
        end
    end

    assign start = register_write && index == CONTROL_INDEX && lanes[0] && write_data[0] && !busy;
    assign stop = register_write && index == CONTROL_INDEX && lanes[0] && !write_data[0];
    assign refused = |(source[2:0] | destination[2:0]);

    // Beats 0 to 11 or 0 to 4 of a record; 0 to 2 or 0 to 1 of a result.
    always_comb begin
        if (state == WRITE) begin
            last_beat = triangle ? 4'd1 : 4'd2;
        end
        else begin
            last_beat = triangle ? 4'd4 : 4'd11;
        end
    end

    // Master port. BUSY keeps the registers from changing, which holds these
    // fields stable until completion.
    assign memory.clk = bus.clk;
    assign memory.n_rst = bus.n_rst;
    assign memory.valid = state == READ || state == WRITE;
    assign memory.write = state == WRITE;
    assign memory.address = (state == WRITE ? destination : source) + {25'b0, beat, 3'b000};
    assign memory.byte_enable = 8'hff;
    assign memory.write_data = result[beat[1:0]];
    assign beat_done = memory.valid && memory.ready;

    for (genvar word = 0; word < 2 * RECORD_BEATS; word++) begin : record_words
        assign value[word] = record[word / 2][32 * (word % 2) +: 32];
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            enable <= 1'b0;
            triangle <= 1'b0;
            done <= 1'b0;
            read_error <= 1'b0;
            write_error <= 1'b0;
            configuration_error <= 1'b0;
            irq_enable <= 1'b0;
            source <= 32'b0;
            destination <= 32'b0;
            count <= 32'b0;
            axes <= 6'b0;
            for (int word = 0; word < RAY_WORDS; word++) begin
                ray[word] <= 32'b0;
            end
            for (int word = 0; word < RECORD_BEATS; word++) begin
                record[word] <= 64'b0;
            end
            for (int word = 0; word < 3; word++) begin
                result[word] <= 64'b0;
            end
            state <= IDLE;
            beat <= 4'd0;
        end
        else begin
            // Write decoder. It comes before the engine so that a flag the
            // engine sets on this edge survives a W1C write of the same flag.
            if (register_write && ray_word && !busy) begin
                ray[ray_index] <= (ray[ray_index] & ~byte_mask) | (write_data & byte_mask);
            end
            else if (register_write) begin
                case (index)
                    CONTROL_INDEX: begin
                        if (lanes[0] && !busy) begin
                            triangle <= write_data[1];
                        end

                        if (stop) begin
                            enable <= 1'b0;
                        end

                        // A refused start and a start without records leave
                        // ENABLE clear and report through STATUS.
                        if (start) begin
                            done <= !refused && count == 0;
                            read_error <= 1'b0;
                            write_error <= 1'b0;
                            configuration_error <= refused;
                            enable <= !refused && count != 0;
                        end
                    end

                    STATUS_INDEX: begin
                        if (lanes[0]) begin
                            done <= done && !write_data[1];
                            read_error <= read_error && !write_data[2];
                            write_error <= write_error && !write_data[3];
                            configuration_error <= configuration_error && !write_data[4];
                        end
                    end

                    SOURCE_INDEX: begin
                        if (!busy) begin
                            source <= (source & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    DESTINATION_INDEX: begin
                        if (!busy) begin
                            destination <= (destination & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    COUNT_INDEX: begin
                        if (!busy) begin
                            count <= (count & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    IRQ_ENABLE_INDEX: begin
                        if (lanes[0]) begin
                            irq_enable <= write_data[0];
                        end
                    end

                    AXES_INDEX: begin
                        if (!busy && lanes[0]) begin
                            axes <= write_data[5:0];
                        end
                    end

                    default: begin
                    end
                endcase
            end

            case (state)
                // A stop accepted while idle takes priority over the next record.
                IDLE: begin
                    if (enable && !stop) begin
                        beat <= 4'd0;
                        state <= READ;
                    end
                end

                READ: begin
                    if (beat_done) begin
                        if (memory.error) begin
                            read_error <= 1'b1;
                            enable <= 1'b0;
                            state <= IDLE;
                        end
                        else begin
                            record[beat] <= memory.read_data;
                            beat <= beat + 4'd1;
                            if (beat == last_beat) begin
                                state <= ISSUE;
                            end
                        end
                    end
                end

                ISSUE: begin
                    if (issue_ready) begin
                        state <= RESULT;
                    end
                end

                RESULT: begin
                    if (result_valid) begin
                        if (triangle) begin
                            result[0] <= {denominator, numerator};
                            result[1] <= {63'b0, triangle_hit};
                        end
                        else begin
                            result[0] <= {distance[1], distance[0]};
                            result[1] <= {distance[3], distance[2]};
                            result[2] <= {48'b0, box_order, 4'b0, box_hit};
                        end
                        beat <= 4'd0;
                        state <= WRITE;
                    end
                end

                // The record counts as finished when its last result beat succeeds.
                WRITE: begin
                    if (beat_done) begin
                        beat <= beat + 4'd1;
                        if (memory.error) begin
                            write_error <= 1'b1;
                            enable <= 1'b0;
                            state <= IDLE;
                        end
                        else if (beat == last_beat) begin
                            source <= source + (triangle ? 32'd40 : 32'd96);
                            destination <= destination + (triangle ? 32'd16 : 32'd24);
                            count <= count - 32'd1;
                            state <= IDLE;
                            if (count == 32'd1) begin
                                done <= 1'b1;
                                enable <= 1'b0;
                            end
                        end
                    end
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end

    // One record is in the pipeline at a time. ISSUE holds the record and the ray
    // stable until in_ready; RESULT accepts the result on its first valid cycle.
    UnifiedDatapath datapath (
        .clock(bus.clk),
        .reset(!bus.n_rst),
        .in_valid(state == ISSUE),
        .in_ready(issue_ready),
        .in_bits_opcode(triangle ? OP_TRIANGLE : OP_QUADBOX),
        .in_bits_ray_origin_x(ray[0]),
        .in_bits_ray_origin_y(ray[1]),
        .in_bits_ray_origin_z(ray[2]),
        .in_bits_ray_dir_x(ray[3]),
        .in_bits_ray_dir_y(ray[4]),
        .in_bits_ray_dir_z(ray[5]),
        .in_bits_ray_inv_x(ray[6]),
        .in_bits_ray_inv_y(ray[7]),
        .in_bits_ray_inv_z(ray[8]),
        .in_bits_ray_extent(ray[9]),
        .in_bits_ray_shear_x(ray[10]),
        .in_bits_ray_shear_y(ray[11]),
        .in_bits_ray_shear_z(ray[12]),
        .in_bits_ray_kx(axes[1:0]),
        .in_bits_ray_ky(axes[3:2]),
        .in_bits_ray_kz(axes[5:4]),
        .in_bits_aabb_0_x_min(value[0]),
        .in_bits_aabb_0_y_min(value[1]),
        .in_bits_aabb_0_z_min(value[2]),
        .in_bits_aabb_0_x_max(value[3]),
        .in_bits_aabb_0_y_max(value[4]),
        .in_bits_aabb_0_z_max(value[5]),
        .in_bits_aabb_1_x_min(value[6]),
        .in_bits_aabb_1_y_min(value[7]),
        .in_bits_aabb_1_z_min(value[8]),
        .in_bits_aabb_1_x_max(value[9]),
        .in_bits_aabb_1_y_max(value[10]),
        .in_bits_aabb_1_z_max(value[11]),
        .in_bits_aabb_2_x_min(value[12]),
        .in_bits_aabb_2_y_min(value[13]),
        .in_bits_aabb_2_z_min(value[14]),
        .in_bits_aabb_2_x_max(value[15]),
        .in_bits_aabb_2_y_max(value[16]),
        .in_bits_aabb_2_z_max(value[17]),
        .in_bits_aabb_3_x_min(value[18]),
        .in_bits_aabb_3_y_min(value[19]),
        .in_bits_aabb_3_z_min(value[20]),
        .in_bits_aabb_3_x_max(value[21]),
        .in_bits_aabb_3_y_max(value[22]),
        .in_bits_aabb_3_z_max(value[23]),
        .in_bits_triangle_A_x(value[0]),
        .in_bits_triangle_A_y(value[1]),
        .in_bits_triangle_A_z(value[2]),
        .in_bits_triangle_B_x(value[3]),
        .in_bits_triangle_B_y(value[4]),
        .in_bits_triangle_B_z(value[5]),
        .in_bits_triangle_C_x(value[6]),
        .in_bits_triangle_C_y(value[7]),
        .in_bits_triangle_C_z(value[8]),
        .out_ready(state == RESULT),
        .out_valid(result_valid),
        .out_bits_opcode(),
        .out_bits_tmin_out_0(distance[0]),
        .out_bits_tmin_out_1(distance[1]),
        .out_bits_tmin_out_2(distance[2]),
        .out_bits_tmin_out_3(distance[3]),
        .out_bits_isIntersect_0(box_hit[0]),
        .out_bits_isIntersect_1(box_hit[1]),
        .out_bits_isIntersect_2(box_hit[2]),
        .out_bits_isIntersect_3(box_hit[3]),
        .out_bits_boxIndex_0(box_order[1:0]),
        .out_bits_boxIndex_1(box_order[3:2]),
        .out_bits_boxIndex_2(box_order[5:4]),
        .out_bits_boxIndex_3(box_order[7:6]),
        .out_bits_t_num(numerator),
        .out_bits_t_denom(denominator),
        .out_bits_triangle_hit(triangle_hit)
    );
endmodule
