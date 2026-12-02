// Pin-level host side of the UART bridge packet protocol, included at module
// scope by prism_uart_bridge_tb and the bridge system fixture. The including fixture
// supplies clk, n_rst, host_rx (driven here), host_tx and localparam int
// UART_DIVIDER (clk edges per bit). Call the send and read tasks from one
// process at a time. bridge_read_frame returns unsolicited events as well as
// command replies; its caller matches replies and keeps source queues. Every
// received frame's escaping, length and CRC are checked here, independently
// of the bridge's own decoder. Wire format:
// docs/uart_upload.md#bridge-protocol.
byte unsigned bridge_wire_bytes[$]; // decoded host_tx bytes, oldest first
localparam int BRIDGE_DRIVER_TIMEOUT = 2000000; // clk edges to wait for one response byte

function automatic logic [15:0] bridge_crc_byte(input logic [15:0] previous,
    input byte unsigned value);
    logic [15:0] result;
    // CRC-16/CCITT: non-reflected polynomial 0x1021; frames seed it with 0xffff.
    result=previous ^ {value,8'b0};
    for(int i=0;i<8;i++) begin
        if(result[15]) begin
            result=(result<<1)^16'h1021;
        end
        else begin
            result=result<<1;
        end
    end
    return result;
endfunction

// Samples each host_tx frame at bit centres (1.5 bit periods to data bit 0).
// A frame overlapping n_rst low is discarded.
initial forever begin : bridge_decode_host_uart
    byte unsigned value;
    bit active;
    @(negedge host_tx);
    active=n_rst;
    repeat(UART_DIVIDER+UART_DIVIDER/2) begin
        @(negedge clk);
        if(!n_rst) begin
            active=0;
        end
    end
    for(int i=0;i<8;i++) begin
        value[i]=host_tx;
        repeat(UART_DIVIDER) begin
            @(negedge clk);
            if(!n_rst) begin
                active=0;
            end
        end
    end
    if(active && n_rst) begin
        if(!host_tx) begin
            $fatal(1,"bridge host UART stop-bit error");
        end
        bridge_wire_bytes.push_back(value);
    end
end

task automatic bridge_send_wire_byte(input byte unsigned value,
        input bit bad_stop=0);
    @(negedge clk);
    host_rx=0;
    repeat(UART_DIVIDER) begin
        @(negedge clk);
    end

    for(int i=0;i<8;i++) begin
        host_rx=value[i];
        repeat(UART_DIVIDER) begin
            @(negedge clk);
        end
    end
    host_rx=!bad_stop;
    repeat(UART_DIVIDER) begin
        @(negedge clk);
    end

    host_rx=1;
endtask

task automatic bridge_send_escaped(input byte unsigned value);
    // Flag 0x7e delimits frames; escape 0x7d quotes either byte with XOR 0x20.
    if(value==8'h7e || value==8'h7d) begin
        bridge_send_wire_byte(8'h7d);
        bridge_send_wire_byte(value^8'h20);
    end
    else begin
        bridge_send_wire_byte(value);
    end
endtask

// raw holds header, payload and trailing CRC and is sent as given, so callers
// can send malformed frames for rejection and recovery checks.
task automatic bridge_send_raw_frame(input byte unsigned raw[$]);
    bridge_send_wire_byte(8'h7e);
    foreach(raw[i]) begin
        bridge_send_escaped(raw[i]);
    end

    bridge_send_wire_byte(8'h7e);
endtask

task automatic bridge_send_frame(input byte unsigned opcode,
        input byte unsigned sequence_id,
        input logic [31:0] mask,
        input byte unsigned payload[$],
        input bit corrupt_crc=0);
    byte unsigned raw[$];
    logic [15:0] crc;
    // Explicit clearing also handles repeated coroutine calls in Verilator.
    raw.delete();
    // Eight-byte header: opcode, sequence, 32-bit target mask, 16-bit length.
    // Multibyte header fields and the trailing CRC are little endian.
    raw.push_back(opcode);
    raw.push_back(sequence_id);
    for(int i=0;i<4;i++) begin
        raw.push_back(8'(mask>>(8*i)));
    end

    raw.push_back(8'(payload.size()));
    raw.push_back(8'(payload.size()>>8));
    foreach(payload[i]) begin
        raw.push_back(payload[i]);
    end

    crc=16'hffff;
    foreach(raw[i]) begin
        crc=bridge_crc_byte(crc,raw[i]);
    end

    if(corrupt_crc) begin
        crc=crc^16'h0001;
    end
    raw.push_back(crc[7:0]);
    raw.push_back(crc[15:8]);
    bridge_send_raw_frame(raw);
endtask

task automatic bridge_take_wire_byte(output byte unsigned value);
    int clocks_waited=0;
    while(bridge_wire_bytes.size()==0 && clocks_waited<BRIDGE_DRIVER_TIMEOUT) begin
        @(negedge clk);
        clocks_waited++;
    end
    if(bridge_wire_bytes.size()==0) begin
        $fatal(1,"bridge host response timeout");
    end
    value=bridge_wire_bytes.pop_front();
endtask

task automatic bridge_read_frame(output byte unsigned opcode,
        output byte unsigned sequence_id,
        output logic [31:0] mask,
        output byte unsigned payload[$]);
    byte unsigned value;
    byte unsigned raw[$];
    logic [15:0] crc;
    int length;
    bit collecting=0;
    bit escaped=0;
    bit complete=0;
    while(!complete) begin
        bridge_take_wire_byte(value);
        // Flag 0x7e delimits frames; escape 0x7d quotes either byte with XOR 0x20.
        if(value==8'h7e) begin
            if(collecting && raw.size()!=0) begin
                if(escaped) begin
                    $fatal(1,"bridge response has dangling escape");
                end
                complete=1;
            end
            else begin
                collecting=1;
                escaped=0;
                raw.delete();
            end
        end
        else begin
            if(collecting) begin
                if(!escaped && value==8'h7d) begin
                    escaped=1;
                end
                else begin
                    raw.push_back(escaped ? value^8'h20:value);
                    escaped=0;
                    // 74 = 8 header + 64 payload (largest MAX_PAYLOAD) + 2 CRC bytes.
                    if(raw.size()>74) begin
                        $fatal(1,"bridge response exceeded protocol maximum");
                    end
                end
            end
        end
    end
    // 10 = 8 header + 2 CRC bytes, the size of an empty-payload frame.
    if(raw.size()<10) begin
        $fatal(1,"bridge response header truncated");
    end
    length=int'(raw[6])+(int'(raw[7])<<8);
    if(length>64 || raw.size()!=length+10) begin
        $fatal(1,"bridge response length mismatch");
    end
    crc=16'hffff;
    for(int i=0;i<raw.size()-2;i++) begin
        crc=bridge_crc_byte(crc,raw[i]);
    end

    if(crc!={raw[raw.size()-1],raw[raw.size()-2]}) begin
        $fatal(1,"bridge response CRC mismatch");
    end
    opcode=raw[0];
    sequence_id=raw[1];
    mask={raw[5],raw[4],raw[3],raw[2]};
    payload.delete();
    for(int i=0;i<length;i++) begin
        payload.push_back(raw[8+i]);
    end
endtask
