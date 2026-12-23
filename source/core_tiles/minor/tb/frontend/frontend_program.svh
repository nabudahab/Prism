// Program memory and an RV32IC assembler shared by the front-end benches.
// Include it inside a bench scope that imports riscv_pkg and declares
// PROGRAM_BYTES, a power of two: the memory holds that many bytes of parcels
// from address 0, and a fetch at or above FAULT_BASE, its end, faults.
// org sets the assembly address; put16 and put32 store at it and advance it.
// Run: make sim source/core_tiles/minor/core.toml BENCH=frontend_tb; fetch2_tb
// and decode_tb include it too.

    localparam word_t FAULT_BASE = word_t'(PROGRAM_BYTES);
    localparam int PARCELS = PROGRAM_BYTES / 2;
    localparam int PARCEL_W = $clog2(PARCELS);

    logic [15:0] memory [PARCELS];
    word_t here;

    task automatic clear_memory();
        // 0x0001 is c.nop, so wrong-path fetches beyond a program decode cleanly.
        for (int index = 0; index < PARCELS; index++) begin
            memory[index] = 16'h0001;
        end
    endtask

    task automatic org(input word_t address);
        here = address;
    endtask

    // Parcels at or above FAULT_BASE are not stored: fetching them faults.
    task automatic put32(input word_t encoding);
        put16(encoding[15:0]);
        put16(encoding[31:16]);
    endtask

    task automatic put16(input logic [15:0] encoding);
        if (here < FAULT_BASE) begin
            memory[here[PARCEL_W:1]] = encoding;
        end
        here = here + 2;
    endtask

    function automatic word_t rv_addi(input int rd, input int rs1, input int immediate);
        return {12'(immediate), 5'(rs1), 3'b000, 5'(rd), 7'b0010011};
    endfunction

    function automatic word_t rv_add(input int rd, input int rs1, input int rs2);
        return {7'b0, 5'(rs2), 5'(rs1), 3'b000, 5'(rd), 7'b0110011};
    endfunction

    function automatic word_t rv_branch(input logic [2:0] funct3, input int rs1, input int rs2, input int offset);
        logic [12:0] o;

        o = 13'(offset);
        return {o[12], o[10:5], 5'(rs2), 5'(rs1), funct3, o[4:1], o[11], 7'b1100011};
    endfunction

    function automatic word_t rv_jal(input int rd, input int offset);
        logic [20:0] o;

        o = 21'(offset);
        return {o[20], o[10:1], o[11], o[19:12], 5'(rd), 7'b1101111};
    endfunction

    function automatic word_t rv_jalr(input int rd, input int rs1, input int immediate);
        return {12'(immediate), 5'(rs1), 3'b000, 5'(rd), 7'b1100111};
    endfunction

    function automatic logic [15:0] rvc_addi(input int rd, input int immediate);
        logic [5:0] i;

        i = 6'(immediate);
        return {3'b000, i[5], 5'(rd), i[4:0], 2'b01};
    endfunction

    function automatic logic [15:0] rvc_li(input int rd, input int immediate);
        logic [5:0] i;

        i = 6'(immediate);
        return {3'b010, i[5], 5'(rd), i[4:0], 2'b01};
    endfunction

    // c.j (link 0) and c.jal (link 1).
    function automatic logic [15:0] rvc_jump(input logic link, input int offset);
        logic [11:0] o;

        o = 12'(offset);
        return {link ? 3'b001 : 3'b101, o[11], o[4], o[9:8], o[10], o[6], o[7], o[3:1], o[5], 2'b01};
    endfunction

    // c.beqz (not_zero 0) and c.bnez (not_zero 1) on x8..x15.
    function automatic logic [15:0] rvc_branch(input logic not_zero, input int rs1, input int offset);
        logic [8:0] o;

        o = 9'(offset);
        return {2'b11, not_zero, o[8], o[4:3], 3'(rs1 - 8), o[7:6], o[2:1], o[5], 2'b01};
    endfunction

    // c.mv/c.jr (add 0) and c.add/c.jalr (add 1); rs2 0 gives the jumps.
    function automatic logic [15:0] rvc_register(input logic add, input int rd, input int rs2);
        return {3'b100, add, 5'(rd), 5'(rs2), 2'b10};
    endfunction

    function automatic word_t sign_extend(input word_t value, input int bits);
        return word_t'($signed(value << (32 - bits)) >>> (32 - bits));
    endfunction

    // Instruction at pc as fetch sees it: a fault when its first parcel, or
    // the second half of a 32-bit instruction, lies at or above FAULT_BASE.
    task automatic reference_fetch(input word_t pc, output logic fault, output word_t mtval,
        output logic compressed, output word_t encoding);
        logic [15:0] low;

        fault = 1'b0;
        mtval = '0;
        compressed = 1'b0;
        encoding = '0;
        if (pc >= FAULT_BASE) begin
            fault = 1'b1;
            mtval = pc;
        end
        else begin
            low = memory[pc[PARCEL_W:1]];
            compressed = low[1:0] != 2'b11;
            if (compressed) begin
                encoding = {16'b0, low};
            end
            else if (pc + 2 >= FAULT_BASE) begin
                fault = 1'b1;
                mtval = pc + 2;
            end
            else begin
                encoding = {memory[pc[PARCEL_W:1] + PARCEL_W'(1)], low};
            end
        end
    endtask

    function automatic logic straddles(input word_t pc);
        return pc < FAULT_BASE - 2 && pc[2:1] == 2'b11 && memory[pc[PARCEL_W:1]][1:0] == 2'b11;
    endfunction
