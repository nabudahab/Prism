`include "mmio_if.vh"

// DMA: two channels that copy units of 1, 2, 4 or 8 bytes from a source
// address to a destination address through one bus master port. Firmware
// writes both addresses, so a peripheral is an address that stays fixed and a
// buffer is one that increments. A channel moves its units back to back, or
// waits before each unit for the request level that CONTROL.REQUEST selects.
// CONTROL.REPEAT restarts a finished pass from the addresses and count the
// start captured, which makes a peripheral stream into a ring buffer.
// bus (mmio_if.vh) carries the registers and supplies clk and the asynchronous
// active-low n_rst. memory is the master port: mmio_if.vh with the DMA as host,
// in the bus.clk domain. A unit is one read beat followed by one write beat,
// and the channels take turns between units.
// requests[n] is a level in the bus.clk domain. After the peripheral access
// completes, keep it high only if the peripheral can supply or accept another unit.
// REQUEST = 0 selects no request, so requests[0] is unused. REQUEST_PRESENT
// bit n marks requests[n] as connected. irq is a level.
//
// Offset  Name                  Access  Fields and side effects
// 0x00    CHANNEL0_SOURCE       RW      [31:0] ADDRESS of the next unit's read.
//                                       Advances by the unit size after each
//                                       unit when SOURCE_INCREMENT is set.
// 0x04    CHANNEL0_DESTINATION  RW      [31:0] ADDRESS of the next unit's
//                                       write. Advances by the unit size after
//                                       each unit when DESTINATION_INCREMENT
//                                       is set.
// 0x08    CHANNEL0_COUNT        RW      [31:0] UNITS left to move. Decrements
//                                       after each unit.
// 0x0C    CHANNEL0_CONTROL      RW      [0] ENABLE: writing 1 clears the
//                                       STATUS flags, captures SOURCE,
//                                       DESTINATION and COUNT as the pass's
//                                       start values and starts the channel.
//                                       Clears when COUNT reaches zero without
//                                       REPEAT or an error stops the channel.
//                                       Writing 0 stops the channel after the
//                                       unit in flight.
//                                       [2:1] SIZE: a unit is 1 << SIZE bytes.
//                                       [3] SOURCE_INCREMENT
//                                       [4] DESTINATION_INCREMENT
//                                       [5] REPEAT: the last unit of a pass
//                                       sets DONE, reloads SOURCE, DESTINATION
//                                       and COUNT with the start values and
//                                       keeps ENABLE set.
//                                       [12:8] REQUEST: 0 moves units back to
//                                       back; n waits for requests[n] before
//                                       each unit.
// 0x10    CHANNEL0_STATUS       RO/W1C  [0] BUSY (RO): ENABLE is set or a unit
//                                       is in flight.
//                                       [1] DONE (W1C): a pass finished.
//                                       [2] READ_ERROR (W1C): a source beat
//                                       completed with error.
//                                       [3] WRITE_ERROR (W1C): a destination
//                                       beat completed with error.
//                                       [4] CONFIGURATION_ERROR (W1C): a start
//                                       was refused.
// 0x20    CHANNEL1_SOURCE       RW      As CHANNEL0_SOURCE.
// 0x24    CHANNEL1_DESTINATION  RW      As CHANNEL0_DESTINATION.
// 0x28    CHANNEL1_COUNT        RW      As CHANNEL0_COUNT.
// 0x2C    CHANNEL1_CONTROL      RW      As CHANNEL0_CONTROL.
// 0x30    CHANNEL1_STATUS       RO/W1C  As CHANNEL0_STATUS.
// 0x40    IRQ_ENABLE            RW      [1:0] CHANNEL: bit c enables channel
//                                       c's IRQ_PENDING bit.
// 0x44    IRQ_PENDING           RO      [1:0] CHANNEL: bit c is set while
//                                       channel c's STATUS holds DONE or an
//                                       error flag.
//
// A start is refused when SOURCE or DESTINATION is not a multiple of the unit
// size, or when REQUEST names a request that is not connected. A start with
// COUNT zero sets DONE at once. While BUSY is set, writes to that channel's
// SOURCE, DESTINATION and COUNT are ignored and a CONTROL write can only clear
// ENABLE. An error stops the channel with SOURCE, DESTINATION and COUNT still
// naming the failed unit.
// A stop accepted while idle takes priority over starting a unit. A unit
// already in flight finishes before the channel stops.
// Registers are 32-bit words and a write merges each enabled byte; the effects
// of ENABLE, the W1C flags and IRQ_ENABLE need byte 0. Writes to IRQ_PENDING
// are ignored. An access that enables no bytes, spans two words or addresses
// an offset outside the table completes with error and has no effect.
module dma #(
    parameter logic [31:0] REQUEST_PRESENT = 32'b0
) (
    mmio_if.device bus,
    mmio_if.host memory,
    input logic [31:0] requests,
    output logic irq
);
    localparam int CHANNELS = 2; // Fixed by the register map: one block per channel, 0x20 apart.

    // Word numbers within a channel block.
    localparam logic [2:0] SOURCE_WORD = 3'd0;
    localparam logic [2:0] DESTINATION_WORD = 3'd1;
    localparam logic [2:0] COUNT_WORD = 3'd2;
    localparam logic [2:0] CONTROL_WORD = 3'd3;
    localparam logic [2:0] STATUS_WORD = 3'd4;
    localparam logic [4:0] IRQ_ENABLE_INDEX = 5'd16; // offset 0x40
    localparam logic [4:0] IRQ_PENDING_INDEX = 5'd17; // offset 0x44

    typedef enum logic [1:0] {
        IDLE,  // Choose a channel whose next unit may move.
        READ,  // One beat from the unit's source.
        WRITE  // One beat to the unit's destination.
    } state_t;

    // Register access, narrowed to one 32-bit word. The CPU is the requester.
    logic upper; // the access is to the upper word of the 64-bit beat
    logic [3:0] lanes; // byte enables within that word
    logic [4:0] index; // word number, offset / 4
    logic channel_word; // the word lies in a channel block
    logic addressed; // channel whose block holds the word
    logic [2:0] word; // word number within that block
    logic legal;
    logic register_write; // a legal write completes on this edge
    logic [31:0] write_data; // CPU to DMA
    logic [31:0] byte_mask; // enabled bytes of write_data
    logic [31:0] read_data; // DMA to CPU

    // Channel registers
    logic [31:0] source[CHANNELS];
    logic [31:0] destination[CHANNELS];
    logic [31:0] count[CHANNELS];
    logic [CHANNELS-1:0] enable;
    logic [1:0] size[CHANNELS];
    logic [CHANNELS-1:0] source_increment;
    logic [CHANNELS-1:0] destination_increment;
    logic [CHANNELS-1:0] repeat_enable; // CONTROL.REPEAT
    logic [4:0] request_select[CHANNELS];
    logic [31:0] source_start[CHANNELS]; // SOURCE at the accepted start
    logic [31:0] destination_start[CHANNELS]; // DESTINATION at the accepted start
    logic [31:0] count_start[CHANNELS]; // COUNT at the accepted start
    logic [CHANNELS-1:0] done;
    logic [CHANNELS-1:0] read_error;
    logic [CHANNELS-1:0] write_error;
    logic [CHANNELS-1:0] configuration_error;
    logic [CHANNELS-1:0] irq_enable;
    logic [CHANNELS-1:0] busy; // STATUS.BUSY
    logic [CHANNELS-1:0] pending; // IRQ_PENDING

    // Start of the addressed channel, judged with the CONTROL fields as this
    // write leaves them.
    logic control_write;
    logic start;
    logic stop;
    logic [1:0] written_size;
    logic [4:0] written_request;
    logic [2:0] written_alignment; // low address bits a unit of written_size keeps zero
    logic refused;

    // Transfer engine
    state_t state;
    logic active; // channel of the unit in flight; in IDLE, the channel served last
    logic [CHANNELS-1:0] ready; // the channel's next unit may move
    logic next_channel;
    logic [63:0] unit; // the unit in flight, in the low bytes
    logic [31:0] unit_address; // byte address of the current beat's unit
    logic [7:0] unit_lanes; // byte lanes of a unit at offset 0 of a beat
    logic [63:0] unit_mask; // those lanes as bits
    logic [31:0] step; // unit size in bytes
    logic beat_done; // the current memory beat completes on this edge

    // The bus delivers 8-byte-aligned beats. Offset +4 arrives at the same beat
    // address with byte_enable[7:4], so the enabled half selects the word.
    // Only address[6:0] is decoded: the upstream decoder keeps requests inside
    // this device's 72-byte window.
    assign upper = |bus.byte_enable[7:4];
    assign lanes = upper ? bus.byte_enable[7:4] : bus.byte_enable[3:0];
    assign index = {bus.address[6:3], upper};
    assign channel_word = index < 5'd16;
    assign addressed = index[3];
    assign word = index[2:0];
    assign legal = (|lanes) && !(upper && |bus.byte_enable[3:0]) && bus.address[2:0] == 0 &&
        (channel_word ? word <= STATUS_WORD : index <= IRQ_PENDING_INDEX);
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

    for (genvar channel = 0; channel < CHANNELS; channel++) begin : channels
        // A stopped channel stays busy until its unit in flight completes.
        assign busy[channel] = enable[channel] || (state != IDLE && active == 1'(channel));
        assign pending[channel] = done[channel] || read_error[channel] || write_error[channel] ||
            configuration_error[channel];

        // start checks REQUEST, so an enabled channel's request is connected.
        assign ready[channel] = enable[channel] && !(stop && addressed == 1'(channel)) &&
            (request_select[channel] == 0 || requests[request_select[channel]]);
    end

    // Events latch in STATUS whether or not they are enabled; IRQ_ENABLE only
    // masks the output. irq is held low during reset.
    assign irq = bus.n_rst && |(pending & irq_enable);

    // Read multiplexer. The CPU samples read_data when a load completes.
    always_comb begin
        read_data = 32'b0;
        if (channel_word) begin
            case (word)
                SOURCE_WORD: begin
                    read_data = source[addressed];
                end

                DESTINATION_WORD: begin
                    read_data = destination[addressed];
                end

                COUNT_WORD: begin
                    read_data = count[addressed];
                end

                CONTROL_WORD: begin
                    read_data = {19'b0, request_select[addressed], 2'b0, repeat_enable[addressed],
                        destination_increment[addressed], source_increment[addressed], size[addressed],
                        enable[addressed]};
                end

                STATUS_WORD: begin
                    read_data = {27'b0, configuration_error[addressed], write_error[addressed],
                        read_error[addressed], done[addressed], busy[addressed]};
                end

                default: begin
                    read_data = 32'b0;
                end
            endcase
        end
        else if (index == IRQ_ENABLE_INDEX) begin
            read_data = {30'b0, irq_enable};
        end
        else if (index == IRQ_PENDING_INDEX) begin
            read_data = {30'b0, pending};
        end
    end

    assign control_write = register_write && channel_word && word == CONTROL_WORD;
    assign start = control_write && lanes[0] && write_data[0] && !busy[addressed];
    assign stop = control_write && lanes[0] && !write_data[0];
    assign written_size = lanes[0] ? write_data[2:1] : size[addressed];
    assign written_request = lanes[1] ? write_data[12:8] : request_select[addressed];
    assign written_alignment = 3'((4'd1 << written_size) - 4'd1);
    assign refused = |((source[addressed][2:0] | destination[addressed][2:0]) & written_alignment) ||
        (written_request != 0 && !REQUEST_PRESENT[written_request]);

    // An accepted stop suppresses an idle launch on that edge. Of the remaining
    // ready channels, the one that did not move the last unit goes first.
    assign next_channel = ready[!active] ? !active : active;

    assign unit_address = state == WRITE ? destination[active] : source[active];
    assign step = 32'd1 << size[active];
    always_comb begin
        case (size[active])
            2'd0: begin
                unit_lanes = 8'h01;
            end

            2'd1: begin
                unit_lanes = 8'h03;
            end

            2'd2: begin
                unit_lanes = 8'h0f;
            end

            default: begin
                unit_lanes = 8'hff;
            end
        endcase
    end
    for (genvar lane = 0; lane < 8; lane++) begin : unit_lane_bits
        assign unit_mask[8*lane +: 8] = {8{unit_lanes[lane]}};
    end

    // Master port. Each beat is 8-byte aligned and selects the unit's lanes at
    // the address's offset within the beat. BUSY keeps the channel's registers
    // from changing, which holds these fields stable until completion.
    assign memory.clk = bus.clk;
    assign memory.n_rst = bus.n_rst;
    assign memory.valid = state != IDLE;
    assign memory.write = state == WRITE;
    assign memory.address = {unit_address[31:3], 3'b000};
    assign memory.byte_enable = unit_lanes << unit_address[2:0];
    assign memory.write_data = unit << {destination[active][2:0], 3'b000};
    assign beat_done = memory.valid && memory.ready;

    always_ff @(posedge bus.clk or negedge bus.n_rst) begin
        if (!bus.n_rst) begin
            for (int channel = 0; channel < CHANNELS; channel++) begin
                source[channel] <= 32'b0;
                destination[channel] <= 32'b0;
                count[channel] <= 32'b0;
                source_start[channel] <= 32'b0;
                destination_start[channel] <= 32'b0;
                count_start[channel] <= 32'b0;
                size[channel] <= 2'b0;
                request_select[channel] <= 5'b0;
            end
            enable <= '0;
            source_increment <= '0;
            destination_increment <= '0;
            repeat_enable <= '0;
            done <= '0;
            read_error <= '0;
            write_error <= '0;
            configuration_error <= '0;
            irq_enable <= '0;
            state <= IDLE;
            active <= 1'b0;
            unit <= 64'b0;
        end
        else begin
            // Write decoder. It comes before the engine so that a flag the
            // engine sets on this edge survives a W1C write of the same flag.
            if (register_write && channel_word) begin
                case (word)
                    SOURCE_WORD: begin
                        if (!busy[addressed]) begin
                            source[addressed] <= (source[addressed] & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    DESTINATION_WORD: begin
                        if (!busy[addressed]) begin
                            destination[addressed] <= (destination[addressed] & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    COUNT_WORD: begin
                        if (!busy[addressed]) begin
                            count[addressed] <= (count[addressed] & ~byte_mask) | (write_data & byte_mask);
                        end
                    end

                    CONTROL_WORD: begin
                        if (!busy[addressed]) begin
                            size[addressed] <= written_size;
                            request_select[addressed] <= written_request;
                            if (lanes[0]) begin
                                source_increment[addressed] <= write_data[3];
                                destination_increment[addressed] <= write_data[4];
                                repeat_enable[addressed] <= write_data[5];
                            end
                        end

                        if (stop) begin
                            enable[addressed] <= 1'b0;
                        end

                        // A refused start and a start with nothing to move
                        // leave ENABLE clear and report through STATUS.
                        if (start) begin
                            done[addressed] <= !refused && count[addressed] == 0;
                            read_error[addressed] <= 1'b0;
                            write_error[addressed] <= 1'b0;
                            configuration_error[addressed] <= refused;
                            enable[addressed] <= !refused && count[addressed] != 0;
                            source_start[addressed] <= source[addressed];
                            destination_start[addressed] <= destination[addressed];
                            count_start[addressed] <= count[addressed];
                        end
                    end

                    STATUS_WORD: begin
                        if (lanes[0]) begin
                            if (write_data[1]) begin
                                done[addressed] <= 1'b0;
                            end

                            if (write_data[2]) begin
                                read_error[addressed] <= 1'b0;
                            end

                            if (write_data[3]) begin
                                write_error[addressed] <= 1'b0;
                            end

                            if (write_data[4]) begin
                                configuration_error[addressed] <= 1'b0;
                            end
                        end
                    end

                    default: begin
                    end
                endcase
            end

            if (register_write && index == IRQ_ENABLE_INDEX && lanes[0]) begin
                irq_enable <= write_data[CHANNELS-1:0];
            end

            case (state)
                IDLE: begin
                    if (|ready) begin
                        active <= next_channel;
                        state <= READ;
                    end
                end

                // A failed read moves nothing.
                READ: begin
                    if (beat_done) begin
                        if (memory.error) begin
                            read_error[active] <= 1'b1;
                            enable[active] <= 1'b0;
                            state <= IDLE;
                        end
                        else begin
                            unit <= (memory.read_data >> {source[active][2:0], 3'b000}) & unit_mask;
                            state <= WRITE;
                        end
                    end
                end

                // The unit counts as moved only when its write succeeds; a
                // failed write has already consumed the source's unit.
                WRITE: begin
                    if (beat_done) begin
                        state <= IDLE;
                        if (memory.error) begin
                            write_error[active] <= 1'b1;
                            enable[active] <= 1'b0;
                        end
                        else begin
                            if (source_increment[active]) begin
                                source[active] <= source[active] + step;
                            end

                            if (destination_increment[active]) begin
                                destination[active] <= destination[active] + step;
                            end

                            count[active] <= count[active] - 32'd1;

                            // The reload follows the updates above, so it
                            // replaces them on the pass's last unit.
                            if (count[active] == 32'd1) begin
                                done[active] <= 1'b1;
                                if (repeat_enable[active]) begin
                                    source[active] <= source_start[active];
                                    destination[active] <= destination_start[active];
                                    count[active] <= count_start[active];
                                end
                                else begin
                                    enable[active] <= 1'b0;
                                end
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
endmodule
