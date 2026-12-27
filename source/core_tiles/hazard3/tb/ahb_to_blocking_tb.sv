`timescale 1ns/1ps
`include "ahb5_pkg.vh"
`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"
// ahb_to_blocking with EXCLUSIVES=1, driven by a one-transfer AHB master task
// (beat) and directed overlapping phases. The fabric model returns constant read
// data, errors at 0xdead0000 or while inject_error is set, and counts completed
// writes; the bench raises wait_request to apply backpressure. Checks word-lane
// selection, byte-lane placement of a narrow write, two-cycle error responses
// for a fabric error and a misaligned word, LR/SC success, SC failure without a
// write after a consumed reservation, an ordinary write to the reserved 16-byte
// granule or an LR to RAM that the fabric errors, a command held under
// backpressure, a write data phase overlapping the next address phase, an SC
// address after its LR data phase completes, BUSY address phases starting no
// fabric access, reset discarding a backpressured write, and an SC passing
// only at its LR's size after ordinary transfers of another size, including
// one whose completion edge captures the SC address. Two-beat INCR bursts
// (write, then read) check that each SEQ address phase issues its own fabric
// access. An SC fails without a write when its HPROT[1] privilege differs from
// the LR's, and after a failed SC to another granule, which consumes the
// reservation. The last installed RAM word reserves. An LR or SC beyond
// installed RAM, at the MMIO base or at the ROM base receives an ERROR without
// a fabric access, though the fabric model would complete those addresses
// without error. HEXOKAY stays low on every ERROR completion edge;
// during an errored fabric beat HREADY is low, so HEXOKAY is unsampled there.
// An undefined-length INCR write burst ends with BUSY at the reserved granule,
// then IDLE: the NONSEQ write keeps the HWDATA of its data phase, which
// overlaps the BUSY phase, and the LR's reservation survives for its SC. Trial
// 0 completes that write without backpressure; trial 1 holds wait_request.
// A failed SC completes while wait_request stays high, because a fabric
// samples wait only with an active request. Every fabric access other than
// a locked exclusive must follow a prepare announcement of its byte address
// and HSIZE on the edge before, and every announcement that holds must be
// followed by its access.
// The lock model grants lock_wait grant_delay cycles after lock rises and
// raises it drain_delay cycles after the locked write. Monitors check that
// exclusives reach the fabric only under a granted lock, that the locked
// line holds while lock is high, and that a locked write completes and
// releases the lock only once lock_wait rises. Lock trials check an SC
// continuing its LR's lock within the hold, the hold expiring and
// release_lock ending it with the reservation kept, a snoop of the reserved
// line failing the SC while one of the next line does not, a snoop on the
// SC's address-phase edge or while it waits for its lock failing it without a
// write, an LR to another line taking a lock of its own, and an ordinary read
// whose address phase overlaps an LR or SC that waits for its lock or drain.
// Run: make sim source/core_tiles/hazard3/core.toml BENCH=ahb_to_blocking_tb
module ahb_to_blocking_tb;
    logic clk=0;
    logic n_rst=0;
    always #5 clk=!clk;
    ahb5_pkg::ahb_request_t request;
    ahb5_pkg::ahb_response_t response;
    logic read;
    logic write;
    logic [31:0] address;
    logic [63:0] write_data;
    logic [63:0] read_data;
    logic [7:0] mask;
    logic wait_request=0;
    logic inject_error=0; // fabric error at any address, including RAM
    logic error;
    int writes=0;
    int reads=0;
    logic [31:0] last_write_address;
    logic [63:0] last_write_data;
    logic prepare;
    logic [31:0] prepare_address;
    logic [2:0] prepare_size;
    logic announced=0; // prepare held on the previous edge
    logic [31:0] announced_address;
    logic [2:0] announced_size;
    logic access_waiting=0; // an access stays active after the previous edge
    assign read_data=64'h1122334455667788;
    assign error=(read || write) && (address==32'hdead0000 || inject_error);
    localparam int HOLD_CYCLES=4;
    logic lock;
    logic lock_wait;
    logic snooped=0;
    logic [31:0] snooped_address=0;
    logic release_lock=0;
    int grant_delay=2; // cycles from lock rising to lock_wait falling
    int drain_delay=1; // cycles from the locked write to lock_wait rising
    int lock_age=0; // cycles lock has been high
    logic lock_written=0; // the locked write has completed
    int lock_drain=0; // cycles since the locked write
    logic locked_before=0; // lock on the previous edge
    logic [31:4] lock_line; // the locked line
    logic draining=0; // the locked write awaited lock_wait on the previous edge
    int lock_rises=0;
    int unannounced=0; // locked exclusives issued without an announcement
    assign lock_wait=!lock || lock_age<grant_delay || (lock_written && lock_drain>=drain_delay);
    ahb_to_blocking #(.EXCLUSIVES(1), .HOLD_CYCLES(HOLD_CYCLES)) DUT(.*);

    // Cache lock model (dcache_if.vh) and its contract checks.
    always @(posedge clk) begin
        if(!lock) begin
            lock_age<=0;
            lock_written<=0;
            lock_drain<=0;
        end
        else begin
            lock_age<=lock_age+1;
            if(write && !wait_request && !error) begin
                lock_written<=1;
            end
            if(lock_written) begin
                lock_drain<=lock_drain+1;
            end
        end
    end

    always @(posedge clk) begin
        if(!n_rst) begin
            locked_before<=0;
            draining<=0;
        end
        else begin
            if(lock && locked_before) begin
                assert(address[31:4]==lock_line)
                    else $fatal(1,"Locked address %x left line %x",address,{lock_line,4'b0});
            end
            if((read || write) && DUT.command.hexcl) begin
                assert(lock && !lock_wait)
                    else $fatal(1,"Exclusive %x reached the fabric without a granted lock",address);
            end
            if(lock && lock_written && !lock_wait) begin
                assert(!response.hready)
                    else $fatal(1,"Locked write completed before lock_wait rose");
            end
            assert(lock || !draining)
                else $fatal(1,"Lock dropped before the locked write reached the line");
            if(lock && !locked_before) begin
                lock_rises++;
                lock_line<=address[31:4];
            end
            locked_before<=lock;
            draining<=lock && lock_written && !lock_wait;
        end
    end

    // Every access is announced on the edge before its first cycle with the
    // byte address and HSIZE it then issues; an announcement holds only on an
    // edge with no active access or a completion without error, and the cache
    // keeps it until an access starts.
    always @(posedge clk) begin
        if(!n_rst) begin
            announced<=0;
            access_waiting<=0;
        end
        else begin
            if((read || write) && !access_waiting &&
                    !(announced && announced_address==DUT.command.haddr && announced_size==DUT.command.hsize)) begin
                assert(lock && DUT.command.hexcl)
                    else $fatal(1,"Access %x issued without its announcement",DUT.command.haddr);
                unannounced++;
            end
            assert(!announced || ((read || write) && announced_address==DUT.command.haddr &&
                announced_size==DUT.command.hsize))
                else $fatal(1,"Announcement of %x not followed by its access",announced_address);
            access_waiting<=(read || write) && wait_request;
            announced<=prepare && (!(read || write) || (!wait_request && !error));
            announced_address<=prepare_address;
            announced_size<=prepare_size;
        end
    end

    always @(posedge clk) begin
        if(write && !wait_request && !error) begin
            writes++;
            last_write_address<=address;
            last_write_data<=write_data;
        end
        if(read && !wait_request && !error) begin
            reads++;
        end
    end
    // One NONSEQ transfer: address phase, then data phase until HREADY.
    task automatic beat(input bit wr,
        input logic [31:0] addr,
        input logic [31:0] data=0, // HWDATA, already in AHB byte lanes
        input logic [2:0] size=2, // HSIZE: 0 byte, 1 halfword, 2 word
        input bit fail=0, // expect a two-cycle ERROR response
        input bit exclusive=0, // HEXCL: LR for reads, SC for writes
        input bit exokay=0, // expected HEXOKAY
        input logic [3:0] prot=3); // HPROT: 3 privileged data, 1 unprivileged data
        int errors;
        @(negedge clk);
        request='0;
        request.htrans=2; // NONSEQ
        request.haddr=addr;
        request.hwrite=wr;
        request.hsize=size;
        request.hprot=prot; // an SC must match its LR's HPROT[1]
        request.hexcl=exclusive;
        @(posedge clk);
        assert(response.hready)
            else $fatal;
        @(negedge clk);
        request.htrans=0;
        request.hwdata=data;
        errors=0;
        do begin
            @(posedge clk);
            if(response.hresp) begin
                errors++;
            end
        end while(!response.hready);
        assert(response.hresp==fail && errors==(fail ? 2:0))
            else $fatal(1,"AHB error phase %x count=%d",addr,errors);
        if(fail) begin
            assert(!response.hexokay)
                else $fatal(1,"HEXOKAY on an ERROR completion %x",addr);
        end
        else begin
            assert(response.hexokay==exokay)
                else $fatal(1,"Exclusive %x",addr);
            if(!wr) begin
                assert(response.hrdata==(addr[2] ? 32'h11223344:32'h55667788))
                    else $fatal(1,"Read lane");
            end
        end
        @(negedge clk);
        request='0;
    endtask
    initial begin
        int writes_mark;
        int reads_mark;
        int locks_mark; // lock_rises before a lock trial
        logic [31:0] ram_last_word;
        logic [31:0] ram_beyond;
        logic [31:0] outside[3]; // exclusive addresses outside installed RAM
        request='0;
        repeat(3) begin
            @(negedge clk);
        end

        n_rst=1;
        beat(0,'h80000000);
        beat(0,'h80000004);
        beat(1,'h80000004,'h89abcdef);
        assert(writes==1)
            else $fatal;
        // BUSY (HTRANS=01) carries an address and control but starts no
        // transfer, so neither a read nor a write reaches the fabric.
        for(int busy_write=0; busy_write<2; busy_write++) begin
            @(negedge clk);
            request='0;
            request.htrans=1; // BUSY
            request.haddr='h80000000;
            request.hwrite=1'(busy_write);
            request.hsize=2;
            request.hprot=3;
            repeat(3) begin
                @(posedge clk);
                assert(response.hready && !response.hresp)
                    else $fatal(1,"BUSY phase stalled or errored");
                @(negedge clk);
                assert(!read && !write)
                    else $fatal(1,"BUSY phase issued a fabric access");
            end
            request='0;
        end
        assert(writes==1)
            else $fatal(1,"BUSY phase wrote data");
        // Narrow writes preserve the native byte lanes and upper beat half.
        fork
            beat(1,'h80000006,'h00aa0000,0);
            begin
                wait(write);
                #1;
                assert(mask==8'h40 && write_data==64'h00aa000000000000)
                    else $fatal(1,"Byte lanes");
            end

        join
        beat(0,'hdead0000,0,2,1); // fabric error
        beat(0,'h80000002,0,2,1); // misaligned word: rejected before the fabric
        beat(0,'h80000000,0,2,0,1,1); // LR
        beat(1,'h80000000,'h1234,2,0,1,1); // SC succeeds and consumes the reservation
        beat(1,'h80000000,'hffff,2,0,1,0); // SC fails
        assert(writes==3)
            else $fatal(1,"Failed SC wrote data");
        beat(0,'h80000000,0,2,0,1,1); // LR
        beat(1,'h80000004,0); // ordinary write to the same 16-byte granule
        beat(1,'h80000000,0,2,0,1,0); // SC fails
        // An eligible RAM LR that the fabric errors leaves no reservation, so
        // the SC to its address fails without a fabric write.
        inject_error=1;
        beat(0,'h80000010,0,2,1,1); // LR with an ERROR response
        inject_error=0;
        beat(1,'h80000010,'h5555,2,0,1,0); // SC fails
        assert(writes==4)
            else $fatal(1,"SC after an errored LR wrote data");
        // Pending payload/address must stay stable through arbitrary backpressure.
        wait_request=1;
        fork
            beat(1,'h80000008,'hfedcba98);
            begin
                wait(write);
                repeat(8) begin
                    @(negedge clk);
                    assert(address=='h80000008 && write_data==64'hfedcba98 && !response.hready)
                        else $fatal(1,"Held command changed");
                end
                wait_request=0;
            end

        join
        assert(writes==5)
            else $fatal(1,"Duplicate/omitted writes %d",writes);
        // Three address phases: read, then write, then read. The write payload
        // arrives after its address and must not use the third transfer's data.
        @(negedge clk);
        request='0;
        request.haddr='h80000000;
        request.hsize=2;
        request.htrans=2;
        request.hprot=3;
        @(posedge clk);
        @(negedge clk);
        request.haddr='h80000004;
        request.hwrite=1;
        @(posedge clk);
        assert(response.hready && response.hrdata=='h55667788)
            else $fatal;
        @(negedge clk);
        request.haddr='h80000008;
        request.hwrite=0;
        request.hwdata='hdeadbeef;
        @(posedge clk);
        assert(!response.hready)
            else $fatal;
        @(negedge clk);
        assert(write && write_data==64'hdeadbeef00000000 && mask=='hf0)
            else $fatal(1,"Pipelined data phase");
        @(posedge clk);
        assert(response.hready)
            else $fatal;
        @(negedge clk);
        request.htrans=0;
        @(posedge clk);
        assert(response.hready && response.hrdata=='h55667788)
            else $fatal;
        @(negedge clk);
        request='0;
        assert(writes==6)
            else $fatal;
        // Exclusive addresses follow the preceding exclusive data phase.
        request.haddr='h80000000;
        request.hsize=2;
        request.htrans=2;
        request.hprot=3;
        request.hexcl=1;
        @(posedge clk);
        @(negedge clk);
        request.htrans=0;
        do begin
            @(posedge clk);
        end while(!response.hready);
        assert(response.hexokay)
            else $fatal;
        @(negedge clk);
        request.htrans=2;
        request.hwrite=1;
        @(posedge clk);
        assert(response.hready && !response.hresp)
            else $fatal;
        @(negedge clk);
        request.htrans=0;
        request.hwdata='habcdef01;
        do begin
            @(posedge clk);
        end while(!response.hready);
        assert(response.hexokay)
            else $fatal(1,"LR/SC with legal exclusive spacing");
        @(negedge clk);
        request='0;
        assert(writes==7)
            else $fatal;
        // Reset discards a captured, backpressured write.
        wait_request=1;
        request.haddr='h80000010;
        request.hsize=2;
        request.htrans=2;
        request.hwrite=1;
        @(posedge clk);
        @(negedge clk);
        request.htrans=0;
        request.hwdata='hffffffff;
        @(posedge clk);
        @(negedge clk);
        assert(write)
            else $fatal;
        n_rst=0;
        repeat(2) begin
            @(negedge clk);
        end

        request='0;
        wait_request=0;
        n_rst=1;
        repeat(2) begin
            @(negedge clk);
        end

        assert(!write && writes==7 && response.hready)
            else $fatal(1,"Reset leaked a pending store");
        // Ordinary transfers of another size to other granules leave the LR's
        // size in force: the SC matching the LR size succeeds and one of the
        // intervening size fails without a fabric write. Each pair runs with
        // the intervening transfer completed first, then with its completion
        // edge capturing the SC address.
        beat(0,'h80000020,0,1,0,1,1); // LR halfword
        beat(0,'h80000040,0,2); // ordinary word read
        beat(1,'h80000044,'h1,0); // ordinary byte write
        beat(1,'h80000020,'h2222,1,0,1,1); // SC halfword succeeds
        assert(writes==9)
            else $fatal(1,"Matched SC after unrelated transfers did not write");
        beat(0,'h80000030,0,2,0,1,1); // LR word
        beat(0,'h80000048,0,0); // ordinary byte read
        beat(1,'h80000030,'h33,0,0,1,0); // SC byte fails
        assert(writes==9)
            else $fatal(1,"SC with the intervening transfer's size wrote data");
        // Trial 0: SC at the LR size; trial 1: SC at the ordinary read's size.
        for(int trial=0; trial<2; trial++) begin
            int writes_before;
            bit matched;
            logic [2:0] lr_size;
            logic [2:0] other_size;
            logic [2:0] sc_size;
            matched=trial==0;
            lr_size=matched ? 3'd1:3'd2;
            other_size=matched ? 3'd2:3'd0;
            sc_size=matched ? lr_size:other_size;
            beat(0,'h80000020,0,lr_size,0,1,1); // LR
            writes_before=writes;
            @(negedge clk);
            request='0;
            request.htrans=2; // NONSEQ ordinary read to another granule
            request.haddr='h80000040;
            request.hsize=other_size;
            request.hprot=3;
            @(posedge clk);
            @(negedge clk);
            request.htrans=2; // NONSEQ SC address during the read data phase
            request.haddr='h80000020;
            request.hwrite=1;
            request.hsize=sc_size;
            request.hexcl=1;
            @(posedge clk);
            assert(response.hready && !response.hresp)
                else $fatal(1,"Ordinary read did not complete with the SC address");
            @(negedge clk);
            request.htrans=0;
            request.hwdata='h4444;
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp && response.hexokay==matched)
                else $fatal(1,"SC after adjacent ordinary read matched=%0d hexokay=%0d",matched,response.hexokay);
            @(negedge clk);
            request='0;
            assert(writes==writes_before+int'(matched))
                else $fatal(1,"SC after adjacent ordinary read matched=%0d writes=%0d",matched,writes-writes_before);
        end
        // Trial 0: write burst; trial 1: read burst. The SEQ address phase
        // overlaps the NONSEQ data phase and is held until that beat completes.
        for(int trial=0; trial<2; trial++) begin
            bit burst_write;
            burst_write=trial==0;
            writes_mark=writes;
            reads_mark=reads;
            @(negedge clk);
            request='0;
            request.htrans=2; // NONSEQ
            request.hburst=1; // INCR
            request.haddr='h80000080;
            request.hwrite=burst_write;
            request.hsize=2;
            request.hprot=3;
            @(posedge clk);
            @(negedge clk);
            request.htrans=3; // SEQ
            request.haddr='h80000084;
            request.hwdata='h0000aaaa;
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp && (burst_write || response.hrdata=='h55667788))
                else $fatal(1,"Burst NONSEQ beat write=%0d",burst_write);
            @(negedge clk);
            request.htrans=0;
            request.hwdata='h0000bbbb;
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp && (burst_write || response.hrdata=='h11223344))
                else $fatal(1,"Burst SEQ beat read lane");
            @(negedge clk);
            request='0;
            if(burst_write) begin
                assert(writes==writes_mark+2 && reads==reads_mark &&
                    last_write_address=='h80000080 && last_write_data==64'h0000bbbb00000000)
                    else $fatal(1,"SEQ write beat writes=%0d address=%x",writes-writes_mark,last_write_address);
            end
            else begin
                assert(reads==reads_mark+2 && writes==writes_mark)
                    else $fatal(1,"SEQ read beat reads=%0d",reads-reads_mark);
            end
        end
        // An SC whose privilege differs from its LR's fails without a write.
        writes_mark=writes;
        beat(0,'h80000050,0,2,0,1,1); // privileged LR
        beat(1,'h80000050,'h6666,2,0,1,0,1); // unprivileged SC fails
        beat(0,'h80000050,0,2,0,1,1,1); // unprivileged LR
        beat(1,'h80000050,'h6666,2,0,1,0); // privileged SC fails
        assert(writes==writes_mark)
            else $fatal(1,"SC with another privilege wrote data");
        // A failed SC to another granule consumes the LR's reservation.
        beat(0,'h80000060,0,2,0,1,1); // LR
        beat(1,'h80000070,'h7777,2,0,1,0); // SC to another granule fails
        beat(1,'h80000060,'h7777,2,0,1,0); // SC to the LR address fails
        assert(writes==writes_mark)
            else $fatal(1,"SC after a failed SC to another granule wrote data");
        // Exclusives run only in installed RAM. The fabric model completes the
        // other addresses without an error, so the ERROR comes from the bridge.
        ram_last_word=memory_map_pkg::RAM_BASE+soc_config_pkg::RAM_BYTES-4;
        ram_beyond=memory_map_pkg::RAM_BASE+soc_config_pkg::RAM_BYTES;
        beat(0,ram_last_word,0,2,0,1,1); // LR of the last installed word
        beat(1,ram_last_word,'h8888,2,0,1,1); // SC succeeds
        assert(writes==writes_mark+1)
            else $fatal(1,"SC to the last installed RAM word did not write");
        reads_mark=reads;
        outside[0]=ram_beyond;
        outside[1]=memory_map_pkg::MMIO_BASE;
        outside[2]=memory_map_pkg::BOOT_ROM_BASE;
        foreach(outside[i]) begin
            beat(0,outside[i],0,2,1,1); // LR: ERROR
            beat(1,outside[i],'h9999,2,1,1); // SC: ERROR
        end

        assert(writes==writes_mark+1 && reads==reads_mark)
            else $fatal(1,"Exclusive outside installed RAM reached the fabric");
        // Trial 0: no backpressure; trial 1: wait_request holds the write.
        for(int trial=0; trial<2; trial++) begin
            bit stalled;
            stalled=trial==1;
            writes_mark=writes;
            beat(0,'h800000a0,0,2,0,1,1); // LR
            @(negedge clk);
            request='0;
            request.htrans=2; // NONSEQ write to the granule below the LR's
            request.hburst=1; // INCR
            request.haddr='h8000009c;
            request.hwrite=1;
            request.hsize=2;
            request.hprot=3;
            wait_request=stalled;
            @(posedge clk);
            assert(response.hready)
                else $fatal(1,"Burst write address phase stalled");
            @(negedge clk);
            request.htrans=1; // BUSY: the next burst address is in the reserved granule
            request.haddr='h800000a0;
            request.hwdata='hc0ffee00;
            if(stalled) begin
                repeat(4) begin
                    @(posedge clk);
                    assert(!response.hready)
                        else $fatal(1,"Backpressured write completed early");
                    @(negedge clk);
                    assert(write && address=='h80000098 && mask==8'hf0 && write_data==64'hc0ffee0000000000)
                        else $fatal(1,"Write overlapping BUSY lost its data phase");
                end
                wait_request=0;
            end
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp)
                else $fatal(1,"Write overlapping BUSY errored");
            @(negedge clk);
            request.htrans=0; // IDLE ends the undefined-length burst
            request.hburst=0;
            request.hwdata='hbadbad00;
            @(posedge clk);
            @(negedge clk);
            request='0;
            assert(writes==writes_mark+1 && last_write_address=='h80000098 &&
                last_write_data==64'hc0ffee0000000000)
                else $fatal(1,"Write overlapping BUSY trial=%0d writes=%0d data=%x",trial,writes-writes_mark,last_write_data);
            beat(1,'h800000a0,'h0000abab,2,0,1,1); // SC succeeds
            assert(writes==writes_mark+2)
                else $fatal(1,"BUSY write address cleared the reservation trial=%0d",trial);
        end
        // A failed SC creates no fabric request, so it completes with
        // wait_request high; the fabric would never release it.
        writes_mark=writes;
        beat(0,'h800000b0,0,2,0,1,1); // LR word
        @(negedge clk);
        request='0;
        request.htrans=2; // NONSEQ byte SC fails on the size mismatch
        request.haddr='h800000b0;
        request.hwrite=1;
        request.hsize=0;
        request.hprot=3;
        request.hexcl=1;
        wait_request=1;
        @(posedge clk);
        assert(response.hready)
            else $fatal(1,"Failed SC address phase stalled");
        @(negedge clk);
        request.htrans=0;
        request.hwdata='h000000bb;
        begin
            int edges;
            edges=0;
            do begin
                @(posedge clk);
                edges++;
                assert(edges<8)
                    else $fatal(1,"Failed SC waited on the fabric");
                assert(!write)
                    else $fatal(1,"Failed SC requested a fabric write");
            end while(!response.hready);
        end
        assert(!response.hresp && !response.hexokay)
            else $fatal(1,"Failed SC under wait_request");
        @(negedge clk);
        request='0;
        wait_request=0;
        assert(!write && writes==writes_mark)
            else $fatal(1,"Failed SC under wait_request wrote data");
        // An SC within the hold continues its LR's lock through its drain,
        // and the SC is announced.
        drain_delay=3;
        writes_mark=writes;
        locks_mark=lock_rises;
        begin
            int unannounced_mark;
            unannounced_mark=unannounced;
            beat(0,'h800000c0,0,2,0,1,1); // LR
            beat(1,'h800000c0,'h1,2,0,1,1); // SC succeeds
            @(posedge clk);
            @(negedge clk);
            assert(writes==writes_mark+1 && lock_rises==locks_mark+1 && unannounced==unannounced_mark+1 && !lock)
                else $fatal(1,"SC within the hold: writes=%0d locks=%0d unannounced=%0d",
                    writes-writes_mark,lock_rises-locks_mark,unannounced-unannounced_mark);
        end
        drain_delay=1;
        // The hold expires, or release_lock ends it, without clearing the
        // reservation; the SC then takes a lock of its own.
        for(int trial=0; trial<2; trial++) begin
            writes_mark=writes;
            locks_mark=lock_rises;
            beat(0,'h800000d0,0,2,0,1,1); // LR
            if(trial==0) begin
                // beat returns on the first falling edge after LR completion.
                repeat(HOLD_CYCLES) begin
                    assert(lock)
                    else begin
                        $fatal(1,"LR lock expired early");
                    end
                    @(negedge clk);
                end
            end
            else begin
                assert(lock)
                    else $fatal(1,"LR lock not held");
                release_lock=1;
                @(negedge clk);
                release_lock=0;
            end
            assert(!lock)
                else $fatal(1,"Hold not ended trial=%0d",trial);
            beat(1,'h800000d0,'h2,2,0,1,1); // SC succeeds
            assert(writes==writes_mark+1 && lock_rises==locks_mark+2)
                else $fatal(1,"SC after the hold trial=%0d writes=%0d locks=%0d",
                    trial,writes-writes_mark,lock_rises-locks_mark);
        end
        // A snoop of the reserved line fails the SC; one of the next line
        // does not. The hold has expired, so the snooped line is unlocked.
        for(int trial=0; trial<2; trial++) begin
            bit same_line;
            same_line=trial==0;
            writes_mark=writes;
            beat(0,'h80000100,0,2,0,1,1); // LR
            repeat(HOLD_CYCLES+3) begin
                @(negedge clk);
            end

            snooped=1;
            snooped_address=same_line ? 'h8000010c:'h80000110;
            @(negedge clk);
            snooped=0;
            beat(1,'h80000100,'h3,2,0,1,!same_line); // SC
            assert(writes==writes_mark+int'(!same_line))
                else $fatal(1,"SC after a snoop same_line=%0d writes=%0d",same_line,writes-writes_mark);
        end
        // A snoop on the edge that accepts the SC's address fails the SC.
        writes_mark=writes;
        beat(0,'h80000140,0,2,0,1,1); // LR
        repeat(HOLD_CYCLES+3) begin
            @(negedge clk);
        end

        fork
            beat(1,'h80000140,'h6,2,0,1,0); // SC fails
            begin
                @(negedge clk);
                snooped=1;
                snooped_address='h8000014c;
                @(negedge clk);
                snooped=0;
            end

        join
        assert(writes==writes_mark)
            else $fatal(1,"SC snooped on its address-phase edge wrote data");
        // A snoop of the line while the SC waits for its lock fails the SC
        // without a fabric write.
        grant_delay=6;
        writes_mark=writes;
        beat(0,'h80000180,0,2,0,1,1); // LR
        repeat(HOLD_CYCLES+3) begin
            @(negedge clk);
        end

        fork
            beat(1,'h80000180,'h4,2,0,1,0); // SC fails
            begin
                wait(lock);
                @(negedge clk);
                snooped=1;
                snooped_address='h80000184;
                @(negedge clk);
                snooped=0;
            end

        join
        assert(writes==writes_mark)
            else $fatal(1,"SC snooped while waiting for its lock wrote data");
        grant_delay=2;
        // An LR to another line ends the hold; each LR takes its own lock.
        locks_mark=lock_rises;
        beat(0,'h800001c0,0,2,0,1,1); // LR
        beat(0,'h800001d0,0,2,0,1,1); // LR to the next line
        beat(1,'h800001d0,'h5,2,0,1,1); // SC succeeds
        assert(lock_rises==locks_mark+2)
            else $fatal(1,"LR to another line kept the lock locks=%0d",lock_rises-locks_mark);
        // An ordinary read's address phase waits behind an LR (trial 0) or an
        // SC whose hold has expired (trial 1), through the lock's grant and drain.
        grant_delay=4;
        drain_delay=3;
        for(int trial=0; trial<2; trial++) begin
            if(trial==1) begin
                repeat(HOLD_CYCLES+3) begin
                    @(negedge clk);
                end

            end
            writes_mark=writes;
            reads_mark=reads;
            @(negedge clk);
            request='0;
            request.htrans=2; // NONSEQ exclusive
            request.haddr='h80000200;
            request.hwrite=trial==1;
            request.hsize=2;
            request.hprot=3;
            request.hexcl=1;
            @(posedge clk);
            assert(response.hready)
                else $fatal(1,"Exclusive address phase stalled trial=%0d",trial);
            @(negedge clk);
            request.haddr='h80000244; // NONSEQ read of another line
            request.hwrite=0;
            request.hexcl=0;
            request.hwdata='h7;
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp && response.hexokay && (trial==1 || response.hrdata==32'h55667788))
                else $fatal(1,"Exclusive ahead of a read trial=%0d hexokay=%0b",trial,response.hexokay);
            @(negedge clk);
            request='0;
            do begin
                @(posedge clk);
            end while(!response.hready);
            assert(!response.hresp && !response.hexokay && response.hrdata==32'h11223344)
                else $fatal(1,"Read behind an exclusive trial=%0d data=%x",trial,response.hrdata);
            @(negedge clk);
            assert(writes==writes_mark+trial && reads==reads_mark+2-trial)
                else $fatal(1,"Accesses trial=%0d writes=%0d reads=%0d",trial,writes-writes_mark,reads-reads_mark);
        end
        $display("PASS Hazard3 adapter: I/D words, narrow lanes, data phase, stalls, errors, LR/SC and line locks");
        $finish;
    end
    initial begin
        repeat(3000) begin
            @(posedge clk);
        end

        $fatal(1,"Adapter timeout");
    end
endmodule
