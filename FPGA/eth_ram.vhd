-- Data-storage for ethernet data
-- (c) 2024 Dr.-Ing. Christian Noeding
-- christian@noeding-online.de
-- Released under GNU General Public License v3
-- Source: https://www.github.com/xn--nding-jua/AES50_Transmitter
--
-- This file contains a RAM-module with asynchronuous read/write
-- from/to the DMX512-data. It stores 512 bytes plus start-byte.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_ram is
	-- Frame storage for the RTP receiver (read in the sys_clk domain).
	-- Packet classification (RTP / MCU / PTP filter) lives in
	-- ethernet_receive; MCU frames bypass this RAM entirely and are
	-- streamed straight into the ring buffer of litex_eth_buffer_bridge.
	generic(
		lastAddress : integer := 1532
	);
	port(
		rx_clk			: in std_logic;
		
		writeAddr		: in unsigned(10 downto 0); -- 0..1531
		data_in			: in std_logic_vector(7 downto 0); -- 8 bit

		readAddrRTP		: in unsigned(10 downto 0); -- 0..1531
		
		dataOut_sysclk_rtp		: out STD_LOGIC_VECTOR(7 downto 0);
		
		sys_clk_i : in std_logic
	);
end eth_ram;

architecture Behavioral of eth_ram is
	type t_ram is array(lastAddress downto 0) of std_logic_vector(7 downto 0);
	signal ram_rtp: t_ram;

begin
	-- writing data to ram and synchronous read
	process(rx_clk)
	begin
		if rising_edge(rx_clk) then
			-- write to RAM
			if (writeAddr <= to_unsigned(lastAddress, writeAddr'length)) then
				ram_rtp(to_integer(writeAddr)) <= data_in;
			end if;
		end if;
	end process;

    process (sys_clk_i)
    begin
        if rising_edge(sys_clk_i) then
            dataOut_sysclk_rtp <= ram_rtp(to_integer(readAddrRTP));
        end if;
    end process;

end Behavioral;
