-- Ethernet Packet Receiver
-- (c) 2025 Dr.-Ing. Christian Noeding
-- christian@noeding-online.de
-- Released under GNU General Public License v3
-- Source: https://www.github.com/xn--nding-jua/AES50_Transmitter
--
-- This file contains an ethernet-packet-receiver to receives individual bytes from a FIFO.

library ieee;
use ieee.std_logic_1164.all;
use IEEE.NUMERIC_STD.all;

use work.wallclock_signals_pkg.all;
entity ethernet_receive is
  generic (
    lastRamAddress : integer := 1532;
    -- false (hardware PTP): UDP 319/320 terminate in the FPGA and are not
    -- forwarded to the MCU; true (software PTP): the host stack gets them
    PTP_TO_MCU : boolean := false
  );
  port (
    rx_clk           : in std_logic;
    rx_frame         : in std_logic;                    
    rx_data          : in std_logic_vector(7 downto 0); -- data-octet
    rx_byte_received : in std_logic;
    rx_error         : in std_logic;

    receive_byte_index         : out unsigned(10 downto 0); -- 11 bit to store one full fifo
    received_byte         : out std_logic_vector(7 downto 0);
    -- One-cycle strobe: receive_byte_index/received_byte carry a NEW byte
    -- (frame data or timestamp trailer, index <= lastRamAddress). Every frame
    -- starts at index 0 and counts up without gaps. eth_ram may write every
    -- cycle (it rewrites the held byte), a ring buffer writing at a moving
    -- base must use this strobe.
    byte_we_o             : out std_logic := '0';
    frame_rdy        : out std_logic := '0'; -- ready
    rx_byte_count    : out unsigned(10 downto 0);
    -- Packet classification (single parser for every link speed):
    --   is_mcu_pkt_tog_o      : frame complete, for the MCU
    --   is_rtp_pkt_tog_o      : RTP, toggled at byte 60 while the frame is
    --                           still arriving (cut-through, 1G only: the
    --                           reader trails the writer instead of racing
    --                           the next frame into the single buffer)
    --   is_rtp_pkt_done_tog_o : RTP, toggled once the frame is complete and
    --                           error-free (slower links, where a reader
    --                           started at byte 60 would overtake the writer)
    is_mcu_pkt_tog_o      : out std_logic;
    is_rtp_pkt_tog_o      : out std_logic;
    is_rtp_pkt_done_tog_o : out std_logic;

    is_ptp_frame_o : out std_logic;
    rx_timestamp_i : in t_eth_timestamp
  );
end entity;

architecture Behavioral of ethernet_receive is
  type t_SM_Ethernet is (s_Idle, s_Read, s_FrameRdy, s_WriteTimestamp, s_Done);
  signal s_SM_Ethernet  : t_SM_Ethernet           := s_Idle;
  signal ram_ptr        : integer range 0 to 2047 := 0; -- frame bytes + timestamp trailer; RAM stores only up to lastRamAddress
  signal udp_port_sig   : std_logic_vector(15 downto 0);
  -- first two RTP header bytes (frame offsets 42/43 for IPv4 without options)
  signal rtp_hdr_sig    : std_logic_vector(15 downto 0);
  signal is_ipv4        : std_logic := '0';
  signal is_udp         : std_logic := '0';
  signal is_rtp_pkt_tog : std_logic := '0';
  signal is_rtp_pkt_done_tog : std_logic := '0';
  signal rtp_pkt_pending : std_logic := '0';  -- deferred RTP done-toggle
  signal is_mcu_pkt_tog : std_logic := '0';
  signal mcu_pkt_pending : std_logic := '0';  -- deferred MCU toggle
  signal ptp_frame_qualifier : std_logic := '0';
  signal ts_write_index : integer range 0 to 5;
  signal ts_latch : t_eth_timestamp;
begin
  process (rx_clk)
  begin
    if (rising_edge(rx_clk)) then
      byte_we_o <= '0';
      if (s_SM_Ethernet = s_Idle) then
        is_ipv4         <= '0';
        is_udp          <= '0';
        mcu_pkt_pending <= '0';
        rtp_pkt_pending <= '0';
        udp_port_sig    <= (others => '0');
        rtp_hdr_sig     <= (others => '0');
        if ((rx_frame = '1') and (rx_error = '0')) then
          -- prepare receiving new ethernet-frame into RAM
          -- IMPORTANT: Also capture first byte immediately if available
          if (rx_byte_received = '1') then
            receive_byte_index <= to_unsigned(0, 11);
            received_byte <= rx_data;
            byte_we_o <= '1';
            ram_ptr  <= 1; -- first byte already stored
          else
            ram_ptr <= 0;
          end if;

          s_SM_Ethernet <= s_Read;
        end if;

      elsif (s_SM_Ethernet = s_Read) then
        if (rx_error = '0') then
          if (rx_frame = '1') then
            if (rx_byte_received = '1') then
              -- we received a valid byte
              if (ram_ptr <= lastRamAddress) then
                receive_byte_index    <= to_unsigned(ram_ptr, 11);
                received_byte    <= rx_data;
                byte_we_o        <= '1';
              else
                -- dont store received byte into ram as data is out of ram-size
                -- we can store only "lastRamAddress" bytes
              end if;

              ram_ptr <= ram_ptr + 1;
              if ram_ptr = 12 and rx_data = x"08" then
                is_ipv4 <= '1';
              end if;
              if ram_ptr = 13 then
                if rx_data = x"00" and is_ipv4 = '1' then
                  is_ipv4 <= '1';
                else
                  is_ipv4 <= '0';
                end if;
              end if;
              if ram_ptr = 14 and rx_data /= x"45" then
                -- version 4, IHL 5: the fixed RTP offsets below need an
                -- option-less IP header
                is_ipv4 <= '0';
              end if;
              if (ram_ptr = 23) then
                -- Bind the shared TSU value to THIS frame while we are still
                -- inside it; a later latch could pick up the next frame's
                -- timestamp during bursts.
                ts_latch <= rx_timestamp_i;
                if (rx_data = x"11") then
                  is_udp <= '1';
                end if;
              end if;
              if (ram_ptr = 36) then
                udp_port_sig(15 downto 8) <= rx_data;
              elsif (ram_ptr = 37) then
                udp_port_sig(7 downto 0) <= rx_data;
              end if;
              if (ram_ptr = 42) then
                rtp_hdr_sig(15 downto 8) <= rx_data;
              elsif (ram_ptr = 43) then
                rtp_hdr_sig(7 downto 0) <= rx_data;
              end if;
              if (ram_ptr = 60) then
                if (is_ipv4 = '1' and is_udp = '1') then
                  if (rtp_hdr_sig(15 downto 8) = x"80" and rtp_hdr_sig(6 downto 5) = "11") then
                    -- rtp: cut-through toggle now, done-toggle in s_FrameRdy
                    is_rtp_pkt_tog  <= not is_rtp_pkt_tog;
                    rtp_pkt_pending <= '1';
                  elsif (not PTP_TO_MCU and
                         (unsigned(udp_port_sig) = 319 or unsigned(udp_port_sig) = 320)) then
                    -- hardware PTP: event/general messages stay in the FPGA
                    null;
                  else
                    -- other UDP: defer MCU toggle to s_FrameRdy
                    mcu_pkt_pending <= '1';
                  end if;
                else
                  -- non-UDP (TCP, ARP, etc.): defer MCU toggle to s_FrameRdy
                  mcu_pkt_pending <= '1';
                end if;
              end if;
            else
              -- data not valid -> just wait until rx_byte_received is reached
              -- during this we keep the values on ram_addr and ram_data
              -- so we can keep the RAM clocked by the rx_clock without a WriteEnable-signal
            end if;
          else
            -- end of frame
            s_SM_Ethernet <= s_WriteTimestamp;
          end if;
        else
          -- an error occured
          s_SM_Ethernet <= s_Done;
        end if;


      elsif (s_SM_Ethernet = s_WriteTimestamp) then
        -- Append the latched RX timestamp behind the frame data:
        -- [sec(3:0)][ns 7:0][ns 15:8][ns 23:16][ns 29:24].
        -- eth_ram writes every rx_clk cycle, so the write index must advance
        -- together with the data byte (out-of-range writes are dropped there).
        receive_byte_index <= to_unsigned(ram_ptr, 11);
        if (ram_ptr <= lastRamAddress) then
          byte_we_o <= '1';
        end if;
        ram_ptr <= ram_ptr + 1;
        ts_write_index <= ts_write_index + 1;
        case ts_write_index is
            when 0      => received_byte <= "0000" & std_logic_vector(ts_latch.seconds);
            when 1      => received_byte <= std_logic_vector(ts_latch.nanoseconds(7 downto 0));
            when 2      => received_byte <= std_logic_vector(ts_latch.nanoseconds(15 downto 8));
            when 3      => received_byte <= std_logic_vector(ts_latch.nanoseconds(23 downto 16));
            when others =>
              s_SM_Ethernet <= s_FrameRdy;
              received_byte <= "00" & std_logic_vector(ts_latch.nanoseconds(29 downto 24));
              ts_write_index <= 0;
          end case;

      elsif (s_SM_Ethernet = s_FrameRdy) then
        -- set signal, that frame in RAM is completed
        rx_byte_count <= to_unsigned(ram_ptr, 11);
        frame_rdy     <= '1';

        -- Toggle MCU / RTP notification now that the frame is complete
        if mcu_pkt_pending = '1' then
          is_mcu_pkt_tog <= not is_mcu_pkt_tog;
        end if;
        if rtp_pkt_pending = '1' then
          is_rtp_pkt_done_tog <= not is_rtp_pkt_done_tog;
        end if;

        s_SM_Ethernet <= s_Done;

      elsif (s_SM_Ethernet = s_Done) then
        frame_rdy     <= '0';
        ram_ptr       <= 0;
        s_SM_Ethernet <= s_Idle;

      end if;
    end if;
  end process;

  ptp_frame_qualifier_proc : process (rx_clk) begin
    if (rising_edge(rx_clk)) then
      if (rx_byte_received = '1') then
      if (ram_ptr = 0 and rx_data = x"01") then
        ptp_frame_qualifier <= '1';
      end if;
      if ptp_frame_qualifier = '1' then
        if (ram_ptr = 1 and rx_data /= x"00")
            or (ram_ptr = 2 and rx_data /= x"5e")
            or (ram_ptr = 4 and rx_data /= x"01")
            or (ram_ptr = 5 and rx_data /= x"81") then
              ptp_frame_qualifier <= '0';
        end if;
      end if;
    end if;
    end if;
  end process;

  is_ptp_frame_o <= ptp_frame_qualifier and rx_frame;
  is_mcu_pkt_tog_o <= is_mcu_pkt_tog;
  is_rtp_pkt_tog_o <= is_rtp_pkt_tog;
  is_rtp_pkt_done_tog_o <= is_rtp_pkt_done_tog;
end Behavioral;