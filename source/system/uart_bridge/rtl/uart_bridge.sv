// Buffered system UART router, clocked in the common peripheral clk domain.
// DIVIDER sets all UART bit periods; MAX_PAYLOAD bounds chunks and FIFO_DEPTH
// bounds each return queue. Use one outstanding host command; wire format:
// docs/uart_upload.md#bridge-protocol.
// n_rst resets transport asynchronously; cold_n_rst alone clears application
// validity. Assert transport reset with target/peripheral resets.
// host_rx and every target_tx are asynchronous; each prism_uart_byte endpoint
// synchronizes its own line. target_reset is active high, synchronous to clk.
// Cycle counts below assume the 100 MHz peripheral clock.
module prism_uart_bridge #(
    parameter int TARGETS = 2, // 1..32; bit i of every mask is target i
    parameter int DIVIDER = 868, // clk cycles per bit: 100 MHz / 115200 baud
    parameter int MAX_PAYLOAD = 64,
    parameter int FIFO_DEPTH = 1024, // power of two; 8 Kibit of LUT RAM per target by default
    parameter int RESET_CYCLES = 1024, // LOAD/RESTART reset pulse, 10.24 us
    parameter int BOOT_DELAY = 100000, // wait after reset release before ACK, 1 ms
    parameter int FRAME_TIMEOUT = 10000000 // idle limit inside a started frame, 100 ms
)(
    input logic clk,
    input logic n_rst,
    input logic cold_n_rst,
    input logic host_rx,
    output logic host_tx,
    input logic [TARGETS-1:0] target_tx,
    output logic [TARGETS-1:0] target_rx,
    output logic [TARGETS-1:0] target_reset,
    output logic [TARGETS-1:0] application_valid
);
    localparam int RAW_LIMIT = MAX_PAYLOAD + 10; // 8-byte header, payload, 2-byte CRC
    localparam int PICK_W = TARGETS > 1 ? $clog2(TARGETS) : 1;
    localparam int PTR_W = $clog2(FIFO_DEPTH);
    localparam int COUNT_W = $clog2(FIFO_DEPTH + 1);
    localparam logic [31:0] ALL_TARGETS = 32'hffffffff >> (32 - TARGETS);

    // SEND is protocol DATA (opcode 2). ACK credits UART emission; loader
    // replies establish image receipt and COMMIT attests host-validated success.
    localparam logic [7:0] INFO=1, SEND=2, LOAD=3, COMMIT=4, RESTART=6;
    localparam logic [7:0] ACK=8'h80, NACK=8'h81, BYTES=8'h82, FAULT=8'h83;

    initial begin
        if (TARGETS < 1 || TARGETS > 32 || MAX_PAYLOAD < 9 || MAX_PAYLOAD > 64) begin
            $fatal(1, "Invalid UART bridge protocol shape");
        end

        if (FIFO_DEPTH < 2 || (FIFO_DEPTH & (FIFO_DEPTH-1)) != 0) begin
            $fatal(1, "UART bridge FIFO depth must be a power of two");
        end
    end

    // One byte of CRC16-CCITT-FALSE: polynomial 0x1021, MSB first; callers
    // start from 0xffff.
    function automatic logic [15:0] crc_byte(input logic [15:0] previous, input logic [7:0] value);
        logic [15:0] c;
        c = previous ^ {value, 8'b0};
        for (int bit_index=0; bit_index<8; bit_index++) begin
            c = c[15] ? (c << 1) ^ 16'h1021 : c << 1;
        end

        return c;
    endfunction

    logic host_valid;
    logic host_error;
    logic host_ready;
    logic host_send;
    logic [7:0] host_data;
    logic [7:0] host_out;
    logic [TARGETS-1:0] receive_valid;
    logic [TARGETS-1:0] receive_error;
    logic [TARGETS-1:0] send_ready;
    logic [TARGETS-1:0] send_valid;
    logic [7:0] receive_data [TARGETS];
    logic [7:0] send_data;
    prism_uart_byte #(.DIVIDER(DIVIDER)) host_uart (
        .clk(clk), .n_rst(n_rst), .rx(host_rx), .tx(host_tx),
        .tx_valid(host_send), .tx_data(host_out), .tx_ready(host_ready),
        .rx_valid(host_valid), .rx_error(host_error), .rx_data(host_data));
    for (genvar i=0; i<TARGETS; i++) begin : endpoints
        prism_uart_byte #(.DIVIDER(DIVIDER)) endpoint (
            .clk(clk), .n_rst(n_rst && !target_reset[i]), .rx(target_tx[i]), .tx(target_rx[i]),
            .tx_valid(send_valid[i]), .tx_data(send_data), .tx_ready(send_ready[i]),
            .rx_valid(receive_valid[i]), .rx_error(receive_error[i]), .rx_data(receive_data[i]));
    end

    // The trailing two bytes are excluded from the rolling CRC by a two-byte
    // delay. Nothing downstream observes a packet before the closing flag.
    logic [7:0] packet [RAW_LIMIT];
    integer packet_count;
    integer packet_timer;
    logic collecting;
    logic escaped;
    logic too_long;
    logic packet_ready; // one-cycle event for a complete CRC-checked packet
    logic packet_bad; // one-cycle framing/CRC/timeout rejection event
    logic [15:0] packet_crc;
    logic [7:0] decoded;
    assign decoded = escaped ? host_data ^ 8'h20 : host_data;

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            packet_count<=0;
            packet_timer<=0;
            collecting<=0;
            escaped<=0;
            too_long<=0;
            packet_crc<=16'hffff;
            packet_ready<=0;
            packet_bad<=0;
        end
        else begin
            packet_ready<=0;
            packet_bad<=0;

            if (host_error) begin
                collecting<=0;
                packet_count<=0;
                escaped<=0;
                packet_bad<=1;
            end
            else if (host_valid) begin
                packet_timer<=0;
                // 0x7e closes the current frame and opens the next. A closed
                // frame is accepted only unescaped, within RAW_LIMIT, with the
                // header length (bytes 6-7) matching and a matching CRC.
                if (host_data == 8'h7e) begin
                    if (collecting && (packet_count!=0 || too_long || escaped)) begin
                        if (!escaped && !too_long && packet_count>=10 &&
                            int'({packet[7],packet[6]})<=MAX_PAYLOAD &&
                            packet_count==10+int'({packet[7],packet[6]}) &&
                            packet_crc=={packet[packet_count-1],packet[packet_count-2]}) begin
                            packet_ready<=1;
                        end
                        else begin
                            packet_bad<=1;
                        end
                    end

                    collecting<=1;
                    packet_count<=0;
                    escaped<=0;
                    too_long<=0;
                    packet_crc<=16'hffff;
                end
                else if (collecting) begin
                    if (!escaped && host_data==8'h7d) begin
                        escaped<=1;
                    end
                    else begin
                        escaped<=0;
                        if (packet_count<RAW_LIMIT) begin
                            packet[packet_count]<=decoded;
                            if (packet_count>=2) begin
                                packet_crc<=crc_byte(packet_crc,packet[packet_count-2]);
                            end

                            packet_count<=packet_count+1;
                        end
                        else begin
                            too_long<=1;
                        end
                    end
                end
            end
            // A started frame that receives no byte for FRAME_TIMEOUT cycles is
            // dropped and rejected; a byte on the last of those cycles is in
            // time. Flags between frames never time out.
            else if (collecting && (packet_count!=0 || escaped || too_long)) begin
                if (packet_timer == FRAME_TIMEOUT-1) begin
                    collecting<=0;
                    packet_count<=0;
                    packet_bad<=1;
                    escaped<=0;
                end
                else begin
                    packet_timer<=packet_timer+1;
                end
            end
        end
    end

    logic [TARGETS-1:0] valid_clear;
    logic [TARGETS-1:0] valid_set;

    // LOAD clears selected validity before reset/replacement; COMMIT sets it.
    // These bits survive n_rst/CPU_RESETN so committed applications restart.
    // The platform supplies cold_n_rst at configuration to discard all validity.
    // A simultaneous set wins over clear.
    always_ff @(posedge clk or negedge cold_n_rst) begin
        if (!cold_n_rst) begin
            application_valid<='0;
        end
        else begin
            application_valid <= (application_valid & ~valid_clear) | valid_set;
        end
    end

    logic [7:0] fifo_head [TARGETS];
    logic [PTR_W-1:0] write_pointer [TARGETS];
    logic [PTR_W-1:0] read_pointer [TARGETS];
    logic [COUNT_W-1:0] fifo_count [TARGETS];
    logic [TARGETS-1:0] fifo_pop;
    logic [TARGETS-1:0] fifo_overflow;
    logic [TARGETS-1:0] clear_fifo;
    for (genvar i=0; i<TARGETS; i++) begin : response_queues
        wire pop = fifo_pop[i] && fifo_count[i]!=0;
        wire push = receive_valid[i] && (int'(fifo_count[i])<FIFO_DEPTH || pop);
        assign fifo_overflow[i] = receive_valid[i] && !push && !target_reset[i];

        // Resetting the pointers discards queued bytes, so storage needs no reset.
        lut_ram #(
            .WIDTH(8),
            .ADDRESS_WIDTH(PTR_W)
        ) storage (
            .clk(clk),
            .write_enable(n_rst && !target_reset[i] && !clear_fifo[i] && push),
            .write_address(write_pointer[i]),
            .write_data(receive_data[i]),
            .read_address(read_pointer[i]),
            .read_data(fifo_head[i])
        );

        always_ff @(posedge clk or negedge n_rst) begin
            if (!n_rst) begin
                write_pointer[i]<=0;
                read_pointer[i]<=0;
                fifo_count[i]<=0;
            end
            else if (target_reset[i] || clear_fifo[i]) begin
                write_pointer[i]<=0;
                read_pointer[i]<=0;
                fifo_count[i]<=0;
            end
            else begin
                if (push) begin
                    write_pointer[i]<=write_pointer[i]+1'b1;
                end

                if (pop) begin
                    read_pointer[i]<=read_pointer[i]+1'b1;
                end

                case ({push,pop})
                    2'b10: begin
                        fifo_count[i]<=fifo_count[i]+1'b1;
                    end

                    2'b01: begin
                        fifo_count[i]<=fifo_count[i]-1'b1;
                    end

                    default: begin
                        ;
                    end
                endcase
            end
        end
    end

    logic control_pending;
    logic [7:0] control_opcode;
    logic [7:0] control_sequence;
    logic [7:0] control_payload [9];
    logic [31:0] control_mask;
    integer control_length;

    // Queue one ACK (status 0) or NACK reply. Status values sent here and in
    // FAULT packets (names in scripts/uart_bridge.py): 1 rejected frame
    // (framing, length, CRC, timeout or host UART error), 3 invalid command,
    // mask or length, 4 RESTART of an uncommitted target, 5 return-queue
    // overflow, 6 UART framing error, 8 busy. An INFO reply carries 9 bytes:
    // status, protocol version 1, TARGETS, MAX_PAYLOAD, 0, then the
    // application_valid mask little-endian.
    task automatic reply(input logic [7:0] sequence_id, input logic [31:0] mask,
            input logic [7:0] status, input logic information);
        control_pending<=1;
        control_opcode<=status==0 ? ACK:NACK;
        control_sequence<=sequence_id;
        control_mask<=mask;
        control_length<=information ? 9:1;
        control_payload[0]<=status;
        if (information) begin
            control_payload[1]<=1;
            control_payload[2]<=8'(TARGETS);
            control_payload[3]<=8'(MAX_PAYLOAD);
            control_payload[4]<=0;
            for (int b=0;b<4;b++) begin
                control_payload[5+b]<=8'(32'(application_valid)>>(8*b));
            end
        end
    endtask

    // OUT_IDLE arbitrates control reply, fault, then round-robin FIFO chunk.
    // FLAG opens a frame, PREPARE captures a byte, BODY/ESCAPE serialize it,
    // END closes the frame. The chosen source owns the whole bounded packet.
    typedef enum logic [2:0] {OUT_IDLE, OUT_FLAG, OUT_PREPARE, OUT_BODY, OUT_ESCAPE, OUT_END} out_state_t;
    out_state_t out_state;
    logic [7:0] frame_opcode;
    logic [7:0] frame_sequence;
    logic [7:0] frame_control [9];
    logic [31:0] frame_mask;
    integer frame_length;
    integer frame_position; // decoded-byte index, including header and CRC
    integer frame_source;
    integer round_robin; // first return queue considered for the next packet
    logic [15:0] frame_crc;
    logic [7:0] raw_byte;
    logic [7:0] body_byte;
    logic raw_consumed;
    logic [TARGETS-1:0] overflow_pending;
    logic [TARGETS-1:0] framing_pending;
    logic [TARGETS-1:0] take_overflow;
    logic [TARGETS-1:0] take_framing;
    logic host_fault_pending;
    logic take_host_fault;
    integer chosen;
    logic [5:0] candidate; // round_robin + offset, below 2*TARGETS before the wrap

    always_comb begin
        // Descending scan makes the last hit the first nonempty queue at or
        // after round_robin, wrapping around the target array. The wrap subtracts,
        // because a remainder by a count that is not a power of two needs a divider.
        chosen=-1;
        for (int offset=TARGETS-1;offset>=0;offset--) begin
            candidate=6'(round_robin)+6'(offset);
            if (candidate>=6'(TARGETS)) begin
                candidate=candidate-6'(TARGETS);
            end
            if (fifo_count[PICK_W'(candidate)]!=0 &&
                !target_reset[PICK_W'(candidate)]) begin
                chosen=32'(candidate);
            end
        end

        // Decoded wire header, source payload and little-endian CRC trailer.
        raw_byte=0;
        case (frame_position)
            0: begin
                raw_byte=frame_opcode;
            end

            1: begin
                raw_byte=frame_sequence;
            end

            2,3,4,5: begin
                raw_byte=8'(frame_mask>>(8*(frame_position-2)));
            end

            6: begin
                raw_byte=8'(frame_length);
            end

            7: begin
                raw_byte=0;
            end

            default: begin
                if (frame_position<8+frame_length) begin
                    raw_byte=frame_opcode==BYTES ? fifo_head[frame_source] : frame_control[frame_position-8];
                end
                else if (frame_position==8+frame_length) begin
                    raw_byte=frame_crc[7:0];
                end
                else begin
                    raw_byte=frame_crc[15:8];
                end
            end
        endcase
        host_send=out_state==OUT_FLAG || out_state==OUT_BODY || out_state==OUT_ESCAPE || out_state==OUT_END;
        case (out_state)
            OUT_FLAG,OUT_END: begin
                host_out=8'h7e;
            end

            OUT_ESCAPE: begin
                host_out=body_byte^8'h20;
            end

            default: begin
                host_out=(body_byte==8'h7e || body_byte==8'h7d) ? 8'h7d:body_byte;
            end
        endcase

        // Pop a response FIFO byte only after its complete escaped encoding
        // has been accepted by the host serializer.
        raw_consumed=host_send && host_ready &&
            (out_state==OUT_ESCAPE || (out_state==OUT_BODY && body_byte!=8'h7e && body_byte!=8'h7d));
        fifo_pop='0;
        if (raw_consumed && frame_opcode==BYTES && frame_position>=8 && frame_position<8+frame_length) begin
            fifo_pop[frame_source]=1;
        end
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            overflow_pending<='0;
            framing_pending<='0;
            host_fault_pending<=0;
        end
        else begin
            // New events survive a simultaneous take; selected queue clear
            // wins over both. Fault packets acknowledge the retained flags.
            overflow_pending<=((overflow_pending & ~take_overflow) | fifo_overflow) & ~clear_fifo;
            framing_pending<=((framing_pending & ~take_framing) | receive_error) & ~clear_fifo;
            host_fault_pending<=(host_fault_pending && !take_host_fault) || host_error;
        end
    end

    // CMD_IDLE accepts a validated command. SEND launches one byte into all
    // selected serializers together; DRAIN waits for every final stop bit
    // before advancing or ACKing. RESET_WAIT waits for the return framer to idle,
    // RESET holds selected resets for RESET_CYCLES, BOOT waits BOOT_DELAY.
    typedef enum logic [2:0] {CMD_IDLE, CMD_SEND, CMD_DRAIN, CMD_RESET_WAIT, CMD_RESET, CMD_BOOT} cmd_state_t;
    cmd_state_t cmd_state;
    logic [7:0] send_buffer [MAX_PAYLOAD];
    logic [TARGETS-1:0] send_mask; // owns the buffered broadcast chunk or selected reset
    logic [7:0] command_sequence;
    logic [31:0] command_mask;
    integer send_position;
    integer send_length;
    integer command_timer;
    logic all_ready;
    logic [31:0] request_mask;
    logic [15:0] request_length;
    assign request_mask={packet[5],packet[4],packet[3],packet[2]};
    assign request_length={packet[7],packet[6]};
    assign all_ready=(send_ready & send_mask)==send_mask;

    always_comb begin
        send_valid='0;
        if (cmd_state==CMD_SEND && all_ready) begin
            send_valid=send_mask;
        end

        send_data=send_buffer[send_position];
    end

    // Command and packet-output ownership share this process so a pending
    // control reply cannot be overwritten by two independent state machines.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            control_pending<=0;
            control_length<=0;
            control_opcode<=ACK;
            control_sequence<=0;
            control_mask<=0;
            out_state<=OUT_IDLE;
            frame_opcode<=0;
            frame_sequence<=0;
            frame_mask<=0;
            frame_length<=0;
            frame_position<=0;
            frame_source<=0;
            round_robin<=0;
            frame_crc<=16'hffff;
            body_byte<=0;
            take_overflow<='0;
            take_framing<='0;
            take_host_fault<=0;
            cmd_state<=CMD_IDLE;
            command_timer<=0;
            send_mask<='0;
            command_sequence<=0;
            command_mask<=0;
            send_position<=0;
            send_length<=0;
            target_reset<='0;
            valid_clear<='0;
            valid_set<='0;
            clear_fifo<='0;
        end
        else begin
            valid_clear<='0;
            valid_set<='0;
            clear_fifo<='0;
            take_overflow<='0;
            take_framing<='0;
            take_host_fault<=0;
            case (out_state)
                OUT_IDLE: begin
                    frame_position<=0;
                    frame_crc<=16'hffff;

                    // A pending reply wins at packet boundaries; faults then
                    // precede console data. No packet is preempted mid-frame.
                    if (control_pending) begin
                        frame_opcode<=control_opcode;
                        frame_sequence<=control_sequence;
                        frame_mask<=control_mask;
                        frame_length<=control_length;
                        for (int b=0;b<9;b++) begin
                            frame_control[b]<=control_payload[b];
                        end

                        control_pending<=0;
                        out_state<=OUT_FLAG;
                    end
                    else if (|overflow_pending || |framing_pending || host_fault_pending) begin
                        // One FAULT per turn: overflow (status 5), then target
                        // framing (6), then host framing (6, mask 0). Each takes
                        // every pending bit of its kind.
                        frame_opcode<=FAULT;
                        frame_sequence<=0;
                        frame_length<=1;
                        if (|overflow_pending) begin
                            frame_mask<=32'(overflow_pending);
                            frame_control[0]<=5;
                            take_overflow<=overflow_pending;
                        end
                        else if (|framing_pending) begin
                            frame_mask<=32'(framing_pending);
                            frame_control[0]<=6;
                            take_framing<=framing_pending;
                        end
                        else begin
                            frame_mask<=0;
                            frame_control[0]<=6;
                            take_host_fault<=1;
                        end

                        out_state<=OUT_FLAG;
                    end
                    else if (chosen>=0 && cmd_state!=CMD_RESET_WAIT) begin
                        frame_opcode<=BYTES;
                        frame_sequence<=0;
                        frame_source<=chosen;
                        frame_mask<=32'b1<<chosen;
                        frame_length<=int'(fifo_count[chosen])>MAX_PAYLOAD ? MAX_PAYLOAD:int'(fifo_count[chosen]);
                        round_robin<=chosen==TARGETS-1 ? 0:chosen+1;
                        out_state<=OUT_FLAG;
                    end
                end

                OUT_FLAG: begin
                    if (host_ready) begin
                        out_state<=OUT_PREPARE;
                    end
                end

                // Register the selected FIFO byte before escape/CRC/ownership
                // logic, keeping RAM addressing out of the credit/count path.
                OUT_PREPARE: begin
                    body_byte<=raw_byte;
                    out_state<=OUT_BODY;
                end

                // A byte needing an escape sends 0x7d here and its XOR-0x20
                // form in OUT_ESCAPE. Any other byte leaves through
                // raw_consumed below.
                OUT_BODY: begin
                    if (host_ready && (body_byte==8'h7e || body_byte==8'h7d)) begin
                        out_state<=OUT_ESCAPE;
                    end
                end

                // Left only through raw_consumed below.
                OUT_ESCAPE: begin
                    ;
                end

                OUT_END: begin
                    if (host_ready) begin
                        out_state<=OUT_IDLE;
                    end
                end

                default: begin
                    out_state<=OUT_IDLE;
                end
            endcase

            // Accepting the final encoded byte overrides OUT_BODY/OUT_ESCAPE;
            // update CRC only over header/payload, excluding the CRC trailer.
            if (raw_consumed) begin
                if (frame_position<8+frame_length) begin
                    frame_crc<=crc_byte(frame_crc,body_byte);
                end

                frame_position<=frame_position+1;
                out_state<=frame_position==9+frame_length ? OUT_END:OUT_PREPARE;
            end

            case (cmd_state)
                CMD_SEND: begin
                    if (all_ready) begin
                        cmd_state<=CMD_DRAIN;
                    end
                end

                CMD_DRAIN: begin
                    if (all_ready) begin
                        if (send_position+1==send_length) begin
                            cmd_state<=CMD_IDLE;
                            reply(command_sequence,command_mask,0,0);
                        end
                        else begin
                            send_position<=send_position+1;
                            cmd_state<=CMD_SEND;
                        end
                    end
                end

                CMD_RESET_WAIT: begin
                    if (out_state==OUT_IDLE) begin
                        target_reset<=send_mask;
                        clear_fifo<=send_mask;
                        command_timer<=0;
                        cmd_state<=CMD_RESET;
                    end
                end

                CMD_RESET: begin
                    if (command_timer==RESET_CYCLES-1) begin
                        target_reset<='0;
                        command_timer<=0;
                        cmd_state<=CMD_BOOT;
                    end
                    else begin
                        command_timer<=command_timer+1;
                    end
                end

                CMD_BOOT: begin
                    if (command_timer==BOOT_DELAY-1) begin
                        command_timer<=0;
                        cmd_state<=CMD_IDLE;
                        reply(command_sequence,command_mask,0,0);
                    end
                    else begin
                        command_timer<=command_timer+1;
                    end
                end

                default: begin
                    ;
                end
            endcase

            // A rejected frame gets NACK status 1 with sequence and mask zero,
            // unless a reply is already pending. The command decode below
            // comes later, so its reply overrides any reply queued above on
            // the same edge.
            if (packet_bad && !control_pending) begin
                reply(0,0,1,0);
            end

            if (packet_ready) begin
                if (control_pending) begin
                    // The host must wait for its reply before sending another
                    // command; a credit violation replaces the pending reply
                    // with NACK status 8.
                    reply(packet[1],request_mask,8,0);
                end
                else if (packet[0]==INFO && request_mask==0 && request_length==0) begin
                    reply(packet[1],0,0,1);
                end
                else if (cmd_state!=CMD_IDLE) begin
                    reply(packet[1],request_mask,8,0);
                end
                else if (request_mask==0 || (request_mask & ~ALL_TARGETS)!=0 ||
                    (packet[0]!=SEND && request_length!=0)) begin
                    reply(packet[1],request_mask,3,0);
                end
                else begin
                    case (packet[0])
                        SEND: begin
                            if (request_length==0) begin
                                reply(packet[1],request_mask,3,0);
                            end
                            else begin
                                for (int b=0;b<MAX_PAYLOAD;b++) begin
                                    send_buffer[b]<=packet[8+b];
                                end

                                send_mask<=TARGETS'(request_mask);
                                send_length<=int'(request_length);
                                send_position<=0;
                                command_sequence<=packet[1];
                                command_mask<=request_mask;
                                cmd_state<=CMD_SEND;
                            end
                        end

                        LOAD,RESTART: begin
                            if (packet[0]==RESTART && (TARGETS'(request_mask)&application_valid)!=TARGETS'(request_mask)) begin
                                reply(packet[1],request_mask,4,0);
                            end
                            else begin
                                if (packet[0]==LOAD) begin
                                    valid_clear<=TARGETS'(request_mask);
                                end

                                send_mask<=TARGETS'(request_mask);
                                command_sequence<=packet[1];
                                command_mask<=request_mask;
                                cmd_state<=CMD_RESET_WAIT;
                            end
                        end

                        COMMIT: begin
                            valid_set<=TARGETS'(request_mask);
                            reply(packet[1],request_mask,0,0);
                        end

                        default: begin
                            reply(packet[1],request_mask,3,0);
                        end
                    endcase
                end
            end
        end
    end
endmodule
