`include "mmio_if.vh"
// mmio_cdc between a CPU clock whose half-period is 4, 17 or 137 ns and which the
// bench can stop, and a 100 MHz peripheral clock. The device model raises ready
// after three wait cycles, errors when address[7] is set and returns write_data
// XOR {address, byte_enable}. Checks that the request stays stable while the
// device waits, that each access reaches the device exactly once, that read data
// and error arrive together, that a host holding valid across each completion
// edge receives each request's own response, that a reset during a pending
// request recovers, and that a stopped CPU clock neither repeats the access nor
// loses the response.
// Run: make sim source/soc/component.toml BENCH=mmio_cdc_tb
module mmio_cdc_tb;
    logic cpu_clk=0;
    logic peripheral_clk=0;
    logic n_rst=0;
    int cpu_half_period=4;
    bit pause_cpu=0;
    always begin
        #(cpu_half_period);
        if (!pause_cpu) begin
            cpu_clk=~cpu_clk;
        end
    end
    always #5 peripheral_clk=~peripheral_clk;
    mmio_if host(),
        device();
    assign host.clk=cpu_clk;
    assign host.n_rst=n_rst;
    mmio_cdc dut(.cpu(host),.peripheral_clk(peripheral_clk),
        .peripheral_n_rst(n_rst),.peripheral(device));
    int accepted=0;
    int wait_count=0;
    logic [104:0] held_request; // {write,address,write_data,byte_enable} captured at the device
    bit tracking=0;
    assign device.ready=wait_count==3;
    assign device.error=device.address[7];
    assign device.read_data=device.write_data ^ {device.address,24'b0,device.byte_enable};
    always @(posedge peripheral_clk) begin
        if (!n_rst) begin
            wait_count<=0;
            tracking<=0;
        end
        else begin
            if(device.valid) begin
                if(tracking) begin
                    assert(held_request=={device.write,device.address,device.write_data,device.byte_enable})
                        else $fatal(1,"request changed while device waited");
                end
                held_request<={device.write,device.address,device.write_data,device.byte_enable};
                tracking<=1;
                if(device.ready) begin
                    accepted++;
                    wait_count<=0;
                    tracking<=0;
                end
                else begin
                    wait_count<=wait_count+1;
                end
            end
            else begin
                wait_count<=0;
                tracking<=0;
            end
        end
    end
    task automatic transaction(input int sequence_number);
        logic [63:0] expected;
        int before_count;
        @(negedge cpu_clk);
        before_count=accepted;
        // Fields are test patterns: odd sequence numbers write, addresses with
        // bit 7 set error, and addresses need not be beat-aligned because
        // mmio_cdc forwards them unchanged.
        host.valid=1;
        host.write=1'(sequence_number);
        host.address=32'(sequence_number*4);
        host.write_data=64'h12345678_abcd0000+64'(sequence_number);
        host.byte_enable=8'(sequence_number);
        expected=host.write_data^{host.address,24'b0,host.byte_enable};
        do begin
            @(posedge cpu_clk);
        end while(!host.ready);
        assert(host.read_data==expected && host.error==host.address[7])
            else $fatal(1,"torn response or error bit");
        assert(accepted==before_count+1)
            else $fatal(1,"duplicate or lost peripheral access");
        @(negedge cpu_clk);
        host.valid=0;
    endtask
    // Present the request fields transaction() uses for sequence_number.
    task automatic present(input int sequence_number);
        host.write=1'(sequence_number);
        host.address=32'(sequence_number*4);
        host.write_data=64'h12345678_abcd0000+64'(sequence_number);
        host.byte_enable=8'(sequence_number);
    endtask
    // Keep valid high and replace the request just after each completion edge,
    // as mmio_if.vh allows. Responses are sampled on the negedge before their
    // completion edge, so each must match the request held at that time.
    task automatic back_to_back(input int first, input int count);
        logic [63:0] expected;
        int before_count;
        @(negedge cpu_clk);
        host.valid=1;
        present(first);
        for(int sequence_number=first;sequence_number<first+count;sequence_number++) begin
            before_count=accepted;
            expected=host.write_data^{host.address,24'b0,host.byte_enable};
            do begin
                @(negedge cpu_clk);
            end while(!host.ready);
            assert(host.read_data==expected && host.error==host.address[7])
                else $fatal(1,"back-to-back request %0d received another request's response",sequence_number);
            assert(accepted==before_count+1)
                else $fatal(1,"back-to-back request %0d duplicated or lost at the device",sequence_number);
            @(posedge cpu_clk);
            #1;
            present(sequence_number+1);
        end
        @(negedge cpu_clk);
        host.valid=0;
    endtask
    initial begin
        host.valid=0;
        host.write=0;
        host.address=0;
        host.write_data=0;
        host.byte_enable=0;
        #33;
        n_rst=1;
        // mode 0/1/2 selects CPU half-period 4/17/137 versus peripheral half-period 5;
        // 100 varying requests per mode expose drift, lane tearing and duplicated completion.
        for(int mode=0;mode<3;mode++) begin
            cpu_half_period=mode==0 ? 4 : mode==1 ? 17 : 137;
            for(int index=0;index<100;index++) begin
                transaction(index);
            end
            back_to_back(200+mode*40,32);
        end
        // Reset an in-flight request before the destination accepts it.
        @(negedge cpu_clk);
        host.valid=1;
        @(posedge cpu_clk);
        #1;
        n_rst=0;
        host.valid=0;
        #73;
        n_rst=1;
        transaction(123);
        // A stopped CPU must not cause a repeated device side effect. Its
        // response is retained until the CPU resumes and acknowledges it.
        @(negedge cpu_clk);
        host.valid=1;
        @(posedge cpu_clk);
        #1;
        pause_cpu=1;
        #500;
        assert(device.valid==0)
            else $fatal(1,"device did not finish with CPU stopped");
        begin
            int snapshot;
            snapshot=accepted;
            #500;
            assert(accepted==snapshot)
                else $fatal(1,"repeated access while CPU stopped");
        end
        pause_cpu=0;
        wait(host.ready);
        @(negedge cpu_clk);
        host.valid=0;
        repeat(5) begin
            @(negedge cpu_clk);
        end

        $display("PASS: MMIO CDC fast/slow/phase drift, stable bundles, errors, byte lanes, wait states, back-to-back requests, reset and stopped CPU");
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1,"CDC timeout");
    end
endmodule
