`ifndef CORE_MEMORY_PKG_VH
`define CORE_MEMORY_PKG_VH

// Core/cache payload sizes. Byte and halfword payloads occupy the low bits;
// the core checks alignment and sign-extends load results.
package core_memory_pkg;
    typedef enum logic [1:0] {ACCESS_WORD, ACCESS_BYTE, ACCESS_HALF} access_size_t;
endpackage
`endif
