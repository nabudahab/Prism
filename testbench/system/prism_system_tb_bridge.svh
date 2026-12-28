// A host drives the packet UART bridge. Check broadcast upload, selected upload and
// restart, retained RAM and each target's boot ROM word after a warm restart.
// Run: make sim verification/configs/system_uart_bridge.toml BENCH=prism_system_tb CASE=bridge

`include "uart_bridge_driver.svh"
        byte unsigned image0[IMAGE_BYTES];
        byte unsigned image1[IMAGE_BYTES];
        logic [31:0] rom_word[2];
        byte unsigned bytes0[$];
        byte unsigned bytes1[$];
        int sequence_counter=0;
        int host_payload_bytes=0; // image bytes sent in DATA frames

        // Only source DATA from target 0 or 1 is expected outside replies.
        task automatic observe(input byte unsigned opcode,
            input byte unsigned sequence_id,
            input logic [31:0] mask,
            input byte unsigned payload[$]);
            if (opcode!=8'h82 || sequence_id!=0 || (mask!=1 && mask!=2)) begin
                $fatal(1,"unexpected event opcode=%x source=%x data=%p",opcode,mask,payload);
            end
            foreach (payload[i]) begin
                if (mask==1) begin
                    bytes0.push_back(payload[i]);
                end
                else begin
                    bytes1.push_back(payload[i]);
                end
            end
        endtask

        // Sends one command with the next sequence number and requires its ACK.
        task automatic command(input byte unsigned opcode,
            input logic [31:0] mask,
            input byte unsigned payload[$]);
            byte unsigned got_opcode;
            byte unsigned got_sequence;
            byte unsigned got_payload[$];
            logic [31:0] got_mask;
            bit complete=0;
            sequence_counter++;
            if ($test$plusargs("DEBUG")) begin
                $display("command %0d op%0d mask%x len%0d at%t",sequence_counter,opcode,mask,payload.size(),$time);
            end
            bridge_send_frame(opcode,8'(sequence_counter),mask,payload);
            while (!complete) begin
                bridge_read_frame(got_opcode,got_sequence,got_mask,got_payload);
                if (got_opcode==8'h82 || got_opcode==8'h83) begin
                    observe(got_opcode,got_sequence,got_mask,got_payload);
                end
                else begin
                    if (got_opcode!=8'h80 || got_sequence!=8'(sequence_counter) || got_mask!=mask ||
                        got_payload.size()!=1 || got_payload[0]!=0) begin
                        $fatal(1,"command rejected opcode=%x seq=%x mask=%x body=%p",got_opcode,got_sequence,got_mask,got_payload);
                    end
                    complete=1;
                end
            end
        endtask

        task automatic expect_byte(input int channel,
            input byte unsigned expected);
            byte unsigned opcode;
            byte unsigned sequence_id;
            byte unsigned payload[$];
            byte unsigned got;
            logic [31:0] mask;
            while (channel==0 ? bytes0.size()==0:bytes1.size()==0) begin
                bridge_read_frame(opcode,sequence_id,mask,payload);
                observe(opcode,sequence_id,mask,payload);
            end
            got=channel==0 ? bytes0.pop_front():bytes1.pop_front();
            if (got!=expected) begin
                $fatal(1,"target %0d expected %x received %x",channel,expected,got);
            end
        endtask

        // Each instance sends the application tag followed by its own
        // second ROM word in little-endian order.
        task automatic expect_application(input int channel, input byte unsigned tag);
            expect_byte(channel, tag);
            for (int offset = 0; offset < 32; offset += 8) begin
                expect_byte(channel, rom_word[channel][offset+:8]);
            end
        endtask

        task automatic expect_selected(input logic [31:0] mask,
            input byte unsigned value);
            if (mask[0]) begin
                expect_byte(0,value);
            end
            if (mask[1]) begin
                expect_byte(1,value);
            end
        endtask

        // Bridge commands: 2 DATA, 3 LOAD, 4 COMMIT, 6 RESTART; masks 1/2 select
        // targets 0/1 and 3 broadcasts. LOAD resets the selected SoCs into
        // their loaders. PRSM starts the loader; PBL3 identifies it. H accepts the
        // length/CRC header, K accepts the image, and A/B identify running
        // applications. The image goes in 64-byte chunks, the bridge's MAX_PAYLOAD.
        task automatic upload(input logic [31:0] mask,
            input int image_index,
            input int size,
            input logic [31:0] crc);
            byte unsigned payload[$];
            byte unsigned empty[$];
            command(3,mask,empty);
            if (mask[0]) begin
                bytes0.delete();
            end
            if (mask[1]) begin
                bytes1.delete();
            end
            payload='{"P","R","S","M"};
            command(2,mask,payload);
            expect_selected(mask,"P");
            expect_selected(mask,"B");
            expect_selected(mask,"L");
            expect_selected(mask,"3");
            payload.delete();
            for (int i=0;i<4;i++) begin
                payload.push_back(8'(size>>(8*i)));
            end

            for (int i=0;i<4;i++) begin
                payload.push_back(crc[8*i+:8]);
            end

            command(2,mask,payload);
            expect_selected(mask,"H");
            for (int offset=0;offset<size;offset+=64) begin
                payload.delete();
                for (int i=offset;i<size && i<offset+64;i++) begin
                    payload.push_back(image_index==0 ? image0[i]:image1[i]);
                end

                command(2,mask,payload);
                host_payload_bytes+=payload.size();
            end
            expect_selected(mask,"K");
            command(4,mask,empty);
        endtask

        // Transport and CPU reset with cold_n_rst held high, so application_valid
        // survives and each committed SoC restarts its application.
        task automatic shared_reset;
            @(negedge clk);
            n_rst=0;
            host_rx=1;
            repeat (32) begin
                @(negedge clk);
            end

            bridge_wire_bytes.delete();
            bytes0.delete();
            bytes1.delete();
            n_rst=1;
        endtask

        initial begin
            string path0;
            string path1;
            int size0;
            int size1;
            logic [31:0] crc0;
            logic [31:0] crc1;
            logic [31:0] first_word;
            byte unsigned empty[$];
            if (!$value$plusargs("IMAGE0=%s",path0) || !$value$plusargs("IMAGE1=%s",path1) ||
                !$value$plusargs("ROM_WORD0=%h",rom_word[0]) || !$value$plusargs("ROM_WORD1=%h",rom_word[1]) ||
                !$value$plusargs("SIZE0=%d",size0) || !$value$plusargs("SIZE1=%d",size1) ||
                !$value$plusargs("CRC0=%h",crc0) || !$value$plusargs("CRC1=%h",crc1)) begin
                $fatal(1,"image args");
            end
            $readmemh(path0,image0);
            $readmemh(path1,image1);
            repeat (32) begin
                @(negedge clk);
            end

            cold_n_rst=1;
            n_rst=1;
            repeat (5000) begin
                @(negedge clk);
            end

            upload(3,0,size0,crc0);
            if (host_payload_bytes!=size0) begin
                $fatal(1,"broadcast resent the payload");
            end
            expect_application(0, "A");
            expect_application(1, "A");
            if (debug0!==debug1) begin
                $fatal(1,"broadcast code images differ");
            end
            first_word=debug0;
            $display("PASS boot services: one host payload, both applications at independent clocks");

            // Restart entry skips the loader. Each application checks that mcycle
            // advances, BSS is clear and initialized .data holds its load value.
            shared_reset();
            expect_application(0, "A");
            expect_application(1, "A");
            if (debug0!==first_word || debug1!==first_word) begin
                $fatal(1,"restart changed uploaded code");
            end
            $display("PASS shared restart without upload; counters enabled, BSS cleared, initialized data restored");

            // Replace only the second target. The first remains running with private
            // state; no reset, receive data or acknowledgement may reach it.
            upload(2,1,size1,crc1);
            expect_application(1, "B");
            if (bytes0.size()!=0 || debug0!==first_word) begin
                $fatal(1,"selected upload disturbed control");
            end
            if (host_payload_bytes!=size0+size1) begin
                $fatal(1,"independent upload accounting");
            end
            command(6,1,empty);
            expect_application(0, "A");
            if (bytes1.size()!=0) begin
                $fatal(1,"selected restart disturbed experiment");
            end
            shared_reset();
            expect_application(0, "A");
            expect_application(1, "B");
            $display("PASS independent image/restart selection and shared restart with distinct binaries");
            $display("PASS prism_system_tb CASE=bridge");
            $finish;
        end
        initial begin
            #2000000000; // 2 s of simulated time
            $fatal(1,"system bridge integration timeout");
        end
