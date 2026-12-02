`ifndef DIVIDER_IF_VH
`define DIVIDER_IF_VH
`include "riscv_pkg.vh"
`include "core_uarch_pkg.vh"

// Iterative RV32 divider contract (DIV, DIVU, REM, REMU). Driver: the
// datapath.sv EX stage.
//
// The caller drives request, operand_a (rs1), operand_b (rs2), op, reuse,
// and consume; the divider drives hold, transfer_magnitude and transfer_negate.
// One divide occupies EX at a time.
// The first rising clk with request high after reset, a consume edge or a
// rising edge with request low captures operands/op. Hold these inputs
// through capture; later changes do not affect the captured operation.
// Assert reuse only for the same operand values and signedness as the most
// recently completed divide, with no intervening capture except reuse. Reuse
// selects quotient or remainder from those completed magnitudes.
// consume means that EX transfers this instruction at the rising edge; assert
// it only while hold is low. The divider ignores consume while request is low,
// so the caller may drive its EX transfer strobe for every instruction.
//
// For reuse, hold is low in the capture cycle and consume may share the
// capture edge. Otherwise hold is high at capture. A zero divisor or zero
// dividend releases hold after capture, so its earliest transfer is the next
// rising edge. Otherwise let L be the bit length of operand_a for unsigned
// operations or nonnegative signed operands, and of {~operand_a[30:0], 1'b1}
// for negative signed operands. The earliest transfer is 1 + ceil(L / DIV_BITS)
// rising edges including capture. Capture skips the leading all-zero
// DIV_BITS-bit groups of that value, padded to ceil(32/DIV_BITS) groups; each
// later iteration forms DIV_BITS quotient bits.
// With DIV_BITS=3, ceil(32/3)=11 groups give an earliest transfer within
// 12 EX cycles including capture: 1 for reuse and 2..12 otherwise.
//
// Completion: while request is high and hold is low, transfer_magnitude and
// transfer_negate describe the selected quotient or remainder. Applying the
// negate bit gives the RISC-V result, including divide by zero and signed
// overflow. The caller captures both outputs with its EX/MEM payload on the
// consume edge and applies the sign in MEM. consume may wait arbitrarily
// after hold clears; the transfer outputs stay stable until that edge.
// After consume, the next rising edge may capture another divide. Dropping
// request without consume abandons the operation; allow a rising edge with
// request low before issuing another. Reset also abandons work. Transfer
// outputs are meaningful only while request is high and hold is low.
// clk is the only clock; asynchronous active-low n_rst resets the sequencer.
interface divider_if;
    import riscv_pkg::*;
    import core_uarch_pkg::*;

    logic request; // a divide occupies EX
    word_t operand_a; // rs1 value, sampled at capture
    word_t operand_b; // rs2 value, sampled at capture
    divop_t op; // bit 0 unsigned, bit 1 remainder (core_uarch_pkg)
    logic reuse; // reuse completed magnitudes (obligation above)
    logic consume; // EX transfers the requesting divide at this edge
    logic hold; // EX must not transfer the divide yet
    word_t transfer_magnitude; // selected EX result before sign correction
    logic transfer_negate; // negate the selected magnitude in MEM

    modport div (
        input  request, operand_a, operand_b, op, reuse, consume,
        output hold, transfer_magnitude, transfer_negate
    );
    modport tb (
        input  hold, transfer_magnitude, transfer_negate,
        output request, operand_a, operand_b, op, reuse, consume
    );
endinterface

`endif // DIVIDER_IF_VH
