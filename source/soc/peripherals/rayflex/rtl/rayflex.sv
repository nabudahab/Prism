`include "mmio_if.vh"

// RayFlex ray tracing accelerator: tests rays against records in RAM.
// For full results, firmware writes a ray, source and destination addresses
// and a count. The engine reads each record through the bus master port, runs
// it through RayFlex's UnifiedDatapath and writes one result record. A record is
// four boxes, or one triangle with CONTROL.TRIANGLE set. The engine reads, tests
// and writes different records at once and finishes them in address order, so a
// run takes 15 beats per box record or 7 per triangle on the master port.
// In batch mode the engine loads up to 256 records once and streams rays from
// SOURCE. Each ray is 14 words in register order from ORIGIN_X through AXES.
// Each result is a bit per primitive in input order, low bit first, padded with
// zeros to an 8-byte boundary per ray. Bit 4*i+j names box j of record i.
// bus (mmio_if.vh) carries the registers and supplies clk and the asynchronous
// active-low n_rst, which must stay low through one rising clk edge because
// UnifiedDatapath resets synchronously. memory is the master port: mmio_if.vh
// with this device as host, in the bus.clk domain. irq is a level.
//
// Offset  Name          Access  Fields and side effects
// 0x00    CONTROL       RW      [0] ENABLE: writing 1 clears the STATUS flags
//                               and starts. The first read follows an accepted
//                               nonempty start in the next cycle. ENABLE clears
//                               on completion or error. Writing 0 stops after
//                               inputs whose first read has reached the port.
//                               [1] TRIANGLE: records are triangles, else boxes.
//                               [2] BATCH: return hit masks for a list of rays.
// 0x04    STATUS        RO/W1C  [0] BUSY (RO): the engine is running or draining.
//                               The other flags set as BUSY clears.
//                               [1] DONE (W1C): COUNT reached zero.
//                               [2] READ_ERROR (W1C): an input beat failed.
//                               [3] WRITE_ERROR (W1C): a destination beat failed.
//                               [4] CONFIGURATION_ERROR (W1C): a start was
//                               refused.
// 0x08    SOURCE        RW      [31:0] ADDRESS of the first unfinished input.
//                               Advances by 96 bytes per box record, 40 per
//                               triangle or 56 per ray in BATCH.
// 0x0C    DESTINATION   RW      [31:0] ADDRESS of that input's result. Advances
//                               by 24 bytes per box result, 16 per triangle
//                               or one padded mask per ray in BATCH.
// 0x10    COUNT         RW      [31:0] RECORDS unfinished, rays in BATCH.
// 0x14    IRQ_ENABLE    RW      [0] COMPLETION enables irq.
// 0x18    IRQ_PENDING   RO      [0] COMPLETION: STATUS holds DONE or an error.
// 0x1C    GEOMETRY      RW      [31:0] ADDRESS of shared records for BATCH.
// 0x20    RECORDS       RW      [31:0] COUNT of shared records, 1 through 256.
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
//                               2 for z. Z names the axis with the largest
//                               absolute direction component.
//
// Records and results, as 32-bit words in address order:
// Box record     min x, y, z, max x, y, z for box 0, then boxes 1, 2 and 3.
// Triangle       vertex A x, y, z, then B, then C, then one ignored word.
// Box result     four entry distances, nearest first; a flags word with one hit
//                bit per entry in [3:0] and each entry's box number in [15:8], two
//                bits per entry; a zero word. A missed box has distance +infinity.
// Triangle result  distance numerator, distance denominator, HIT in bit 0, zero.
//
// In BATCH, SOURCE, DESTINATION and COUNT track unfinished rays. A stop finishes
// rays whose first read reached the port. A geometry read error leaves all rays
// pending. A restart reloads the geometry. Keep all input and output arrays apart.
// A misaligned address (not a multiple of 8) or an out-of-range RECORDS for a
// nonempty batch causes CONFIGURATION_ERROR. A valid start with COUNT zero
// sets DONE at once. While BUSY is set, a CONTROL write can only clear ENABLE
// and only STATUS and IRQ_ENABLE accept other writes.
// An error stops the engine with SOURCE, DESTINATION and COUNT naming the failed
// record or ray. Every earlier result is written and no later one is. A write
// failure can leave part of the current result in RAM.
// A write merges each enabled byte; the effects of ENABLE, TRIANGLE, BATCH, AXES,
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
    localparam logic [4:0] GEOMETRY_INDEX = 5'd7;
    localparam logic [4:0] RECORDS_INDEX = 5'd8;
    localparam logic [4:0] RAY_INDEX = 5'd16; // offset 0x40
    localparam logic [4:0] AXES_INDEX = 5'd29; // offset 0x74

    localparam int RAY_WORDS = 13; // the binary32 registers from ORIGIN_X to SHEAR_Z
    localparam int RECORD_BEATS = 12; // the larger record: 4 boxes * 24 bytes / 8
    localparam int COMPUTING_BITS = 5; // counts to 31, above the 24 records that UnifiedDatapath's 12 two-entry stages hold

    // UnifiedDatapathOpCode in RayFlex's IOSpec.scala.
    localparam logic [1:0] OP_TRIANGLE = 2'd0;
    localparam logic [1:0] OP_QUADBOX = 2'd1;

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
    logic batch;
    logic [31:0] geometry;
    logic [31:0] records;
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

    // Full results. Records pass through four places in order:
    // reading: beats at read_address fill record; read_left counts the records after it.
    // record_full: record waits for the datapath to take it.
    // computing: UnifiedDatapath holds this many records.
    // result_full: beats of result go to DESTINATION. The last one finishes the record.
    // A failure empties the engine before it reaches STATUS. After a failed read the
    // earlier records finish; after a failed write the later ones are dropped.
    logic reading;
    logic [3:0] read_beat;
    logic [31:0] read_address;
    logic [31:0] read_left;
    logic [63:0] record[RECORD_BEATS];
    logic record_full;
    logic [COMPUTING_BITS-1:0] computing;
    logic [63:0] result[3];
    logic result_full;
    logic [1:0] result_beat;
    logic read_failed; // the record after those in the engine failed to read
    logic write_failed; // the record at SOURCE failed to write
    logic empty; // no record is in the engine

    logic launch; // an accepted start with at least one record
    logic cancel_record; // a stop drops the record whose first read is not on the port
    logic last_read; // the record's final beat arrives on this edge
    logic last_write; // the result's final beat succeeds on this edge
    logic issue; // the datapath takes record on this edge
    logic accept; // the datapath's oldest result leaves it on this edge

    // Master port arbitration
    logic read_request; // record has room for the beat at read_address
    logic write_select; // the port carries a result beat, else a read
    logic read_select; // the port carries a read beat
    logic held; // the last cycle's request is incomplete
    logic held_write; // and it is a write
    logic read_done; // a read beat completes on this edge
    logic write_done; // a write beat completes on this edge

    // Batches. After loading, a ray passes through four places in order:
    // next_ray: beats at ray_address fill it; next_valid marks it complete.
    // active_ray: the datapath tests it against records 0 to final_index.
    // partial_mask: hits collect until a mask beat is complete.
    // masks: beats wait for DESTINATION. A ray's last one finishes the ray.
    // The next ray's records follow without a gap, so fetch_index and
    // result_index can point into different rays. drained ends a stopped or
    // failed batch once every place is empty.
    logic batch_active;
    logic loading; // the port reads geometry into the banks
    logic [31:0] load_address;
    logic [7:0] load_index; // record being loaded
    logic [3:0] load_beat; // its beat, which selects the bank
    logic [7:0] final_index; // RECORDS - 1; 256 records wrap to 255
    logic [63:0] geometry_data[RECORD_BEATS]; // the fetched record, one beat from each bank
    logic [31:0] ray_address;
    logic [31:0] rays_left; // rays still to fetch, including a partial read
    logic [2:0] ray_beat; // beat of next_ray being read
    logic [63:0] next_ray[7]; // 14 register words, including AXES
    logic next_valid;
    logic [63:0] active_ray[7];
    logic [7:0] fetch_index; // record that the next fetch reads; 0 also takes next_ray
    logic fetch; // the banks supply a record to geometry_data on this edge
    logic batch_valid; // geometry_data and active_ray are ready together
    logic input_valid; // the datapath input holds a record in either mode
    logic [31:0] input_ray[RAY_WORDS];
    logic [5:0] input_axes;

    // Reserve a full 256-record box mask (16 beats) so reading the next
    // ray can overlap both result production and slow writes.
    logic [63:0] masks[16];
    logic [3:0] last_mask_beat;
    logic [4:0] head; // oldest queued beat; bit 4 tells full from empty
    logic [4:0] tail; // next free entry
    logic mask_full;
    logic [7:0] result_index; // record whose result leaves the datapath next
    logic [3:0] hits; // that record's box hits in input order
    logic [63:0] partial_mask;
    logic [63:0] updated_mask; // partial_mask with that record's hits
    logic mask_complete; // updated_mask is a full beat or the ray's last
    logic [3:0] mask_beat; // beats of the ray at SOURCE already in RAM
    logic ray_read; // next_ray has room and the batch wants another beat
    logic batch_read; // the port carries a geometry or ray beat
    logic batch_write; // the port carries a mask beat
    logic batch_read_done; // a batch read beat completes on this edge
    logic batch_write_done; // a mask beat completes on this edge
    logic ray_done; // the ray's last mask beat succeeds on this edge
    logic batch_read_failed; // the geometry or the ray at ray_address failed to read
    logic batch_write_failed; // the ray at SOURCE failed to write
    logic drained;

    logic [31:0] value[2*RECORD_BEATS]; // the record as words in address order

    // Datapath handshake and result
    logic issue_ready;
    logic result_ready;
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
        (index <= RECORDS_INDEX || ray_word || index == AXES_INDEX);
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

    assign empty = !reading && !record_full && computing == 0 && !result_full;
    assign busy = batch_active || enable || !empty || read_failed || write_failed;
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
                    read_data = {29'b0, batch, triangle, enable};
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

                GEOMETRY_INDEX: begin
                    read_data = geometry;
                end

                RECORDS_INDEX: begin
                    read_data = records;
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
    assign refused = |(source[2:0] | destination[2:0]) ||
        (write_data[2] && (|geometry[2:0] || (count != 0 && (records == 0 || records > 256))));
    assign launch = start && !refused && count != 0;

    assign last_read = read_done && !memory.error && read_beat == (triangle ? 4'd4 : 4'd11);
    assign cancel_record = stop && reading && read_beat == 0 && !read_select;

    // Between results, use one beat to advance a pending read. Otherwise
    // slow writes can delay the last input until all older results are in
    // RAM. With no read left, refill the slot on the final successful write.
    assign last_write = write_done && !memory.error && result_beat == (triangle ? 2'd1 : 2'd2);
    assign result_ready = batch_active ? (!mask_full || batch_write_failed) :
        (!result_full || (last_write && (!reading || cancel_record)));
    assign input_valid = batch_active ? batch_valid : record_full;
    assign issue = input_valid && issue_ready;
    assign accept = result_valid && result_ready;

    // For full results, writes go ahead of reads, which bounds the results
    // held in the datapath. The first beat of a record may overwrite record on the
    // edge that issues it. A request keeps the port until it completes; its fields
    // come from registers that change only on that completion. A read drives zero
    // write_data, because result can fill while the read waits.
    assign read_request = reading && (!record_full || issue);
    assign write_select = !batch_active && (held ? held_write : result_full);
    assign read_select = read_request && !write_select;
    assign memory.clk = bus.clk;
    assign memory.n_rst = bus.n_rst;
    assign memory.valid = write_select || read_request || batch_read || batch_write;
    assign memory.write = write_select || batch_write;
    always_comb begin
        memory.address = read_address;
        memory.write_data = 64'b0;
        if (batch_write) begin
            memory.address = destination + {25'b0, mask_beat, 3'b000};
            memory.write_data = masks[head[3:0]];
        end
        else if (batch_read) begin
            memory.address = loading ? load_address : ray_address;
        end
        else if (write_select) begin
            memory.address = destination + {27'b0, result_beat, 3'b000};
            memory.write_data = result[result_beat];
        end
    end
    assign memory.byte_enable = 8'hff;
    assign read_done = read_select && memory.ready;
    assign write_done = write_select && memory.ready;

    for (genvar word = 0; word < 2 * RECORD_BEATS; word++) begin : record_words
        assign value[word] = batch_active ? geometry_data[word / 2][32 * (word % 2) +: 32] :
            record[word / 2][32 * (word % 2) +: 32];
    end

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            enable <= 1'b0;
            triangle <= 1'b0;
            batch <= 1'b0;
            geometry <= 32'b0;
            records <= 32'b0;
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
            reading <= 1'b0;
            read_beat <= 4'd0;
            read_address <= 32'b0;
            read_left <= 32'b0;
            record_full <= 1'b0;
            computing <= '0;
            result_full <= 1'b0;
            result_beat <= 2'd0;
            read_failed <= 1'b0;
            write_failed <= 1'b0;
            held <= 1'b0;
            held_write <= 1'b0;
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
                            batch <= write_data[2];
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
                            enable <= launch;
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

                    GEOMETRY_INDEX: begin
                        if (!busy) begin
                            geometry <= (geometry & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    RECORDS_INDEX: begin
                        if (!busy) begin
                            records <= (records & ~byte_mask) | (write_data & byte_mask);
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

            held <= memory.valid && !memory.ready;
            held_write <= memory.write;

            if (issue) begin
                record_full <= 1'b0;
            end
            computing <= computing + COMPUTING_BITS'(issue) - COMPUTING_BITS'(accept);

            // Reserve the first record on the CONTROL write. Even a stop
            // on the next edge sees its first request on the port.
            if (launch && !write_data[2]) begin
                reading <= 1'b1;
                read_beat <= 4'd0;
                read_address <= source;
                read_left <= count - 32'd1;
            end
            if (read_done) begin
                if (memory.error) begin
                    reading <= 1'b0;
                    read_failed <= 1'b1;
                end
                else begin
                    record[read_beat] <= memory.read_data;
                    read_beat <= read_beat + 4'd1;
                    read_address <= read_address + 32'd8;
                end
            end
            if (last_read) begin
                record_full <= 1'b1;
                // A stop on this edge prevents reserving the next record.
                if (enable && !stop && read_left != 0) begin
                    read_beat <= 4'd0;
                    read_left <= read_left - 32'd1;
                end
                else begin
                    reading <= 1'b0;
                end
            end
            if (cancel_record) begin
                reading <= 1'b0;
            end

            // This follows the read updates, so a failed write abandons the record being
            // read and replaces a later record's failed read.
            if (write_done) begin
                if (memory.error) begin
                    write_failed <= 1'b1;
                    read_failed <= 1'b0;
                    reading <= 1'b0;
                    result_full <= 1'b0;
                end
                else if (last_write) begin
                    result_full <= 1'b0;
                    source <= source + (triangle ? 32'd40 : 32'd96);
                    destination <= destination + (triangle ? 32'd16 : 32'd24);
                    count <= count - 32'd1;
                    if (count == 32'd1) begin
                        done <= 1'b1;
                        enable <= 1'b0;
                    end
                end
                else begin
                    result_beat <= result_beat + 2'd1;
                end
            end

            // A refill takes priority over clearing the slot above. After a
            // failed write, results leave the datapath without being kept.
            if (accept && !batch_active && !write_failed) begin
                result_full <= 1'b1;
                result_beat <= 2'd0;
                if (triangle) begin
                    result[0] <= {denominator, numerator};
                    result[1] <= {63'b0, triangle_hit};
                end
                else begin
                    result[0] <= {distance[1], distance[0]};
                    result[1] <= {distance[3], distance[2]};
                    result[2] <= {48'b0, box_order, 4'b0, box_hit};
                end
            end

            // A mask can span several writes. Firmware can retry a ray
            // from its first beat until the last one commits.
            if (ray_done) begin
                source <= source + 32'd56;
                destination <= destination + {25'b0, mask_beat, 3'b000} + 32'd8;
                count <= count - 32'd1;
                if (count == 32'd1) begin
                    done <= 1'b1;
                    enable <= 1'b0;
                end
            end
            if (drained) begin
                enable <= 1'b0;
                read_error <= batch_read_failed;
                write_error <= batch_write_failed;
            end

            // ENABLE and BUSY clear on the edge that sets the flag, so a handler
            // can start the next run at once.
            if (empty && (read_failed || write_failed)) begin
                enable <= 1'b0;
                read_error <= read_failed;
                write_error <= write_failed;
                read_failed <= 1'b0;
                write_failed <= 1'b0;
            end
        end
    end

    // A ray read takes priority over queued masks, but never interrupts a
    // held write. STOP allows a partial ray or a held first beat to finish.
    assign ray_read = !next_valid && rays_left != 0 && (enable || ray_beat != 0);
    assign batch_read = batch_active && !batch_read_failed && !batch_write_failed &&
        (held ? !held_write : (loading || ray_read));
    assign batch_write = batch_active && !batch_read && head != tail;
    assign batch_read_done = batch_read && memory.ready;
    assign batch_write_done = batch_write && memory.ready;
    // A beat holds 64 triangle hits or 16 four-box records. Derive the
    // last beat from the fixed record count for every ray in the batch.
    assign last_mask_beat = triangle ? {2'b0, final_index[7:6]} : final_index[7:4];
    assign ray_done = batch_write_done && !memory.error && mask_beat == last_mask_beat;
    assign drained = batch_active && (!enable || batch_read_failed || batch_write_failed) &&
        !batch_read && !next_valid && fetch_index == 0 && !batch_valid && computing == 0 && head == tail;

    // Each bank stores one beat position across all records. No bank needs
    // reset because every used location is written before the first fetch.
    assign final_index = records[7:0] - 8'd1;
    assign fetch = batch_active && (!batch_valid || issue_ready) && (fetch_index != 0 || next_valid);
    for (genvar bank = 0; bank < RECORD_BEATS; bank++) begin : geometry_banks
        (* ram_style = "block" *) logic [63:0] data[256];
        always_ff @(posedge bus.clk) begin
            if (batch_read_done && loading && !memory.error && load_beat == 4'(bank)) begin
                data[load_index] <= memory.read_data;
            end
            if (fetch) begin
                geometry_data[bank] <= data[fetch_index];
            end
        end
    end

    for (genvar word = 0; word < RAY_WORDS; word++) begin : ray_words
        assign input_ray[word] = batch_active ? active_ray[word / 2][32 * (word % 2) +: 32] : ray[word];
    end
    assign input_axes = batch_active ? active_ray[6][37:32] : axes;

    // The box sorter returns distance order. Scatter hits back to the
    // original box numbers before appending the nibble to the mask.
    always_comb begin
        hits = 4'b0;
        for (int entry = 0; entry < 4; entry++) begin
            hits[box_order[2 * entry +: 2]] = box_hit[entry];
        end
        updated_mask = partial_mask;
        if (triangle) begin
            updated_mask[result_index[5:0]] = triangle_hit;
        end
        else begin
            updated_mask[4 * result_index[3:0] +: 4] = hits;
        end
    end

    assign mask_complete = result_index == final_index || (triangle ? &result_index[5:0] : &result_index[3:0]);
    assign mask_full = head[3:0] == tail[3:0] && head[4] != tail[4];
    always_ff @(posedge bus.clk) begin
        if (batch_active && accept && mask_complete && !batch_write_failed) begin
            masks[tail[3:0]] <= updated_mask;
        end
        if (batch_read_done && !loading && !memory.error) begin
            next_ray[ray_beat] <= memory.read_data;
        end
        if (fetch && fetch_index == 0) begin
            active_ray <= next_ray;
        end
    end

    // Load geometry, then overlap three independent streams: the next ray
    // from RAM, geometry into the datapath and packed masks back to RAM.
    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            batch_active <= 1'b0;
            loading <= 1'b0;
            load_address <= 0;
            load_index <= 0;
            load_beat <= 0;
            ray_address <= 0;
            rays_left <= 0;
            ray_beat <= 0;
            next_valid <= 1'b0;
            batch_valid <= 1'b0;
            fetch_index <= 0;
            result_index <= 0;
            partial_mask <= 0;
            head <= 0;
            tail <= 0;
            mask_beat <= 0;
            batch_read_failed <= 1'b0;
            batch_write_failed <= 1'b0;
        end
        else if (launch && write_data[2]) begin
            batch_active <= 1'b1;
            loading <= 1'b1;
            load_address <= geometry;
            load_index <= 0;
            load_beat <= 0;
            ray_address <= source;
            rays_left <= count;
            ray_beat <= 0;
            next_valid <= 1'b0;
            batch_valid <= 1'b0;
            fetch_index <= 0;
            result_index <= 0;
            partial_mask <= 0;
            head <= 0;
            tail <= 0;
            mask_beat <= 0;
            batch_read_failed <= 1'b0;
            batch_write_failed <= 1'b0;
        end
        else if (batch_active) begin
            if (batch_read_done) begin
                if (memory.error) begin
                    batch_read_failed <= 1'b1;
                end
                else if (loading) begin
                    load_address <= load_address + 32'd8;
                    if (!enable || stop) begin
                        loading <= 1'b0;
                    end
                    else if (load_beat == (triangle ? 4'd4 : 4'd11)) begin
                        load_beat <= 0;
                        load_index <= load_index + 8'd1;
                        loading <= load_index != final_index;
                    end
                    else begin
                        load_beat <= load_beat + 4'd1;
                    end
                end
                else begin
                    ray_address <= ray_address + 32'd8;
                    if (ray_beat == 3'd6) begin
                        next_valid <= 1'b1;
                        rays_left <= rays_left - 32'd1;
                        ray_beat <= 0;
                    end
                    else begin
                        ray_beat <= ray_beat + 3'd1;
                    end
                end
            end

            // A fetch replaces the input on the same edge that issues it,
            // including the transition from the last record to the next ray.
            if (issue_ready || !batch_valid) begin
                batch_valid <= fetch;
            end
            if (fetch) begin
                if (fetch_index == 0) begin
                    next_valid <= 1'b0;
                end
                fetch_index <= fetch_index == final_index ? 8'b0 : fetch_index + 8'd1;
            end

            if (accept && !batch_write_failed) begin
                result_index <= result_index == final_index ? 8'b0 : result_index + 8'd1;
                if (mask_complete) begin
                    partial_mask <= 0;
                    tail <= tail + 5'd1;
                end
                else begin
                    partial_mask <= updated_mask;
                end
            end

            // A failed write is older than any failed prefetch. Discard
            // unissued work and drain the datapath without queuing its output.
            if (batch_write_done) begin
                if (memory.error) begin
                    batch_write_failed <= 1'b1;
                    batch_read_failed <= 1'b0;
                    next_valid <= 1'b0;
                    batch_valid <= 1'b0;
                    fetch_index <= 0;
                    head <= 0;
                    tail <= 0;
                end
                else begin
                    head <= head + 5'd1;
                    mask_beat <= ray_done ? 4'b0 : mask_beat + 4'd1;
                end
            end
            if (drained || (ray_done && count == 32'd1)) begin
                batch_active <= 1'b0;
            end
        end
    end

    // Results leave in issue order. Each stage holds up to two records while
    // the master port waits. Each input holds its ray until issue.
    UnifiedDatapath datapath (
        .clock(bus.clk),
        .reset(!bus.n_rst),
        .in_valid(input_valid),
        .in_ready(issue_ready),
        .in_bits_opcode(triangle ? OP_TRIANGLE : OP_QUADBOX),
        .in_bits_ray_origin_x(input_ray[0]),
        .in_bits_ray_origin_y(input_ray[1]),
        .in_bits_ray_origin_z(input_ray[2]),
        .in_bits_ray_dir_x(input_ray[3]),
        .in_bits_ray_dir_y(input_ray[4]),
        .in_bits_ray_dir_z(input_ray[5]),
        .in_bits_ray_inv_x(input_ray[6]),
        .in_bits_ray_inv_y(input_ray[7]),
        .in_bits_ray_inv_z(input_ray[8]),
        .in_bits_ray_extent(input_ray[9]),
        .in_bits_ray_shear_x(input_ray[10]),
        .in_bits_ray_shear_y(input_ray[11]),
        .in_bits_ray_shear_z(input_ray[12]),
        .in_bits_ray_kx(input_axes[1:0]),
        .in_bits_ray_ky(input_axes[3:2]),
        .in_bits_ray_kz(input_axes[5:4]),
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
        .out_ready(result_ready),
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
