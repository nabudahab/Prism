`include "ahb5_pkg.vh"
`include "core_uarch_pkg.vh"

// Native two-port Hazard3 profile with AHB5 responses. Both CPU clocks use
// clk; n_rst is asynchronous active low. core_uarch_pkg supplies
// microarchitecture parameters; HART_ID supplies mhartid. The fence ports are
// the CPU's own: cache_adapter.sv gives their handshake.
module hazard3_tile #(
    parameter int CORE_ID = 0,
    // Native default is 0x2000_0000. Prism core_tile passes its RESET_PC
    // explicitly; the SoC supplies the boot address through that wrapper.
    parameter logic [31:0] RESET_PC = 32'h20000000,
    parameter int HART_ID = CORE_ID
)(
    input logic clk,
    input logic n_rst,
    input logic [core_uarch_pkg::NUM_IRQS-1:0] irq,
    input logic soft_irq,
    input logic timer_irq,
    output ahb5_pkg::ahb_request_t instruction,
    output ahb5_pkg::ahb_request_t data,
    input ahb5_pkg::ahb_response_t instruction_response,
    input ahb5_pkg::ahb_response_t data_response,
    output logic fence_i_vld,
    output logic fence_d_vld,
    input tri1 fence_rdy,
    output logic fault,
    output logic halted,
    output logic flushed
);
    import core_uarch_pkg::*;

    // The pinned CPU configuration requires these extension and CSR dependencies.
    if ((|EXTENSION_ZBKB) && !(|EXTENSION_ZBB)) begin : zbkb_requires_zbb
        $error("Zbkb requires Zbb");
    end
    if ((|EXTENSION_ZCB) && !(|EXTENSION_C)) begin : zcb_requires_c
        $error("Zcb requires C");
    end
    if ((|EXTENSION_ZCLSD) && !((|EXTENSION_ZILSD) && (|EXTENSION_C))) begin : zclsd_requires_zilsd_c
        $error("Zclsd requires Zilsd and C");
    end
    if ((|EXTENSION_ZCMP) && !(|EXTENSION_C)) begin : zcmp_requires_c
        $error("Zcmp requires C");
    end
    if ((|U_MODE) && !(|CSR_M_TRAP)) begin : user_requires_traps
        $error("U_MODE requires CSR_M_TRAP");
    end
    if ((|DEBUG_SUPPORT) && !((|CSR_M_MANDATORY) && (|CSR_M_TRAP))) begin : debug_requires_csrs
        $error("DEBUG_SUPPORT requires CSR_M_MANDATORY and CSR_M_TRAP");
    end
    if ((|BREAKPOINT_TRIGGERS) && !(|DEBUG_SUPPORT)) begin : triggers_require_debug
        $error("BREAKPOINT_TRIGGERS requires DEBUG_SUPPORT");
    end
    // The upstream fast multiplier is instantiated only when MUL_FAST is set.
    if (((|MUL_FASTER) || (|MULH_FAST)) && !(|MUL_FAST)) begin : fast_mul_required
        $error("MUL_FASTER and MULH_FAST require MUL_FAST");
    end
    if ((|BRANCH_PREDICTOR) && !(|EXTENSION_ZIFENCEI)) begin : predictor_requires_zifencei
        $error("BRANCH_PREDICTOR requires Zifencei");
    end
    if ((|EXTENSION_XH3PMPM) && PMP_REGIONS <= 0) begin : xh3pmpm_requires_pmp
        $error("XH3PMPM requires PMP_REGIONS > 0");
    end

    assign instruction.hexcl = 1'b0;
    assign fault = 1'b0; // Architectural traps are handled by Hazard3.
    logic debug_halted;
    logic verification_halted; // simulation terminal marker, latched until reset
    assign halted = debug_halted || verification_halted;

    // Halt completion waits for both AHB ports to stop issuing and for their
    // data phases to finish, so the system observes a drained tile.
    assign flushed = halted && !instruction.htrans[1] && !data.htrans[1] &&
        instruction_response.hready && data_response.hready;
`ifndef SYNTHESIS
    bit finish_on_wfi;

    initial finish_on_wfi = $test$plusargs("FINISH_ON_WFI");

    // FINISH_ON_WFI latches a terminal marker only after WFI reaches XM,
    // enabled interrupts are absent and pending trap/wakeup/fetch work drains.
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            verification_halted <= 1'b0;
        end
        else if (finish_on_wfi && core.core.xm_sleep_wfi &&
            !(|core.core.csr_u.mie) && !core.core.m_trap_enter_soon &&
            !core.core.m_sleep_stall_release && core.core.f_frontend_pwrdown_ok) begin
            verification_halted <= 1'b1;
        end
    end

`else
    assign verification_halted = 1'b0;
`endif
    hazard3_cpu_2port #(
        .EXTENSION_A(core_uarch_pkg::EXTENSION_A),
        .EXTENSION_C(core_uarch_pkg::EXTENSION_C),
        .EXTENSION_E(core_uarch_pkg::EXTENSION_E),
        .EXTENSION_M(core_uarch_pkg::EXTENSION_M),
        .EXTENSION_ZBA(core_uarch_pkg::EXTENSION_ZBA),
        .EXTENSION_ZBB(core_uarch_pkg::EXTENSION_ZBB),
        .EXTENSION_ZBC(core_uarch_pkg::EXTENSION_ZBC),
        .EXTENSION_ZBS(core_uarch_pkg::EXTENSION_ZBS),
        .EXTENSION_ZCB(core_uarch_pkg::EXTENSION_ZCB),
        .EXTENSION_ZCMP(core_uarch_pkg::EXTENSION_ZCMP),
        .EXTENSION_ZBKB(core_uarch_pkg::EXTENSION_ZBKB),
        .EXTENSION_ZBKX(core_uarch_pkg::EXTENSION_ZBKX),
        .EXTENSION_ZILSD(core_uarch_pkg::EXTENSION_ZILSD),
        .EXTENSION_ZCLSD(core_uarch_pkg::EXTENSION_ZCLSD),
        .EXTENSION_ZIFENCEI(core_uarch_pkg::EXTENSION_ZIFENCEI),
        .EXTENSION_XH3BEXTM(core_uarch_pkg::EXTENSION_XH3BEXTM),
        .EXTENSION_XH3IRQ(core_uarch_pkg::EXTENSION_XH3IRQ),
        .EXTENSION_XH3PMPM(core_uarch_pkg::EXTENSION_XH3PMPM),
        .EXTENSION_XH3POWER(core_uarch_pkg::EXTENSION_XH3POWER),
        .CSR_M_MANDATORY(core_uarch_pkg::CSR_M_MANDATORY),
        .CSR_M_TRAP(core_uarch_pkg::CSR_M_TRAP),
        .CSR_COUNTER(core_uarch_pkg::CSR_COUNTER),
        .U_MODE(core_uarch_pkg::U_MODE),
        .PMP_REGIONS(core_uarch_pkg::PMP_REGIONS),
        .PMP_GRAIN(core_uarch_pkg::PMP_GRAIN),
        .PMP_MATCH_NAPOT(core_uarch_pkg::PMP_MATCH_NAPOT),
        .PMP_MATCH_TOR(core_uarch_pkg::PMP_MATCH_TOR),
        .PMP_HARDWIRED(core_uarch_pkg::PMP_HARDWIRED),
        .PMP_HARDWIRED_ADDR(core_uarch_pkg::PMP_HARDWIRED_ADDR),
        .PMP_HARDWIRED_CFG(core_uarch_pkg::PMP_HARDWIRED_CFG),
        .DEBUG_SUPPORT(core_uarch_pkg::DEBUG_SUPPORT),
        .BREAKPOINT_TRIGGERS(core_uarch_pkg::BREAKPOINT_TRIGGERS),
        .NUM_IRQS(core_uarch_pkg::NUM_IRQS),
        .IRQ_PRIORITY_BITS(core_uarch_pkg::IRQ_PRIORITY_BITS),
        .IRQ_INPUT_BYPASS(core_uarch_pkg::IRQ_INPUT_BYPASS),
        .MVENDORID_VAL(core_uarch_pkg::MVENDORID_VAL),
        .MCONFIGPTR_VAL(core_uarch_pkg::MCONFIGPTR_VAL),
        .REDUCED_BYPASS(core_uarch_pkg::REDUCED_BYPASS),
        .MULDIV_UNROLL(core_uarch_pkg::MULDIV_UNROLL),
        .MUL_FAST(core_uarch_pkg::MUL_FAST),
        .MUL_FASTER(core_uarch_pkg::MUL_FASTER),
        .MULH_FAST(core_uarch_pkg::MULH_FAST),
        .FAST_BRANCHCMP(core_uarch_pkg::FAST_BRANCHCMP),
        .RESET_REGFILE(core_uarch_pkg::RESET_REGFILE),
        .BRANCH_PREDICTOR(core_uarch_pkg::BRANCH_PREDICTOR),
        .MTVEC_WMASK(core_uarch_pkg::MTVEC_WMASK),
        .RESET_VECTOR(RESET_PC),
        .MTVEC_INIT(RESET_PC)
    ) core (
        .clk(clk),
        .clk_always_on(clk),
        .rst_n(n_rst),
        .pwrup_req(),
        .pwrup_ack(1'b1),
        .clk_en(),
        .unblock_out(),
        .unblock_in(1'b0),
        .i_haddr(instruction.haddr),
        .i_hwrite(instruction.hwrite),
        .i_htrans(instruction.htrans),
        .i_hsize(instruction.hsize),
        .i_hburst(instruction.hburst),
        .i_hprot(instruction.hprot),
        .i_hmastlock(instruction.hmastlock),
        .i_hmaster(instruction.hmaster),
        .i_hwdata(instruction.hwdata),
        .i_hready(instruction_response.hready),
        .i_hresp(instruction_response.hresp),
        .i_hrdata(instruction_response.hrdata),
        .d_haddr(data.haddr),
        .d_hwrite(data.hwrite),
        .d_htrans(data.htrans),
        .d_hsize(data.hsize),
        .d_hburst(data.hburst),
        .d_hprot(data.hprot),
        .d_hmastlock(data.hmastlock),
        .d_hmaster(data.hmaster),
        .d_hwdata(data.hwdata),
        .d_hready(data_response.hready),
        .d_hresp(data_response.hresp),
        .d_hrdata(data_response.hrdata),
        .d_hexcl(data.hexcl),
        .d_hexokay(data_response.hexokay),
        .fence_i_vld(fence_i_vld),
        .fence_d_vld(fence_d_vld),
        .fence_rdy(fence_rdy),
        .dbg_req_halt('0),
        .dbg_req_halt_on_reset('0),
        .dbg_req_resume('0),
        .dbg_halted(debug_halted),
        .dbg_running(),
        .dbg_data0_rdata('0),
        .dbg_data0_wdata(),
        .dbg_data0_wen(),
        .dbg_instr_data('0),
        .dbg_instr_data_vld('0),
        .dbg_instr_data_rdy(),
        .dbg_instr_caught_exception(),
        .dbg_instr_caught_ebreak(),
        .dbg_sbus_addr('0),
        .dbg_sbus_write('0),
        .dbg_sbus_size('0),
        .dbg_sbus_vld('0),
        .dbg_sbus_rdy(),
        .dbg_sbus_err(),
        .dbg_sbus_wdata('0),
        .dbg_sbus_rdata(),
        .mhartid_val(HART_ID),
        .eco_version(4'h0), // FPGA builds have no metal revision to report in mimpid.
        .irq(irq),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq)
    );
endmodule
