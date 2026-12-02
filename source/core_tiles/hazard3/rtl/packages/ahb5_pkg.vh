`ifndef AHB5_PKG_VH
`define AHB5_PKG_VH
// Native-side transport records for the Hazard3 adapter, not the SoC bus.
// The adapter owns address/data phase capture and completion/error sequencing.
package ahb5_pkg;
    // AHB5 manager signals used by Hazard3. hwdata belongs to the data phase,
    // one transfer after the haddr/control address phase in the same record.
    typedef struct packed {
        logic [31:0] haddr;
        logic [31:0] hwdata;
        logic [1:0] htrans; // 00 IDLE, 01 BUSY, 10 NONSEQ, 11 SEQ; bit 1 starts work.
        logic [2:0] hsize; // log2(bytes): adapter accepts 0/1/2 for byte/halfword/word.
        logic [2:0] hburst; // Native burst encoding; the adapter services individual beats.
        logic [3:0] hprot; // Native protection attributes; bit 1 distinguishes privilege.
        logic [7:0] hmaster; // Native master ID; the adapter keeps one local reservation.
        logic hwrite; // Write address phase; hwdata follows in the data phase.
        logic hmastlock; // Native lock indication; the adapter does not lock the fabric.
        logic hexcl; // Requests exclusive semantics from the optional local reservation.
    } ahb_request_t;
    typedef struct packed {
        logic [31:0] hrdata;
        logic hready; // Allows current data completion and next active address capture.
        logic hresp; // Error; adapter holds it across the two-cycle error response.
        logic hexokay; // Eligible exclusive succeeds on completion.
    } ahb_response_t;
endpackage
`endif
