// Generated from source/contracts/trap_causes.toml; edit that file, then run python3 scripts/build/trap_defs.py.
`ifndef PRISM_TRAP_CAUSES_PKG_VH
`define PRISM_TRAP_CAUSES_PKG_VH
package trap_causes_pkg;
  localparam logic [31:0] INTERRUPT_BIT = 32'h80000000;
  localparam logic [31:0] CAUSE_MASK = 32'h7fffffff;

  // Synchronous exception encodings; definitions do not implement trap delivery.
  localparam logic [31:0] INSTRUCTION_MISALIGNED = 32'h00000000;
  localparam logic [31:0] ILLEGAL_INSTRUCTION = 32'h00000002;
  localparam logic [31:0] BREAKPOINT = 32'h00000003;
  localparam logic [31:0] LOAD_MISALIGNED = 32'h00000004;
  localparam logic [31:0] STORE_MISALIGNED = 32'h00000006;
  localparam logic [31:0] ENVIRONMENT_CALL = 32'h0000000b;

  // Access-fault encodings; instruction/data error propagation differs by core.
  localparam logic [31:0] INSTRUCTION_ACCESS_FAULT = 32'h00000001;
  localparam logic [31:0] LOAD_ACCESS_FAULT = 32'h00000005;
  localparam logic [31:0] STORE_ACCESS_FAULT = 32'h00000007;

  // Machine interrupt codes: combine with INTERRUPT_BIT; source routing is separate.
  localparam logic [31:0] IRQ_SOFTWARE = 32'h00000003;
  localparam logic [31:0] IRQ_TIMER = 32'h00000007;
  localparam logic [31:0] IRQ_EXTERNAL = 32'h0000000b;
  localparam logic [31:0] IRQ_WRITEBACK_ERROR = 32'h00000010;
endpackage
`endif
