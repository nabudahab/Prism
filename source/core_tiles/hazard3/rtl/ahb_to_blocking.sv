`include "ahb5_pkg.vh"
`include "memory_map_pkg.vh"
`include "coherence_pkg.vh"

// AHB5 address/data phases to one cache_fabric_if.vh blocking channel.
// One transfer is held at a time on clk; n_rst asynchronously clears the
// command, reservation and line lock and suppresses fabric requests.
// EXCLUSIVES enables the reservation that HEXOKAY reports and the line lock
// that makes exclusives atomic against other harts and bus masters; with
// EXCLUSIVES=0, tie lock_wait, snooped and release_lock low and leave lock
// open. Completion depends on the fabric releasing wait and, for an
// exclusive, on the cache granting and releasing the lock.
// An exclusive transfer outside installed RAM receives an ERROR response
// without reaching the fabric.
// The manager issues an exclusive address only after the preceding exclusive
// data phase completes, as required by AHB5 exclusive-transfer spacing.
// lock, lock_wait, snooped and snooped_address follow dcache_if.vh for the
// cache that serves read and write; address is the locked address while
// lock is high. The reservation covers one coherence line, and a snoop of
// that line clears it.
// After an exclusive read, the lock stays held for at most HOLD_CYCLES clk
// cycles while the paired exclusive write to the same address is awaited.
// Any other access, or release_lock, ends the hold first.
// prepare announces each access on the edge before read or write first
// presents it, with its byte address and HSIZE, so a cache can start its
// lookup during the AHB address phase. It may be high while an access waits;
// the announcement holds only on an edge where no access is active or the
// active one completes without error. An exclusive that must first take the
// lock is not announced: it presents read or write unprepared once the lock
// is granted. The cache keeps an announcement until the next access starts,
// so prepare stays low while an exclusive waits for its lock or drains.
module ahb_to_blocking #(
    parameter bit EXCLUSIVES = 0,
    parameter int HOLD_CYCLES = 0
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
    input logic error,
    output logic lock, // to the cache: keep other requesters out of address's line
    input logic lock_wait, // from the cache: the lock is not in effect yet
    input logic snooped, // from the cache: another requester looks up snooped_address's line
    input logic [31:0] snooped_address,
    input logic release_lock // a fence or halt ends a hold
);
    localparam int LINE_W = coherence_pkg::LINE_OFFSET_W;

    // IDLE accepts NONSEQ/SEQ address/control on hready. WRITE_DATA captures
    // the following HWDATA phase; reads go directly to ACCESS. ACCESS holds
    // the registered command/payload until wait_request=0, and an exclusive
    // write also until the lock drains. ERROR_FIRST and ERROR_LAST issue
    // HRESP with HREADY low then high, with no fabric request.
    // Each burst beat is independent; hburst/hmastlock/hmaster add no fabric
    // lock or master-specific reservation. The master holds AHB fields under
    // backpressure according to their address/data phases.
    typedef enum logic [2:0] {IDLE,WRITE_DATA,ACCESS,ERROR_FIRST,ERROR_LAST} state_t;
    state_t state;
    ahb5_pkg::ahb_request_t command; // accepted address/control phase
    logic [31:0] payload; // captured write data, already in AHB byte lanes

    // Line lock for an exclusive command (dcache_if.vh):
    //   LOCK_IDLE  lock low. A lock starts only from here, so lock is low for
    //              at least one cycle between two locks.
    //   LOCK_WAIT  lock high until lock_wait falls with no snoop reported in
    //              that cycle; earlier snoops have then reached exclusive_ok
    //              and the reservation. The access may run in that cycle.
    //   LOCK_HELD  the exclusive read or write runs; after the read, the hold
    //              counts down while the paired write is awaited.
    //   LOCK_DRAIN the locked write has completed to the cache; HREADY waits
    //              for lock_wait to rise, when the write has reached the line.
    // A failed exclusive write, an error, an ended hold or release_lock
    // returns to LOCK_IDLE without a write.
    typedef enum logic [1:0] {LOCK_IDLE,LOCK_WAIT,LOCK_HELD,LOCK_DRAIN} lock_state_t;
    localparam int HOLD_W = $clog2(HOLD_CYCLES + 2);
    lock_state_t lock_state;
    logic [HOLD_W-1:0] hold_left; // cycles the held lock still awaits its write

    // exclusive_ok is eligibility captured for the current command; reserved
    // tracks the persistent reservation independently of that command.
    logic exclusive_ok;
    logic reserved;
    logic [31:LINE_W] reservation; // the reserved coherence line
    logic [2:0] reserve_size; // LR size that a successful SC must match
    logic reserve_priv; // LR HPROT privilege that SC must match
    logic failed_sc; // exclusive store rejected before issuing fabric work
    logic completed;
    logic malformed;
    logic refused; // address phase answered with ERROR, never issued to the fabric
    logic lr_completing;
    logic effective_reserved;
    logic [31:LINE_W] effective_reservation;
    logic [2:0] effective_size;
    logic effective_priv;
    logic read_offered; // a read address phase that issues on the next edge it is accepted
    logic write_staged; // the captured write issues after this edge
    logic accepting; // this edge captures a NONSEQ/SEQ address phase
    logic eligible; // the accepted address phase is an exclusive that this bridge may pass
    logic locked_command; // command is an exclusive that runs under the lock
    logic lock_ready; // command's locked access may be presented
    logic continues_lock; // the accepted address phase is the held read's paired write
    logic hold_ends; // the held lock ends without a write on this edge
    logic snoop_hits_reservation;
    logic snoop_hits_command;

    // Reject before issuing any downstream operation; supported accesses never
    // straddle a 32-bit AHB word or the containing 64-bit Prism beat.
    assign malformed=request.hsize>2 ||
        (request.hsize==2 && request.haddr[1:0]!=0) ||
        (request.hsize==1 && request.haddr[0]);
    // Hazard3 turns the ERROR into a load access fault for LR.W and a store
    // access fault for SC.W and the AMOs. An AMO's read is its first exclusive
    // transfer, so it never reaches a device.
    assign refused=malformed || (request.hexcl && !memory_map_pkg::is_reservable(request.haddr));
    assign failed_sc=command.hexcl && command.hwrite && !exclusive_ok;
    // With EXCLUSIVES=0, LR in installed RAM reads with HEXOKAY low and SC
    // there completes unsuccessfully without a fabric write, so neither locks.
    assign locked_command=EXCLUSIVES && command.hexcl && exclusive_ok;
    assign lock_ready=lock_state==LOCK_HELD || (lock_state==LOCK_WAIT && !lock_wait && !snooped);
    assign read = state == ACCESS && !command.hwrite && (!locked_command || lock_ready);
    assign write = state == ACCESS && command.hwrite && !failed_sc && (!locked_command || lock_ready);
    assign lock = lock_state != LOCK_IDLE;

    // A read issues on the edge that accepts its address, which IDLE and
    // ERROR_LAST do at once and ACCESS does on its completion edge. A write
    // issues after WRITE_DATA, so it is announced there from the command.
    // ERROR_FIRST and WRITE_DATA hold HREADY low and accept no address. In
    // ACCESS an exclusive without its lock presents no access, and a locked
    // write accepts an address only on the edge that ends its drain.
    // Any lock ends on the edge that accepts an ordinary read, so the read
    // runs unlocked.
    assign read_offered = request.htrans[1] && !request.hwrite && !refused &&
        !(EXCLUSIVES && request.hexcl) &&
        (state == IDLE || state == ERROR_LAST ||
            (state == ACCESS && (failed_sc || read || (write && !locked_command) ||
                (lock_state == LOCK_DRAIN && lock_wait))));
    assign write_staged = state == WRITE_DATA && !failed_sc && (!locked_command || lock_state == LOCK_HELD);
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
    // A locked write without error completes once lock_wait rises in LOCK_DRAIN.
    assign completed=state==ACCESS && (failed_sc ||
        ((read || write) && !wait_request && (error || !(write && locked_command))) ||
        (lock_state==LOCK_DRAIN && lock_wait));

    // Address capture can coincide with an LR completion. The completing LR
    // replaces the old reservation before an adjacent ordinary store tests it.
    assign lr_completing=completed && !error && command.hexcl && !command.hwrite && exclusive_ok;
    assign effective_reserved=lr_completing || reserved;
    assign effective_reservation=lr_completing ? command.haddr[31:LINE_W]:reservation;
    assign effective_size=lr_completing ? command.hsize:reserve_size;
    assign effective_priv=lr_completing ? command.hprot[1]:reserve_priv;
    assign snoop_hits_reservation=snooped && snooped_address[31:LINE_W]==effective_reservation;
    assign snoop_hits_command=snooped && snooped_address[31:LINE_W]==command.haddr[31:LINE_W];

    always_comb begin
        response='0;

        // Return the addressed AHB word without byte extraction/sign extension;
        // the CPU performs subword selection. Fabric errors delay AHB completion
        // until ERROR_LAST rather than acknowledging the failing ACCESS cycle.
        response.hrdata=command.haddr[2] ? read_data[63:32]:read_data[31:0];
        response.hready=state==IDLE || state==ERROR_LAST || (completed && !(error && !failed_sc && (read || write)));
        response.hresp=state==ERROR_FIRST || state==ERROR_LAST;
        response.hexokay=completed && !(error && (read || write)) && exclusive_ok;
    end

    assign accepting=response.hready && request.htrans[1];
    // Only exclusives in installed RAM reach ACCESS, so eligibility depends
    // on the reservation alone. A snoop on this edge already clears it.
    assign eligible=EXCLUSIVES && request.hexcl && !refused &&
        (!request.hwrite || (effective_reserved && !snoop_hits_reservation &&
        effective_reservation==request.haddr[31:LINE_W] &&
        effective_size==request.hsize && effective_priv==request.hprot[1]));
    assign continues_lock=lock_ready && request.hexcl && request.hwrite &&
        request.haddr==command.haddr && eligible;
    // A zero hold releases on the LR completion edge. Otherwise the edge
    // with one cycle left is the last chance to accept the paired write.
    assign hold_ends=lock_ready && !command.hwrite && response.hready &&
        !(accepting && continues_lock) &&
        (accepting || release_lock || HOLD_CYCLES==0 || (state==IDLE && hold_left==1));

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
            lock_state<=LOCK_IDLE;
            hold_left<=0;
        end
        else begin
            // HWDATA belongs to the data phase following address acceptance,
            // not to the address-phase snapshot in command.
            if(state==WRITE_DATA) begin
                payload<=request.hwdata;
                state<=ACCESS;
            end

            // A snoop of the waiting exclusive write's line before the lock
            // is granted fails that write, as it clears the reservation.
            if(command.hexcl && command.hwrite && (state==WRITE_DATA || state==ACCESS) &&
                    (lock_state==LOCK_IDLE || lock_state==LOCK_WAIT) && snoop_hits_command) begin
                exclusive_ok<=0;
            end

            if(completed) begin
                if(error && !failed_sc && (read || write)) begin
                    state<=ERROR_FIRST;
                    reserved<=0;
                end
                else begin
                    state<=IDLE;

                    // Establish a reservation only after a successful eligible
                    // exclusive read; downstream errors discard any reservation.
                    if(lr_completing) begin
                        reserved<=1;
                        reservation<=command.haddr[31:LINE_W];
                        reserve_size<=command.hsize;
                        reserve_priv<=command.hprot[1];
                    end
                end
            end

            if(state==ERROR_FIRST) begin
                state<=ERROR_LAST;
            end

            // A snoop of the reserved line clears the reservation, including
            // one that an LR establishes on this edge.
            if(snoop_hits_reservation) begin
                reserved<=0;
            end

            // This later block overrides the default IDLE transition when the
            // completion edge also accepts a new address. IDLE and ERROR_LAST
            // can accept addresses too; IDLE/BUSY HTRANS values start no work.
            if(accepting) begin
                command<=request;
                exclusive_ok<=eligible;

                // Any accepted exclusive write consumes the reservation,
                // even on failure; an ordinary write to the reserved line
                // also clears it at address capture.
                if(request.hwrite && (request.hexcl ||
                    (effective_reserved && effective_reservation==request.haddr[31:LINE_W]))) begin
                    reserved<=0;
                end

                state<=refused ? ERROR_FIRST:(request.hwrite ? WRITE_DATA:ACCESS);
            end
            else if(response.hready) begin
                state<=IDLE;
            end

            // Lock transitions. An exclusive starts its lock on the edge that
            // accepts it or, after a lock ends on that edge, on a later edge.
            // Once granted, a completed locked write drains; otherwise an
            // error, a failed write or an ended hold drops the lock, and the
            // lock is held.
            case(lock_state)
                LOCK_IDLE: begin
                    if(accepting ? eligible : (locked_command && (state==WRITE_DATA || state==ACCESS))) begin
                        lock_state<=LOCK_WAIT;
                    end
                end

                LOCK_WAIT, LOCK_HELD: begin
                    if(!lock_ready) begin
                        if(completed) begin
                            lock_state<=LOCK_IDLE;
                        end
                    end
                    else if(write && !wait_request && !error) begin
                        lock_state<=LOCK_DRAIN;
                    end
                    else if(completed && (error || failed_sc)) begin
                        lock_state<=LOCK_IDLE;
                    end
                    else if(hold_ends) begin
                        lock_state<=LOCK_IDLE;
                    end
                    else begin
                        lock_state<=LOCK_HELD;
                    end
                end

                LOCK_DRAIN: begin
                    if(completed) begin
                        lock_state<=LOCK_IDLE;
                    end
                end

                default: begin
                    lock_state<=LOCK_IDLE;
                end
            endcase

            // The hold starts when the locked read completes and counts down
            // only while no transfer is active.
            if(lr_completing) begin
                hold_left<=HOLD_W'(HOLD_CYCLES);
            end
            else if(lock_state==LOCK_HELD && state==IDLE && hold_left!=0) begin
                hold_left<=hold_left-1'b1;
            end
        end
    end
endmodule
