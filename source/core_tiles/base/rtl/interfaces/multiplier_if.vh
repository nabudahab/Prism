`ifndef MULTIPLIER_IF_VH
`define MULTIPLIER_IF_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Two-stage RV32 Zmmul multiplier contract.
//
// Issue (EX): the caller drives operand_a (rs1), operand_b (rs2) and op.
// Capture: on a rising clk with load_enable set, the multiplier samples those
// inputs. Completion (MEM): from that edge, result is the requested 32-bit
// half of operand_a x operand_b, held stable until the next capture. No other
// input affects result. load_enable clear holds the captured operation, so the
// caller stalls by withholding load_enable.
//
// Exactly one operation is outstanding; each capture replaces it. There is no
// reset and no valid flag: result is undefined until the first capture, and
// the caller tracks which captured operation, if any, is architecturally live.
// There is no error response.
interface multiplier_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    word_t operand_a; // rs1 value.
    word_t operand_b; // rs2 value.
    mulop_t op;
    logic load_enable; // Capture the current inputs at the next rising clk.
    word_t result; // Product half for the most recent capture.

    modport mul (
        input  operand_a, operand_b, op, load_enable,
        output result
    );
    modport tb (
        input  result,
        output operand_a, operand_b, op, load_enable
    );
endinterface

`endif // MULTIPLIER_IF_VH
