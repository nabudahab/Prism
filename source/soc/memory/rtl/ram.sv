`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "soc_config_pkg.vh"
`include "memory_port_if.vh"

// One-command synchronous RAM target (memory_port_if.vh) with a 32-bit physical
// debug port. The memory map supplies RAM_BYTES. The first clk edge seeing a
// valid request while idle captures it. With LAT in 1..16, a read completes LAT
// edges after capture and a write completes one edge later.
// Asynchronous n_rst suppresses completion promptly. Clock-aligned internal
// reset preserves storage. A staged write owns the following RAM edge even if
// reset discards its response. Write address, data and lanes change only on
// clk edges from registers with synchronous control.
// The debug host presents a word index across the installed RAM. Each rising
// clk edge samples a read; an index outside RAM reads as zero. Dirty cache
// data appears on the debug port only after write-back. A loader may
// assert dbg_write with a full word once RAM and its requesters are in reset.
// Deassert dbg_write before releasing reset.
// A staged bus write takes priority. A debug write changes the indexed word
// on that edge, with its prior value on dbg_data_out until the next read.
module ram (
    input logic clk,
    input logic n_rst,
    memory_port_if.target ramif,

    input logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] dbg_addr,
    input logic dbg_write,
    input logic [31:0] dbg_data_in,
    output logic [31:0] dbg_data_out
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;

    // BAD fills read_data outside a successful response.
    parameter BAD = 32'hBAD1BAD1,
        LAT = 1;
    parameter string MEM_INIT_FILE = "meminit.mem";

    if (LAT < 1 || LAT > 16) begin : invalid_latency
        $error("RAM LAT must be in 1..16");
        // Stop at time zero if the simulator treats the elaboration error as a warning.
        initial begin
            $fatal(1, "RAM LAT=%0d is outside 1..16", LAT);
        end
    end

    typedef enum logic [1:0] {IDLE, DELAY, RESPOND, REJECT} ram_state_t;

    logic [3:0]   count; // remaining delay edges; LAT must fit this counter
    ram_state_t   state;
    logic         captured_write;
    byte_mask_t   captured_mask;
    beat_t        q; // read captured on the command edge, returned on completion
    logic         read_request;
    logic         write_request;
    logic         capture_read;
    logic         capture_command;
    logic         stage_write;
    logic         protocol_active;
    (* ASYNC_REG = "TRUE" *) logic reset_pending = 1'b1;
    (* ASYNC_REG = "TRUE" *) logic reset_active = 1'b1;
    byte_mask_t   write_lanes = '0;
    beat_t        write_payload;
    localparam WORD_DEPTH = soc_config_pkg::RAM_BYTES / WBYTES;
    localparam BEAT_DEPTH = WORD_DEPTH / 2;
    localparam int BEAT_ADDR_W = BEAT_DEPTH > 1 ? $clog2(BEAT_DEPTH) : 1;

    // The loader shares the bus write path. The debug read port observes
    // physical storage independently of the bus.
    (* ram_style = "block" *) beat_t memory [0:BEAT_DEPTH-1];
    logic [BEAT_ADDR_W-1:0] write_address;
    logic [BEAT_ADDR_W-1:0] storage_write_address;
    beat_t storage_write_payload;
    byte_mask_t storage_write_lanes;
    logic debug_address_valid;
    logic debug_write_selected;
    beat_t debug_beat;
    logic debug_high_selected;

    // Capture even a subcycle reset pulse, then align its assertion and release
    // before it controls the write-side registers or protocol state.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            reset_pending <= 1'b1;
        end
        else begin
            reset_pending <= 1'b0;
        end
    end

    always_ff @(posedge clk) begin
        reset_active <= reset_pending;
    end

    // The pulse latch suppresses responses promptly and releases on clk, so
    // the upstream reset drives only its asynchronous assertion pin.
    assign protocol_active = !reset_pending && !reset_active;
    assign read_request = ramif.operation inside {MEMORY_READ, MEMORY_FETCH};
    assign write_request = ramif.operation == MEMORY_WRITE;
    assign capture_command = !reset_active && state == IDLE && ramif.valid;
    assign capture_read = protocol_active && capture_command && read_request;
    assign stage_write = !reset_active && state == DELAY && count == 1 && captured_write;

    // Each staged mask owns the captured address and payload through the next
    // RAM edge. Synchronous reset may cancel a whole pending mask; asynchronous
    // reset cannot redirect or split a write already staged for that edge.
    always_ff @(posedge clk) begin
        write_lanes <= '0;
        if (capture_command) begin
            write_address <= BEAT_ADDR_W'(ramif.address >> 3);
            write_payload <= ramif.write_data;
            if (LAT == 1 && write_request) begin
                write_lanes <= ramif.byte_enable;
            end
        end
        else if (stage_write) begin
            write_lanes <= captured_mask;
        end
    end

    assign debug_address_valid = 32'(dbg_addr) < WORD_DEPTH;
    assign debug_write_selected = dbg_write && reset_active && debug_address_valid && write_lanes == '0;
    assign storage_write_address = debug_write_selected ? BEAT_ADDR_W'(dbg_addr >> 1) : write_address;
    assign storage_write_payload = debug_write_selected ? {dbg_data_in, dbg_data_in} : write_payload;
    assign storage_write_lanes = debug_write_selected ? (dbg_addr[0] ? 8'hf0 : 8'h0f) : write_lanes;

    always_ff @(posedge clk) begin
        for (int byte_lane = 0; byte_lane < BEAT_BYTES; byte_lane++) begin
            if (storage_write_lanes[byte_lane]) begin
                memory[storage_write_address][8*byte_lane +: 8] <= storage_write_payload[8*byte_lane +: 8];
            end
        end

        // A reset glitch can spoil this read, but cannot change storage. The
        // requester samples data only at successful completion.
        if (capture_read) begin
            q <= memory[BEAT_ADDR_W'(ramif.address >> 3)];
        end
    end

    always_ff @(posedge clk) begin
        if (debug_address_valid) begin
            debug_beat <= memory[BEAT_ADDR_W'(dbg_addr >> 1)];
        end
        else begin
            debug_beat <= '0;
        end
        debug_high_selected <= dbg_addr[0];
    end

    assign dbg_data_out = debug_high_selected ? debug_beat[63:32] : debug_beat[31:0];

    // Initialization packs consecutive 32-bit hex words into little-endian beats.
    if (MEM_INIT_FILE != "") begin : initialize
        word_t image [0:WORD_DEPTH-1];

        initial begin
            $readmemh(MEM_INIT_FILE, image);
            for (int i = 0; i < BEAT_DEPTH; i++) begin
                memory[i] = {image[2*i+1], image[2*i]};
            end
        end
    end

`ifndef SYNTHESIS

    // Simulation helpers inspect or update the same physical storage.
    function automatic word_t inspect_word(input int unsigned word_address);
        return word_address[0] ? memory[word_address >> 1][63:32] : memory[word_address >> 1][31:0];
    endfunction

    task automatic poke_word(input int unsigned word_address, input word_t value);
        if (word_address[0]) begin
            memory[word_address >> 1][63:32] = value;
        end
        else begin
            memory[word_address >> 1][31:0] = value;
        end
    endtask

    task automatic load_image(input string path);
        word_t image [0:WORD_DEPTH-1];
        $readmemh(path, image);
        for (int i = 0; i < WORD_DEPTH; i++) begin
            poke_word(i, image[i]);
        end
    endtask
`endif

    assign ramif.read_data = protocol_active && state == RESPOND ? q : {BAD, BAD};
    assign ramif.complete = protocol_active && (state == RESPOND || state == REJECT);
    assign ramif.error = protocol_active && state == REJECT;

    // Capture reads on the first request edge. LAT=1 reads finish on the
    // following edge. Writes stage the mask one edge before storage changes.
    always_ff @(posedge clk) begin
        if (reset_active) begin
            captured_write <= 1'b0;
            captured_mask <= '0;
            count <= '0;
            state <= IDLE;
        end
        else if (state == DELAY) begin
            if (count != 0) begin
                count <= count - 1'b1;
            end
            else begin
                state <= RESPOND;
            end
        end
        else if (state inside {RESPOND, REJECT}) begin
            state <= IDLE;
        end
        else if (capture_command) begin
            captured_write <= write_request;
            captured_mask <= ramif.byte_enable;
            if (read_request) begin
                count <= 4'(LAT > 1 ? LAT - 2 : 0);
                state <= LAT == 1 ? RESPOND : DELAY;
            end
            else if (write_request) begin
                count <= 4'(LAT - 1);
                state <= DELAY;
            end
            else begin
                state <= REJECT;
            end
        end
    end
endmodule
