`include "ahb5_pkg.vh"
`include "memory_map_pkg.vh"

// AHB5 address/data phases to one cache_fabric_if.vh blocking channel.
// One transfer is held at a time on clk; n_rst asynchronously clears the
// command and reservation and suppresses fabric requests. EXCLUSIVES enables
// local RAM reservations; completion depends on the fabric releasing wait.
// An exclusive transfer outside installed RAM receives an ERROR response
// without reaching the fabric.
// The manager issues an exclusive address only after the preceding exclusive
// data phase completes, as required by AHB5 exclusive-transfer spacing.
// prepare announces each access on the edge before read or write first
// presents it, with its byte address and HSIZE, so a cache can start its
// lookup during the AHB address phase. It may be high while an access waits;
// the announcement holds only on an edge where no access is active or the
// active one completes without error.
module ahb_to_blocking #(
    parameter bit EXCLUSIVES = 0
)(
    input logic clk,
    input logic n_rst,
    input ahb5_pkg::ahb_request_t request,
    output ahb5_pkg::ahb_response_t response,
    output logic prepare,
    output logic [31:0] prepare_address, // byte address, meaningful with prepare
    output logic [2:0] prepare_size, // HSIZE, meaningful with prepare
    output logic read,
    output logic write,
    output logic [31:0] address,
    output logic [63:0] write_data,
    output logic [7:0] mask,
    input logic [63:0] read_data,
    input logic wait_request,
    input logic error
);

    // IDLE accepts NONSEQ/SEQ address/control on hready. WRITE_DATA captures
    // the following HWDATA phase; reads go directly to ACCESS. ACCESS holds
    // the registered command/payload until wait_request=0. ERROR_FIRST and
    // ERROR_LAST issue HRESP with HREADY low then high, with no fabric request.
    // Each burst beat is independent; hburst/hmastlock/hmaster add no fabric
    // lock or master-specific reservation. The master holds AHB fields under
    // backpressure according to their address/data phases.
    typedef enum logic [2:0] {IDLE,WRITE_DATA,ACCESS,ERROR_FIRST,ERROR_LAST} state_t;
    state_t state;
    ahb5_pkg::ahb_request_t command; // accepted address/control phase
    logic [31:0] payload; // captured write data, already in AHB byte lanes

    // exclusive_ok is eligibility captured for the current command; reserved
    // tracks the persistent local reservation independently of that command.
    logic exclusive_ok;
    logic reserved;
    logic [27:0] reservation; // address[31:4] of the local 16-byte granule
    logic [2:0] reserve_size; // LR size that a successful SC must match
    logic reserve_priv; // LR HPROT privilege that SC must match
    logic failed_sc; // exclusive store rejected before issuing fabric work
    logic completed;
    logic malformed;
    logic refused; // address phase answered with ERROR, never issued to the fabric
    logic lr_completing;
    logic effective_reserved;
    logic [27:0] effective_reservation;
    logic [2:0] effective_size;
    logic effective_priv;
    logic read_offered; // a read address phase that issues on the next edge it is accepted
    logic write_staged; // the captured write issues after this edge

    // Reject before issuing any downstream operation; supported accesses never
    // straddle a 32-bit AHB word or the containing 64-bit Prism beat.
    assign malformed=request.hsize>2 ||
        (request.hsize==2 && request.haddr[1:0]!=0) ||
        (request.hsize==1 && request.haddr[0]);
    // Hazard3 turns the ERROR into a load access fault for LR.W and a store
    // access fault for SC.W and the AMOs. An AMO's read is its first exclusive
    // transfer, so it never reaches a device.
    assign refused=malformed || (request.hexcl && !memory_map_pkg::is_reservable(request.haddr));
    // With EXCLUSIVES=0, LR in installed RAM reads with HEXOKAY low; SC there
    // completes unsuccessfully without a fabric write. Enabled reservations are
    // local to this adapter and require external writers to be excluded by callers.
    assign failed_sc=command.hexcl && command.hwrite && !exclusive_ok;
    assign read = state == ACCESS && !command.hwrite;
    assign write = state == ACCESS && command.hwrite && !failed_sc;

    // A read issues on the edge that accepts its address, which IDLE and
    // ERROR_LAST do at once and ACCESS does on its completion edge. A write
    // issues after WRITE_DATA, so it is announced there from the command.
    // ERROR_FIRST and WRITE_DATA hold HREADY low and accept no address.
    assign read_offered = request.htrans[1] && !request.hwrite && !refused &&
        (state == IDLE || state == ERROR_LAST || state == ACCESS);
    assign write_staged = state == WRITE_DATA && !failed_sc;
    assign prepare = read_offered || write_staged;
    assign prepare_address = write_staged ? command.haddr : request.haddr;
    assign prepare_size = write_staged ? command.hsize : request.hsize;

    // Prism addresses name an aligned 64-bit beat. Preserve AHB's byte-lane
    // placement within its 32-bit word, then select the lower/upper beat half.
    // mask qualifies reads as well as writes (including side-effecting MMIO).
    assign address={command.haddr[31:3],3'b0};
    assign write_data=command.haddr[2] ? {payload,32'b0}:{32'b0,payload};
    assign mask=8'((command.hsize==0 ? 1:(command.hsize==1 ? 3:15)) << command.haddr[2:0]);

    // A failed SC bypasses the fabric and cannot create a downstream write.
    // completed denotes adapter/fabric completion, not instruction retirement.
    // wait_request=0 completes a fabric beat, including an error. Fields
    // remain stable while waiting; the fabric supplies read_data/error then.
    assign completed=state==ACCESS && (failed_sc || !wait_request);

    // Address capture can coincide with an LR completion. The completing LR
    // replaces the old reservation before an adjacent ordinary store tests it.
    assign lr_completing=completed && !error && command.hexcl && !command.hwrite && exclusive_ok;
    assign effective_reserved=lr_completing || reserved;
    assign effective_reservation=lr_completing ? command.haddr[31:4]:reservation;
    assign effective_size=lr_completing ? command.hsize:reserve_size;
    assign effective_priv=lr_completing ? command.hprot[1]:reserve_priv;

    always_comb begin
        response='0;

        // Return the addressed AHB word without byte extraction/sign extension;
        // the CPU performs subword selection. Fabric errors delay AHB completion
        // until ERROR_LAST rather than acknowledging the failing ACCESS cycle.
        response.hrdata=command.haddr[2] ? read_data[63:32]:read_data[31:0];
        response.hready=state==IDLE || state==ERROR_LAST || (completed && !(error && !failed_sc));
        response.hresp=state==ERROR_FIRST || state==ERROR_LAST;
        response.hexokay=completed && !error && exclusive_ok;
    end

    always_ff @(posedge clk or negedge n_rst) begin
        if(!n_rst) begin
            state<=IDLE;
            command<='0;
            payload<=0;
            exclusive_ok<=0;
            reserved<=0;
            reservation<=0;
            reserve_size<=0;
            reserve_priv<=0;
        end
        else begin
            // HWDATA belongs to the data phase following address acceptance,
            // not to the address-phase snapshot in command.
            if(state==WRITE_DATA) begin
                payload<=request.hwdata;
                state<=ACCESS;
            end

            if(completed) begin
                if(error && !failed_sc) begin
                    state<=ERROR_FIRST;
                    reserved<=0;
                end
                else begin
                    state<=IDLE;

                    // Establish a reservation only after a successful eligible
                    // exclusive read; downstream errors discard any reservation.
                    if(lr_completing) begin
                        reserved<=1;
                        reservation<=command.haddr[31:4];
                        reserve_size<=command.hsize;
                        reserve_priv<=command.hprot[1];
                    end
                end
            end

            if(state==ERROR_FIRST) begin
                state<=ERROR_LAST;
            end

            // This later block overrides the default IDLE transition when the
            // completion edge also accepts a new address. IDLE and ERROR_LAST
            // can accept addresses too; IDLE/BUSY HTRANS values start no work.
            if(response.hready) begin
                state<=IDLE;
                if(request.htrans[1]) begin
                    command<=request;

                    // Only exclusives in installed RAM reach ACCESS, so
                    // eligibility depends on the reservation alone.
                    exclusive_ok<=EXCLUSIVES && request.hexcl &&
                        (!request.hwrite || (effective_reserved && effective_reservation==request.haddr[31:4] &&
                        effective_size==request.hsize && effective_priv==request.hprot[1]));

                    // Any accepted exclusive write consumes the reservation,
                    // even on failure; an ordinary write to the reserved granule
                    // also clears it at address capture.
                    if(request.hwrite && (request.hexcl ||
                        (effective_reserved && effective_reservation==request.haddr[31:4]))) begin
                        reserved<=0;
                    end

                    state<=refused ? ERROR_FIRST:(request.hwrite ? WRITE_DATA:ACCESS);
                end
            end
        end
    end
endmodule
