-- register file
-- GPR: bank0, indices 0-63, 64-bit
-- FPR: bank1, indices 0-31, 64-bit  (VSR lo-lane for VSR 0-31)
-- VSR lo-lane: bank1, indices 0-63, 64-bit
-- VSR hi-lane: bank2, indices 0-63, 64-bit
-- VR (32-63): bank1+bank2 at indices 32-63
--
-- Per Power ISA 3.1 section 7.2 (p.485-486):
--   VSR 0-31  = FPR 0-31 (lo) + VSR hi-lane 0-31
--   VSR 32-63 = VR  0-31 (lo) + VSR hi-lane 32-63
--
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library work;
use work.common.all;
use work.decode_types.all;

entity register_file is
    generic (
        SIM        : boolean := false;
        HAS_FPU    : boolean := true;
        HAS_VEC    : boolean := true;
        HAS_VSX    : boolean := true;
        LOG_LENGTH : natural := 0
    );
    port (
        clk           : in  std_logic;
        stall         : in  std_ulogic;

        d1_in         : in  Decode1ToRegisterFileType;
        d_in          : in  Decode2ToRegisterFileType;
        d_out         : out RegisterFileToDecode2Type;

        w_in          : in  WritebackToRegisterFileType;

        dbg_gpr_req   : in  std_ulogic;
        dbg_gpr_ack   : out std_ulogic;
        dbg_gpr_addr  : in  gspr_index_t;
        dbg_gpr_data  : out std_ulogic_vector(63 downto 0);

        sim_dump      : in  std_ulogic;
        sim_dump_done : out std_ulogic;

        log_out       : out std_ulogic_vector(71 downto 0)
    );
end entity register_file;

architecture behaviour of register_file is

    type regfile is array(0 to 63) of std_ulogic_vector(63 downto 0);
    signal bank0 : regfile := (others => (others => '0')); -- GPR
    signal bank1 : regfile := (others => (others => '0')); -- FPR / VSR lo-lane
    signal bank2 : regfile := (others => (others => '0')); -- VSR hi-lane

    signal dbg_data     : std_ulogic_vector(63 downto 0);
    signal dbg_ack      : std_ulogic;
    signal dbg_gpr_done : std_ulogic;

    signal addr_1_reg : gspr_index_t;
    signal addr_2_reg : gspr_index_t;
    signal addr_3_reg : gspr_index_t;
    signal rd_2       : std_ulogic;

    -- lo-lane forwarding flags
    signal fwd_1 : std_ulogic;
    signal fwd_2 : std_ulogic;
    signal fwd_3 : std_ulogic;
    -- hi-lane forwarding flags (VSR/VR only)
    signal fwd_1_hi : std_ulogic;
    signal fwd_2_hi : std_ulogic;
    signal fwd_3_hi : std_ulogic;

    -- 128-bit read data from synchronous bank read (lo=63:0, hi=127:64)
    signal data_1 : std_ulogic_vector(127 downto 0);
    signal data_2 : std_ulogic_vector(127 downto 0);
    signal data_3 : std_ulogic_vector(127 downto 0);

    signal prev_write_data    : std_ulogic_vector(63 downto 0);
    signal prev_write_data_hi : std_ulogic_vector(63 downto 0);

begin

    -- Synchronous write + synchronous bank read
    register_write_0 : process(clk)
        variable a_addr, b_addr, c_addr : gspr_index_t;
        variable w_addr   : std_ulogic_vector(5 downto 0);
        variable b_enable : std_ulogic;
        -- lower-6-bit aliases computed AFTER the stall mux (sequential ordering)
        variable a_addr_t, b_addr_t, c_addr_t : std_ulogic_vector(5 downto 0);
    begin
        if rising_edge(clk) then

            -- WRITE PATH
            if w_in.write_enable = '1' then
                w_addr := w_in.write_reg(5 downto 0);

                if w_in.write_reg(6) = '1' then
                    -- FPR / VSR / VR write (bit 6 set)
                    if w_in.is_VEC = '1' then
                        -- VSR or VR: write both lo and hi lanes
                        if HAS_VSX or HAS_VEC then
                            bank1(to_integer(unsigned(w_addr))) <= w_in.write_data;
                            bank2(to_integer(unsigned(w_addr))) <= w_in.write_data_hi;
                            report "Writing VSR " & to_hstring(w_addr(5 downto 0)) & " " &
                                   to_hstring(w_in.write_data) & to_hstring(w_in.write_data_hi);
                            assert not(is_x(w_in.write_data)) and
                                   not(is_x(w_in.write_data_hi)) and
                                   not(is_x(w_in.write_reg))
                                severity failure;
                        end if;
                    else
                        -- FPR-only write: lo lane only; hi lane unchanged
                        if HAS_FPU then
                            bank1(to_integer(unsigned(w_addr))) <= w_in.write_data;
                            report "Writing FPR " & to_hstring(w_addr(5 downto 0)) & " " &
                                   to_hstring(w_in.write_data);
                            assert not(is_x(w_in.write_data)) and
                                   not(is_x(w_in.write_reg))
                                severity failure;
                        end if;
                    end if;
                else
                    -- GPR write
                    bank0(to_integer(unsigned(w_addr))) <= w_in.write_data;
                    report "Writing GPR " & to_hstring(w_addr) & " " &
                           to_hstring(w_in.write_data(5 downto 0));
                    assert not(is_x(w_in.write_data)) and
                           not(is_x(w_in.write_reg))
                        severity failure;
                end if;
            end if;


	    a_addr   := d1_in.reg_1_addr;
            b_addr   := d1_in.reg_2_addr;
            c_addr   := d1_in.reg_3_addr;
            b_enable := d1_in.read_2_enable;

            if stall = '1' then
                a_addr   := addr_1_reg;
                b_addr   := addr_2_reg;
                c_addr   := addr_3_reg;
                b_enable := rd_2;
            else
                addr_1_reg <= a_addr;
                addr_2_reg <= b_addr;
                addr_3_reg <= c_addr;
                rd_2       <= b_enable;
            end if;

           
	    -- FORWARDING FLAGS
           
            fwd_1    <= '0';
            fwd_2    <= '0';
            fwd_3    <= '0';
            fwd_1_hi <= '0';
            fwd_2_hi <= '0';
            fwd_3_hi <= '0';

            if w_in.write_enable = '1' then
                -- lo-lane forward: any register write
                if w_addr = a_addr(5 downto 0) then fwd_1 <= '1'; end if;
                if w_addr = b_addr(5 downto 0) then fwd_2 <= '1'; end if;
                if w_addr = c_addr(5 downto 0) then fwd_3 <= '1'; end if;

                -- hi-lane forward: only VSR/VR writes (bit 6 set and is_VEC)
                if (HAS_VSX or HAS_VEC) and
                   w_in.write_reg(6) = '1' and w_in.is_VEC = '1' then
                    if w_addr = a_addr(5 downto 0) then fwd_1_hi <= '1'; end if;
                    if w_addr = b_addr(5 downto 0) then fwd_2_hi <= '1'; end if;
                    if w_addr = c_addr(5 downto 0) then fwd_3_hi <= '1'; end if;
                end if;
            end if;

	    -- DEBUG READ 
	    if dbg_gpr_req = '1' then
                if b_enable = '0' then
                    b_addr       := dbg_gpr_addr(5) & '0' & dbg_gpr_addr(4 downto 0);
                    dbg_gpr_done <= '1';
                end if;
            else
                dbg_gpr_done <= '0';
            end if;

            -- SYNCHRONOUS BANK READ
                       
	    a_addr_t := a_addr(5 downto 0);
            b_addr_t := b_addr(5 downto 0);
            c_addr_t := c_addr(5 downto 0);

            -- Port A
            if is_X(a_addr) then
                data_1 <= (others => 'X');
            elsif HAS_FPU and a_addr(6) = '1' then
                data_1(63 downto 0)   <= bank1(to_integer(unsigned(a_addr_t)));
                if (HAS_VSX or HAS_VEC) and d1_in.fac /= FPU then
                    -- VSR/VR read: also fetch hi lane
                    data_1(127 downto 64) <= bank2(to_integer(unsigned(a_addr_t)));
                else
                    -- FPR-only read: hi lane architecturally unused; drive zeros
                    data_1(127 downto 64) <= (others => '0');
                end if;
            else
                -- GPR: 64-bit only
                data_1(63 downto 0)   <= bank0(to_integer(unsigned(a_addr_t)));
                data_1(127 downto 64) <= (others => '0');
            end if;

            -- Port B
            if is_X(b_addr) then
                data_2 <= (others => 'X');
            elsif HAS_FPU and b_addr(6) = '1' then
                data_2(63 downto 0)   <= bank1(to_integer(unsigned(b_addr_t)));
                if (HAS_VSX or HAS_VEC) and d1_in.fac /= FPU then
                    data_2(127 downto 64) <= bank2(to_integer(unsigned(b_addr_t)));
                else
                    data_2(127 downto 64) <= (others => '0');
                end if;
            else
                data_2(63 downto 0)   <= bank0(to_integer(unsigned(b_addr_t)));
                data_2(127 downto 64) <= (others => '0');
            end if;

            -- Port C
            if is_X(c_addr) then
                data_3 <= (others => 'X');
            elsif HAS_FPU and c_addr(6) = '1' then
                data_3(63 downto 0)   <= bank1(to_integer(unsigned(c_addr_t)));
                if (HAS_VSX or HAS_VEC) and d1_in.fac /= FPU then
                    data_3(127 downto 64) <= bank2(to_integer(unsigned(c_addr_t)));
                else
                    data_3(127 downto 64) <= (others => '0');
                end if;
            else
                data_3(63 downto 0)   <= bank0(to_integer(unsigned(c_addr_t)));
                data_3(127 downto 64) <= (others => '0');
            end if;

            -- Latch write data for forwarding (one cycle behind)
            prev_write_data    <= w_in.write_data;
            prev_write_data_hi <= w_in.write_data_hi;

        end if;
    end process register_write_0;

    -- Asynchronous forwarding and output mux
      register_read_0 : process(all)
        variable out_data_1    : std_ulogic_vector(63 downto 0);
        variable out_data_2    : std_ulogic_vector(63 downto 0);
        variable out_data_3    : std_ulogic_vector(63 downto 0);
        variable out_data_1_hi : std_ulogic_vector(63 downto 0);
        variable out_data_2_hi : std_ulogic_vector(63 downto 0);
        variable out_data_3_hi : std_ulogic_vector(63 downto 0);
    begin
        -- Default: use synchronously-read bank data
        out_data_1    := data_1(63 downto 0);
        out_data_2    := data_2(63 downto 0);
        out_data_3    := data_3(63 downto 0);
        out_data_1_hi := data_1(127 downto 64);
        out_data_2_hi := data_2(127 downto 64);
        out_data_3_hi := data_3(127 downto 64);

        -- Lo-lane forwarding
        if fwd_1 = '1' then out_data_1 := prev_write_data; end if;
        if fwd_2 = '1' then out_data_2 := prev_write_data; end if;
        if fwd_3 = '1' then out_data_3 := prev_write_data; end if;

        -- Hi-lane forwarding
        if fwd_1_hi = '1' then out_data_1_hi := prev_write_data_hi; end if;
        if fwd_2_hi = '1' then out_data_2_hi := prev_write_data_hi; end if;
        if fwd_3_hi = '1' then out_data_3_hi := prev_write_data_hi; end if;

        -- Simulation read log
        if d_in.read1_enable = '1' then
            if d1_in.fac = VMX or d1_in.fac = VSX then
                report "Reading VSR " & to_hstring(addr_1_reg(5 downto 0)) & " " &
                       to_hstring(out_data_1) & to_hstring(out_data_1_hi);
            elsif d1_in.fac = FPU then
                report "Reading FPR " & to_hstring(addr_1_reg(5 downto 0)) & " " &
                       to_hstring(out_data_1);
            else
                report "Reading GPR " & to_hstring(addr_1_reg(5 downto 0)) & " " &
                       to_hstring(out_data_1);
            end if;
        end if;

        if d_in.read2_enable = '1' then
            if d1_in.fac = VMX or d1_in.fac = VSX then
                report "Reading VSR " & to_hstring(addr_2_reg(5 downto 0)) & " " &
                       to_hstring(out_data_2) & to_hstring(out_data_2_hi);
            elsif d1_in.fac = FPU then
                report "Reading FPR " & to_hstring(addr_2_reg(5 downto 0)) & " " &
                       to_hstring(out_data_2);
            else
                report "Reading GPR " & to_hstring(addr_2_reg(5 downto 0)) & " " &
                       to_hstring(out_data_2);
            end if;
        end if;

        if d_in.read3_enable = '1' then
            if d1_in.fac = VMX or d1_in.fac = VSX then
                report "Reading VSR " & to_hstring(addr_3_reg(5 downto 0)) & " " &
                       to_hstring(out_data_3) & to_hstring(out_data_3_hi);
            elsif d1_in.fac = FPU then
                report "Reading FPR " & to_hstring(addr_3_reg(5 downto 0)) & " " &
                       to_hstring(out_data_3);
            else
                report "Reading GPR " & to_hstring(addr_3_reg(5 downto 0)) & " " &
                       to_hstring(out_data_3);
            end if;
        end if;

        -- Drive outputs: lo-lane always driven
        d_out.read1_data <= out_data_1;
        d_out.read2_data <= out_data_2;
        d_out.read3_data <= out_data_3;

        -- [BUG2 FIX] Hi-lane outputs always driven to prevent inferred latches.
        -- When HAS_VEC/HAS_VSX are false, or when reading GPR/FPR, drive zeros.
        if HAS_VEC or HAS_VSX then
            d_out.read1_data_hi <= out_data_1_hi;
            d_out.read2_data_hi <= out_data_2_hi;
            d_out.read3_data_hi <= out_data_3_hi;
        else
            d_out.read1_data_hi <= (others => '0');
            d_out.read2_data_hi <= (others => '0');
            d_out.read3_data_hi <= (others => '0');
        end if;

    end process register_read_0;


     -- Debug GPR read latch
    dbg_register_read : process(clk)
    begin
        if rising_edge(clk) then
            if dbg_gpr_req = '1' then
                if dbg_ack = '0' and dbg_gpr_done = '1' then
                    dbg_data <= data_2(63 downto 0);
                    dbg_ack  <= '1';
                end if;
            else
                dbg_ack <= '0';
            end if;
        end if;
    end process;

    dbg_gpr_ack  <= dbg_ack;
    dbg_gpr_data <= dbg_data;



    -- Simulation register dump
     sim_dump_test : if SIM generate
        dump_registers : process(all)
        begin
            if sim_dump = '1' then
                loop_0 : for i in 0 to 31 loop
                    report "GPR" & integer'image(i) & " " & to_hstring(bank0(i));
                end loop loop_0;
                sim_dump_done <= '1';
            else
                sim_dump_done <= '0';
            end if;
        end process;
    end generate;

    sim_dump_test_synth : if not SIM generate
        sim_dump_done <= '0';
    end generate;


       -- Pipeline log
    rf_log : if LOG_LENGTH > 0 generate
        signal log_data : std_ulogic_vector(71 downto 0);
    begin
        reg_log : process(clk)
        begin
            if rising_edge(clk) then
                log_data <= w_in.write_data & w_in.write_enable & w_in.write_reg;
            end if;
        end process;
        log_out <= log_data;
    end generate;

end architecture behaviour;
