`timescale 1ns/1ps

// prism_uart_bridge with two targets on a 100-MHz clock with active-low
// transport and cold resets. uart_bridge_driver.svh drives the host pins; two
// pin-level target models record received bytes and reset pulses and send
// target bytes. Parameters: 16-clock bits, 16-byte payloads, eight-entry return
// FIFOs, a 32-cycle reset pulse, a 128-cycle boot delay and a 20000-cycle frame
// timeout. Checks DATA selection and broadcast, escaping, drain credit,
// acceptance of a slow frame whose every interbyte gap is below the timeout,
// one reply to a frame whose closing flag arrives at the timeout,
// malformed frames and commands, reset recovery, return ordering and
// arbitration, sequence 0 on events that follow a numbered DATA command,
// overflow and framing FAULTs including coincident host and target framing
// errors, and INFO/LOAD/COMMIT/RESTART with the retained application_valid
// sideband. The default_burst case checks 1500 escaped bytes at the default
// queue and payload sizes. The five_targets case checks contended return
// queues across wrap and target reset. Target CPU entry belongs to the system bench.
// Run: make sim source/system/uart_bridge/component.toml BENCH=prism_uart_bridge_tb
module prism_uart_bridge_tb;
    localparam int UART_DIVIDER=16; // clk edges per bit; the board build uses 868
    localparam int PAYLOAD_LIMIT=16; // short chunks expose packet-boundary arbitration
    localparam int FRAME_IDLE_LIMIT=20000; // FRAME_TIMEOUT, clk edges
    // Idle line time between slow-frame wire bytes: four 10-bit characters
    // below the limit, so even the byte-to-byte interval stays below it.
    localparam int SLOW_GAP=FRAME_IDLE_LIMIT-4*10*UART_DIVIDER;
    logic clk=0;
    logic n_rst=0;
    logic cold_n_rst=0;
    logic host_rx=1;
    wire host_tx;
    logic [1:0] target_tx=2'b11;
    wire [1:0] target_rx;
    wire [1:0] target_reset;
    wire [1:0] application_valid;
    always #5 clk=~clk;
    prism_uart_bridge #(.TARGETS(2),.DIVIDER(UART_DIVIDER),.MAX_PAYLOAD(PAYLOAD_LIMIT),
        .FIFO_DEPTH(8),.RESET_CYCLES(32),.BOOT_DELAY(128),.FRAME_TIMEOUT(FRAME_IDLE_LIMIT)) dut(
        .clk(clk),.n_rst(n_rst),.cold_n_rst(cold_n_rst),.host_rx(host_rx),.host_tx(host_tx),
        .target_tx(target_tx),.target_rx(target_rx),.target_reset(target_reset),
        .application_valid(application_valid));

    `include "uart_bridge_driver.svh"
    `include "prism_uart_bridge_tb_default_burst.svh"
    `include "prism_uart_bridge_tb_five_targets.svh"

    byte unsigned target_bytes0[$];
    byte unsigned target_bytes1[$];
    byte unsigned source_bytes0[$];
    byte unsigned source_bytes1[$];
    logic [31:0] source_tags[$];
    int reset_count0=0;
    int reset_count1=0;
    int source_packets0=0;
    int source_packets1=0;
    int overflow_events=0;
    int framing_events=0;
    int host_framing_events=0; // FAULT status 6 with mask 0
    int target1_framing_events=0; // FAULT status 6 naming target 1
    logic [31:0] overflow_masks=0;
    logic [31:0] framing_masks=0;
    time target_stop_end[2];
    time first_response_start=0;
    bit watch_response=0;
    always @(posedge target_reset[0]) begin
        reset_count0++;
    end
    always @(posedge target_reset[1]) begin
        reset_count1++;
    end
    always @(negedge host_tx) begin
        if (watch_response && first_response_start==0) begin
            first_response_start=$time;
        end
    end

    // Target receivers sample target_rx like the host decoder, discard frames
    // overlapping a reset, and record when each accepted stop bit ends.
    for (genvar channel=0;channel<2;channel++) begin : target_receivers
        initial forever begin
            byte unsigned value;
            bit active;
            @(negedge target_rx[channel]);
            active=n_rst && !target_reset[channel];
            repeat (UART_DIVIDER+UART_DIVIDER/2) begin
                @(negedge clk);
                if (!n_rst || target_reset[channel]) begin
                    active=0;
                end
            end
            for (int i=0;i<8;i++) begin
                value[i]=target_rx[channel];
                repeat (UART_DIVIDER) begin
                    @(negedge clk);
                    if (!n_rst || target_reset[channel]) begin
                        active=0;
                    end
                end
            end
            if (active) begin
                if (!target_rx[channel]) begin
                    $fatal(1,"target %0d stop bit malformed",channel);
                end
                if (channel==0) begin
                    target_bytes0.push_back(value);
                end
                else begin
                    target_bytes1.push_back(value);
                end
                repeat (UART_DIVIDER/2) begin
                    @(negedge clk);
                end

                target_stop_end[channel]=$time;
            end
        end
    end

    task automatic target_send_byte(input int channel,
        input byte unsigned value,
        input bit bad_stop=0);
        @(negedge clk);
        target_tx[channel]=0;
        repeat (UART_DIVIDER) begin
            @(negedge clk);
        end

        for (int i=0;i<8;i++) begin
            target_tx[channel]=value[i];
            repeat (UART_DIVIDER) begin
                @(negedge clk);
            end
        end
        target_tx[channel]=!bad_stop;
        repeat (UART_DIVIDER) begin
            @(negedge clk);
        end

        target_tx[channel]=1;
    endtask

    // Host opcodes: 1 INFO, 2 DATA, 3 LOAD, 4 COMMIT, 6 RESTART; 5 is unassigned.
    // Bridge opcodes: 0x80 ACK, 0x81 NACK, 0x82 source DATA, 0x83 FAULT.
    // NACK status: 1 rejected frame (sequence and mask 0), 3 invalid command,
    // mask or length, 4 RESTART of an uncommitted target. FAULT status 5 is
    // return-FIFO overflow and 6 a UART framing error; source masks are one-hot.
    task automatic observe_event(input byte unsigned opcode,
        input byte unsigned sequence_id,
        input logic [31:0] mask,
        input byte unsigned payload[$]);
        if (sequence_id!=0) begin
            $fatal(1,"unsolicited event has nonzero sequence");
        end
        if (opcode==8'h82) begin
            if (payload.size()==0 || (mask!=1 && mask!=2)) begin
                $fatal(1,"untagged/empty source packet");
            end
            source_tags.push_back(mask);
            if (mask==1) begin
                source_packets0++;
                foreach (payload[i]) begin
                    source_bytes0.push_back(payload[i]);
                end
            end
            else begin
                source_packets1++;
                foreach (payload[i]) begin
                    source_bytes1.push_back(payload[i]);
                end
            end
        end
        else begin
            if (opcode==8'h83) begin
                if (payload.size()!=1) begin
                    $fatal(1,"fault packet length");
                end
                if (payload[0]==5) begin
                    overflow_events++;
                    overflow_masks|=mask;
                end
                else begin
                    if (payload[0]==6) begin
                        framing_events++;
                        framing_masks|=mask;
                        if (mask==0) begin
                            host_framing_events++;
                        end

                        if (mask[1]) begin
                            target1_framing_events++;
                        end
                    end
                    else begin
                        $fatal(1,"unrecognized UART fault %x",payload[0]);
                    end
                end
            end
            else begin
                $fatal(1,"unexpected asynchronous packet %x",opcode);
            end
        end
    endtask

    task automatic expect_reply(input byte unsigned sequence_id,
        input logic [31:0] expected_mask,
        input byte unsigned status,
        input bit information=0,
        input logic [31:0] valid_mask=0);
        // Source DATA and FAULT events arriving before the reply are recorded.
        byte unsigned opcode;
        byte unsigned got_sequence;
        byte unsigned payload[$];
        logic [31:0] mask;
        bit done=0;
        while (!done) begin
            bridge_read_frame(opcode,got_sequence,mask,payload);
            if (opcode==8'h82 || opcode==8'h83) begin
                observe_event(opcode,got_sequence,mask,payload);
            end
            else begin
                if (opcode!=(status==0 ? 8'h80:8'h81) || got_sequence!=sequence_id || mask!=expected_mask) begin
                    $fatal(1,"reply mismatch opcode=%x seq=%x mask=%x expected seq=%x mask=%x",opcode,got_sequence,mask,sequence_id,expected_mask);
                end
                if (payload.size()!=(information ? 9:1) || payload[0]!=status) begin
                    $fatal(1,"reply status/length mismatch");
                end
                // INFO body: status, protocol version 1, TARGETS, MAX_PAYLOAD, 0,
                // then the application_valid mask little-endian.
                if (information && (payload[1]!=1 || payload[2]!=2 || payload[3]!=8'(PAYLOAD_LIMIT) || payload[4]!=0 ||
                    {payload[8],payload[7],payload[6],payload[5]}!=valid_mask)) begin
                    $fatal(1,"INFO shape or retained-valid mask mismatch");
                end
                if (information && application_valid!=2'(valid_mask)) begin
                    $fatal(1,"hardware validity sideband disagrees with INFO");
                end
                done=1;
            end
        end
    endtask

    task automatic command(input byte unsigned opcode,
        input byte unsigned sequence_id,
        input logic [31:0] mask,
        input byte unsigned payload[$],
        input byte unsigned status=0);
        bridge_send_frame(opcode,sequence_id,mask,payload);
        expect_reply(sequence_id,mask,status);
    endtask

    task automatic information(input byte unsigned sequence_id,
        input logic [31:0] valid_mask);
        byte unsigned empty[$];
        bridge_send_frame(1,sequence_id,0,empty);
        expect_reply(sequence_id,0,0,1,valid_mask);
    endtask

    task automatic assert_target_bytes(input byte unsigned expected0[$],
        input byte unsigned expected1[$]);
        if (target_bytes0.size()!=expected0.size() || target_bytes1.size()!=expected1.size()) begin
            $fatal(1,"destination byte count got %0d/%0d expected %0d/%0d",target_bytes0.size(),target_bytes1.size(),expected0.size(),expected1.size());
        end
        foreach (expected0[i]) begin
            if (target_bytes0[i]!=expected0[i]) begin
                $fatal(1,"target0 byte %0d",i);
            end
        end

        foreach (expected1[i]) begin
            if (target_bytes1[i]!=expected1[i]) begin
                $fatal(1,"target1 byte %0d",i);
            end
        end

        target_bytes0.delete();
        target_bytes1.delete();
    endtask

    task automatic await_source_counts(input int count0,
        input int count1);
        byte unsigned opcode;
        byte unsigned sequence_id;
        byte unsigned payload[$];
        logic [31:0] mask;
        while (source_bytes0.size()<count0 || source_bytes1.size()<count1) begin
            bridge_read_frame(opcode,sequence_id,mask,payload);
            observe_event(opcode,sequence_id,mask,payload);
        end
    endtask

    task automatic drain_events;
        byte unsigned opcode;
        byte unsigned sequence_id;
        byte unsigned payload[$];
        logic [31:0] mask;
        while (bridge_wire_bytes.size()!=0) begin
            bridge_read_frame(opcode,sequence_id,mask,payload);
            observe_event(opcode,sequence_id,mask,payload);
        end
    endtask

    // Sends one well-formed frame with SLOW_GAP idle clocks before every wire
    // byte after the opening flag, including between an escape and its byte.
    task automatic send_slow_frame(input byte unsigned opcode,
        input byte unsigned sequence_id,
        input logic [31:0] mask,
        input byte unsigned payload[$]);
        byte unsigned raw[$];
        byte unsigned encoded[$];
        logic [15:0] crc;
        raw.delete();
        encoded.delete();
        raw.push_back(opcode);
        raw.push_back(sequence_id);
        for (int i=0;i<4;i++) begin
            raw.push_back(8'(mask>>(8*i)));
        end

        raw.push_back(8'(payload.size()));
        raw.push_back(8'(payload.size()>>8));
        foreach (payload[i]) begin
            raw.push_back(payload[i]);
        end

        crc=16'hffff;
        foreach (raw[i]) begin
            crc=bridge_crc_byte(crc,raw[i]);
        end

        raw.push_back(crc[7:0]);
        raw.push_back(crc[15:8]);
        foreach (raw[i]) begin
            if (raw[i]==8'h7e || raw[i]==8'h7d) begin
                encoded.push_back(8'h7d);
                encoded.push_back(raw[i]^8'h20);
            end
            else begin
                encoded.push_back(raw[i]);
            end
        end

        encoded.push_back(8'h7e);
        bridge_send_wire_byte(8'h7e);
        foreach (encoded[i]) begin
            repeat (SLOW_GAP) begin
                @(negedge clk);
            end

            bridge_send_wire_byte(encoded[i]);
        end
    endtask

    // Sweeps the closing flag of a one-byte DATA frame across the idle limit,
    // one clock per trial. Each frame is either executed and ACKed or dropped
    // and NACKed; the INFO that follows finds any second reply.
    task automatic closing_flag_at_timeout;
        byte unsigned raw[$];
        byte unsigned payload[$];
        byte unsigned empty[$];
        byte unsigned opcode;
        byte unsigned sequence_id;
        logic [31:0] mask;
        logic [15:0] crc;
        int accepted=0;
        int rejected=0;
        for (int offset=-8;offset<=8;offset++) begin
            // DATA, sequence 0x51, target 0, one payload byte 0x5a.
            raw='{8'h02,8'h51,8'h01,8'h00,8'h00,8'h00,8'h01,8'h00,8'h5a};
            crc=16'hffff;
            foreach (raw[i]) begin
                crc=bridge_crc_byte(crc,raw[i]);
            end

            raw.push_back(crc[7:0]);
            raw.push_back(crc[15:8]);
            bridge_send_wire_byte(8'h7e);
            foreach (raw[i]) begin
                bridge_send_escaped(raw[i]);
            end

            // One 10-bit character separates the two bytes' completion.
            repeat (FRAME_IDLE_LIMIT-10*UART_DIVIDER+offset) begin
                @(negedge clk);
            end

            bridge_send_wire_byte(8'h7e);
            bridge_read_frame(opcode,sequence_id,mask,payload);
            if (opcode==8'h80 && sequence_id==8'h51) begin
                accepted++;
                payload='{8'h5a};
                assert_target_bytes(payload,empty);
            end
            else begin
                if (opcode!=8'h81 || sequence_id!=0 || payload[0]!=1) begin
                    $fatal(1,"timeout reply opcode=%x seq=%x",opcode,sequence_id);
                end
                rejected++;
            end
            information(8'h52,0);
            assert_target_bytes(empty,empty);
        end

        if (accepted==0 || rejected==0) begin
            $fatal(1,"closing flag sweep missed the idle limit: accepted=%0d rejected=%0d",accepted,rejected);
        end
        $display("PASS one reply for a closing flag at the idle limit");
    endtask

    task automatic transport_reset(input bit cold=0);
        @(negedge clk);
        n_rst=0;
        host_rx=1;
        target_tx=2'b11;
        if (cold) begin
            cold_n_rst=0;
        end
        repeat (32) begin
            @(negedge clk);
        end

        if (cold) begin
            cold_n_rst=1;
        end
        n_rst=1;
        // Let a host_tx frame cut by the reset finish decoding, then discard
        // everything decoded so far.
        repeat (2000) begin
            @(negedge clk);
        end

        bridge_wire_bytes.delete();
    endtask

    initial begin
        byte unsigned empty[$];
        byte unsigned payload[$];
        byte unsigned raw[$];
        byte unsigned expected0[$];
        byte unsigned expected1[$];
        logic [15:0] crc;
        int resets0;
        int resets1;
        int frames_before;
        transport_reset(1);
        information(1,0);

        // One physical host chunk is independently serialized to both targets.
        // Escaped flags, escape bytes and zeroes must survive exactly once.
        payload='{8'h00,8'h7e,8'h7d,8'hff,8'h50,8'h52};
        first_response_start=0;
        watch_response=1;
        command(2,2,3,payload);
        watch_response=0;
        assert_target_bytes(payload,payload);
        if (first_response_start<target_stop_end[0] || first_response_start<target_stop_end[1]) begin
            $fatal(1,"DATA credited before final destination stop bit");
        end
        payload='{8'h91,8'h92};
        command(2,3,1,payload);
        assert_target_bytes(payload,empty);
        payload='{8'h43};
        command(2,4,2,payload);
        assert_target_bytes(empty,payload);
        $display("PASS broadcast and independent DATA, escaping and drain credit");

        // Each malformed command is rejected before any target byte or reset:
        // bad CRC, mask 4 (no target 2), mask 0, empty DATA, LOAD with a
        // payload, a 17-byte payload over PAYLOAD_LIMIT, and opcode 5.
        resets0=reset_count0;
        resets1=reset_count1;
        bridge_send_frame(3,5,3,empty,1);
        expect_reply(0,0,1);
        payload='{8'h55};
        command(2,6,4,payload,3);
        command(2,7,0,payload,3);
        command(2,8,1,empty,3);
        command(3,9,1,payload,3);
        payload.delete();
        repeat (PAYLOAD_LIMIT+1) begin
            payload.push_back(8'h5a);
        end

        bridge_send_frame(2,10,3,payload);
        expect_reply(0,0,1);
        command(5,11,3,empty,3);
        if (reset_count0!=resets0 || reset_count1!=resets1) begin
            $fatal(1,"invalid packet reset a target");
        end
        assert_target_bytes(empty,empty);
        information(12,0);

        // Recovery from dangling escape, truncated header timeout, UART framing
        // error, and an interrupted physical frame across transport reset.
        bridge_send_wire_byte(8'h7e);
        bridge_send_wire_byte(8'h02);
        bridge_send_wire_byte(8'h7d);
        bridge_send_wire_byte(8'h7e);
        expect_reply(0,0,1);
        bridge_send_wire_byte(8'h7e);
        bridge_send_wire_byte(8'h02);
        repeat (21000) begin // past FRAME_TIMEOUT=20000
            @(negedge clk);
        end

        expect_reply(0,0,1);
        information(13,0);

        // The idle limit applies to each gap, not to the whole frame: this
        // DATA frame lasts many FRAME_TIMEOUT periods and must still be ACKed.
        payload='{8'h31,8'h7e,8'h32};
        send_slow_frame(2,8'h41,1,payload);
        expect_reply(8'h41,1,0);
        assert_target_bytes(payload,empty);
        closing_flag_at_timeout();
        bridge_send_wire_byte(8'h7e);
        bridge_send_wire_byte(8'h22,1);
        expect_reply(0,0,1);
        information(14,0);
        if (framing_events==0 || host_framing_events==0) begin
            $fatal(1,"host framing fault was silent");
        end
        bridge_send_wire_byte(8'h7e);
        bridge_send_wire_byte(8'h03);
        @(negedge clk);
        host_rx=0;
        repeat (3) begin
            @(negedge clk);
        end

        transport_reset();
        information(15,0);
        assert_target_bytes(empty,empty);
        $display("PASS malformed frame/command rejection and reset recovery");

        // Two sources emit concurrently. Packet-level arbitration must preserve
        // each private byte stream while escaping their distinct payloads.
        source_bytes0.delete();
        source_bytes1.delete();
        source_tags.delete();
        fork
            begin
                target_send_byte(0,8'h10);
                target_send_byte(0,8'h7e);
                target_send_byte(0,8'h11);
                target_send_byte(0,8'h12);
            end
            begin
                target_send_byte(1,8'h20);
                target_send_byte(1,8'h7d);
                target_send_byte(1,8'h21);
                target_send_byte(1,8'h22);
            end

        join
        await_source_counts(4,4);
        expected0='{8'h10,8'h7e,8'h11,8'h12};
        expected1='{8'h20,8'h7d,8'h21,8'h22};
        foreach (expected0[i]) begin
            if (source_bytes0[i]!=expected0[i]) begin
                $fatal(1,"source0 ordering");
            end
        end

        foreach (expected1[i]) begin
            if (source_bytes1[i]!=expected1[i]) begin
                $fatal(1,"source1 ordering");
            end
        end

        if (source_packets0==0 || source_packets1==0 || overflow_events!=0) begin
            $fatal(1,"source arbitration lost a stream");
        end
        // Source zero wins the initial tie; during that first frame both
        // sources accumulate bytes. The next arbitration must visit source one
        // before returning to source zero, even while source zero is nonempty.
        if (source_tags.size()!=3 || source_tags[0]!=1 || source_tags[1]!=2 || source_tags[2]!=1) begin
            $fatal(1,"return arbitration did not rotate between backlogged sources");
        end
        source_bytes0.delete();
        source_bytes1.delete();
        $display("PASS simultaneous return streams preserve tags, ordering and arbitration");

        // Forty back-to-back bytes from target 0 outpace the host link, which
        // adds flag, header and CRC bytes to every chunk, and overflow the
        // 8-entry FIFO.
        // Dropped bytes must raise a FAULT tagged with mask 1, and the bytes
        // that remain must arrive in order without duplicates.
        for (int i=0;i<40;i++) begin
            target_send_byte(0,8'(32'h80+i));
        end

        repeat (100000) begin // lets the bridge drain every retained byte
            @(negedge clk);
        end

        drain_events();
        if (overflow_events==0 || (overflow_masks&1)==0) begin
            $fatal(1,"FIFO overflow was silent");
        end
        if (source_bytes0.size()<8 || source_bytes0.size()>=40) begin
            $fatal(1,"overflow must preserve the first FIFO load and drop later bytes");
        end
        for (int i=0;i<source_bytes0.size();i++) begin
            if (source_bytes0[i]<8'h80 || source_bytes0[i]>=8'ha8) begin
                $fatal(1,"overflow returned a byte outside the sent range");
            end
            if (i<8 && source_bytes0[i]!=8'(32'h80+i)) begin
                $fatal(1,"overflow lost a byte from the first FIFO load");
            end
            if (i>0 && source_bytes0[i]<=source_bytes0[i-1]) begin
                $fatal(1,"overflow reordered or duplicated retained bytes");
            end
        end

        source_bytes0.delete();
        source_bytes1.delete();
        frames_before=target1_framing_events;
        target_send_byte(1,8'h55,1);
        repeat (10000) begin
            @(negedge clk);
        end

        drain_events();
        if (target1_framing_events==frames_before || (framing_masks&2)==0 || source_bytes1.size()!=0) begin
            $fatal(1,"target framing error was silent or delivered malformed byte");
        end

        // Return events follow a DATA command with a nonzero sequence without
        // an intervening reset; observe_event requires sequence 0 on each.
        payload='{8'h61};
        command(2,8'h5a,3,payload);
        assert_target_bytes(payload,payload);
        target_send_byte(0,8'h62);
        target_send_byte(1,8'h63);
        await_source_counts(1,1);
        if (source_bytes0[0]!=8'h62 || source_bytes1[0]!=8'h63) begin
            $fatal(1,"source bytes after DATA command");
        end
        source_bytes0.delete();
        source_bytes1.delete();

        // Concurrent framing errors must reach the host as a FAULT. The
        // malformed host frame is rejected and the damaged target byte is discarded.
        for (int skew=0;skew<3;skew++) begin
            int host_before;
            int target_before;
            host_before=host_framing_events;
            target_before=target1_framing_events;
            bridge_send_wire_byte(8'h7e);
            fork
                begin
                    bridge_send_wire_byte(8'h22,1);
                end
                begin
                    repeat (skew) begin
                        @(negedge clk);
                    end

                    target_send_byte(1,8'h55,1);
                end
            join
            expect_reply(0,0,1);
            repeat (10000) begin
                @(negedge clk);
            end

            drain_events();
            if (host_framing_events == host_before && target1_framing_events == target_before) begin
                $fatal(1, "concurrent framing errors produced no FAULT, skew %0d", skew);
            end
            if (source_bytes1.size()!=0) begin
                $fatal(1,"target framing error delivered a byte, skew %0d",skew);
            end
            information(8'(32'h70+skew),0);
        end
        $display("PASS explicit target overflow and framing errors, coincident framing errors and event sequence");

        // COMMIT sets a target's application_valid bit (the host sends it after
        // the loader's K). RESTART of an uncommitted target and opcode 5 are
        // refused. RESTART and LOAD reset only the selected target, LOAD clears
        // its valid bit, warm transport reset keeps the bits and cold reset
        // clears them. No step sends UART bytes to a target.
        command(4,16,1,empty);
        information(17,1);
        command(5,18,1,empty,3);
        assert_target_bytes(empty,empty);
        command(6,19,2,empty,4);
        assert_target_bytes(empty,empty);
        resets0=reset_count0;
        resets1=reset_count1;
        command(6,20,1,empty);
        if (reset_count0!=resets0+1 || reset_count1!=resets1) begin
            $fatal(1,"RESTART reset unselected target");
        end
        assert_target_bytes(empty,empty);
        information(21,1);
        transport_reset();
        assert_target_bytes(empty,empty);
        information(22,1);

        command(4,23,2,empty);
        information(24,3);
        resets0=reset_count0;
        resets1=reset_count1;
        command(3,25,1,empty);
        if (reset_count0!=resets0+1 || reset_count1!=resets1) begin
            $fatal(1,"LOAD reset unselected target");
        end
        assert_target_bytes(empty,empty);
        information(26,2);
        command(6,27,1,empty,4);
        transport_reset();
        assert_target_bytes(empty,empty);
        information(28,2);
        transport_reset(1);
        assert_target_bytes(empty,empty);
        information(29,0);
        $display("PASS validity sideband, selective load/restart, warm retention, cold clear and no UART restart commands");
        wait (default_burst.done && five_targets.done);
        $display("PASS UART bridge component");
        $finish;
    end
    initial begin
        #100000000; // 100 ms of simulated time
        $fatal(1,"UART bridge component watchdog");
    end
endmodule
