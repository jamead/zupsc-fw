-- PID step-response testbench for the existing pid_fp_controller DUT.
-- This file REPLACES the earlier cosine ramp / sine sweep testbench.
-- VHDL simulation only (contains real arithmetic and TextIO).
--
-- Run:  run 21 ms
-- CSV:  step_response.csv (written in Vivado simulator working directory)
--
-- Step sequence, measured from the first 100 kHz acquisition trigger:
--   0 -  5 ms    0.0 A
--   5 - 10 ms    2.5 A
--  10 - 15 ms    3.0 A
--  15 - 20 ms    2.5 A
--
-- The controller updates at 100 kHz (trigger pulse every 10 us).
-- The plant uses the same 100 kHz time step, R = 10 mohm, L = 10 uH.



library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use ieee.float_pkg.all;
use std.textio.all;

library xil_defaultlib;
use xil_defaultlib.psc_pkg.all;

entity pid_fp_controller_tb_step is
end entity;

architecture sim of pid_fp_controller_tb_step is

  component pid_fp_controller
    port (
      clk         : in  std_logic;
      rst         : in  std_logic;
      start       : in  std_logic;
      pid_cntrl   : in  t_pid_cntrl_onech;
      pid_stat    : out t_pid_stat_onech;
      setpoint    : in  signed(19 downto 0);
      feedback    : in  signed(19 downto 0);
      control_out : out signed(19 downto 0);
      done        : out std_logic
    );
  end component;

  signal clk         : std_logic := '0';
  signal rst         : std_logic := '1';
  signal acq_trig    : std_logic := '0';
  signal done        : std_logic;
  signal pid_cntrl   : t_pid_cntrl_onech;
  signal pid_stat    : t_pid_stat_onech;
  signal setpoint    : signed(19 downto 0) := (others => '0');
  signal feedback    : signed(19 downto 0) := (others => '0');
  signal control_out : signed(19 downto 0);
  signal noise       : signed(19 downto 0) := (others => '0');

  constant CLK_PERIOD : time := 10 ns;        -- 100 MHz FPGA clock
  constant TS_S       : real := 10.0e-6;      -- 100 kHz current-loop period

  constant R_OHM      : real := 0.01;
  constant L_H        : real := 10.0e-6;
  constant A_PLANT    : real := exp(-R_OHM * TS_S / L_H);
  constant B_PLANT    : real := (1.0 - A_PLANT) / R_OHM;

  constant CTRL_FS_V  : real := 10.0;         -- 20-bit full scale +/-10 V
  constant FB_FS_A    : real := 100.0;        -- 20-bit full scale +/-100 A
  constant S20_MAX    : integer := 2**19 - 1;
  constant S20_MIN    : integer := -2**19;

  -- Number of 100 kHz updates (samples) before each setpoint change.
  -- 500 updates = 5 ms.
  constant STEP_1_SAMPLE : integer := 500;
  constant STEP_2_SAMPLE : integer := 1000;
  constant STEP_3_SAMPLE : integer := 1500;
  constant TOTAL_SAMPLES : integer := 2000;

  signal sample_count    : integer := 0;
  signal setpoint_a      : real := 0.0;      -- convenience waveform signal
  signal plant_current_a : real := 0.0;
  signal plant_voltage_v : real := 0.0;
  signal test_complete   : boolean := false;

  -- Signed, scaled waveform probes: XSIM can display these as Analog.
  -- Units are microamps / microvolts (1 count = 1 uA or 1 uV).
  signal setpoint_plot_uA      : signed(31 downto 0);
  signal feedback_plot_uA      : signed(31 downto 0);
  signal plant_current_plot_uA : signed(31 downto 0);
  signal control_plot_uV       : signed(31 downto 0);

  function clamp_int(x, lo, hi : integer) return integer is
  begin
    if x < lo then
      return lo;
    elsif x > hi then
      return hi;
    else
      return x;
    end if;
  end function;

  function s20_to_real(x : signed(19 downto 0); full_scale : real)
    return real is
  begin
    return real(to_integer(x)) * full_scale / real(S20_MAX);
  end function;

  function real_to_s20(x : real; full_scale : real)
    return signed is
    variable xi : integer;
  begin
    xi := integer(x * real(S20_MAX) / full_scale);
    xi := clamp_int(xi, S20_MIN, S20_MAX);
    return to_signed(xi, 20);
  end function;

begin

  ---------------------------------------------------------------------------
  -- Clock generation: 100 MHz
  ---------------------------------------------------------------------------
  clk_process: process
  begin
    clk <= '0';
    wait for CLK_PERIOD / 2;
    clk <= '1';
    wait for CLK_PERIOD / 2;
  end process;

  ---------------------------------------------------------------------------
  -- Actual PID FPGA module under test (unchanged interface).
  ---------------------------------------------------------------------------
  uut: pid_fp_controller
    port map (
      clk         => clk,
      rst         => rst,
      start       => acq_trig,
      pid_cntrl   => pid_cntrl,
      pid_stat    => pid_stat,
      setpoint    => setpoint,
      feedback    => feedback,
      control_out => control_out,
      done        => done
    );

  ---------------------------------------------------------------------------
  -- 100 kHz acquisition trigger: precisely 10 us between rising edges.
  ---------------------------------------------------------------------------
  acq_clk: process
  begin
    wait for 200 ns;
    while not test_complete loop
      acq_trig <= '1';
      wait for CLK_PERIOD;
      acq_trig <= '0';
      wait for 10 us - CLK_PERIOD;
    end loop;
    wait;
  end process;

  ---------------------------------------------------------------------------
  -- PID gains and reset from the original testbench.
  ---------------------------------------------------------------------------
  stimulus: process
  begin
    pid_cntrl.kp         <= std_logic_vector(to_float(1.0, 8, 23));
    pid_cntrl.ki         <= std_logic_vector(to_float(0.7, 8, 23));
    pid_cntrl.kd         <= std_logic_vector(to_float(0.0, 8, 23));
    pid_cntrl.ilimit_pos <= std_logic_vector(to_float(10.0, 8, 23));
    pid_cntrl.ilimit_neg <= std_logic_vector(to_float(-10.0, 8, 23));
    pid_cntrl.ireset     <= '1';

    wait for 100 ns;
    rst <= '0';
    wait for 100 ns;
    pid_cntrl.ireset <= '0';
    wait;
  end process;

  ---------------------------------------------------------------------------
  -- STEP SETPOINT GENERATOR (replaces ramp and frequency sweep).
  -- Changes setpoint on the 100 kHz update event, *not* on every 100 MHz clk.
  -- Each change is synchronized to acq_trig; the DUT sees it at the next tick
  -- because VHDL clocked processes sample their previous input values.
  ---------------------------------------------------------------------------
  step_proc: process(clk)
    variable cmd_a : real;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        sample_count <= 0;
        setpoint_a <= 0.0;
        setpoint <= (others => '0');
        test_complete <= false;
      elsif acq_trig = '1' and not test_complete then
        if sample_count < STEP_1_SAMPLE then
          cmd_a := 0.0;
        elsif sample_count < STEP_2_SAMPLE then
          cmd_a := 2.5;
        elsif sample_count < STEP_3_SAMPLE then
          cmd_a := 3.0;
        else
          cmd_a := 2.5;
        end if;

        setpoint_a <= cmd_a;
        setpoint <= real_to_s20(cmd_a, FB_FS_A);
        sample_count <= sample_count + 1;

        if sample_count = TOTAL_SAMPLES - 1 then
          test_complete <= true;
          report "Step test complete: step_response.csv" severity note;
        end if;
      end if;
    end if;
  end process;

  ---------------------------------------------------------------------------
  -- Plottable signed signals for Vivado XSIM's Analog waveform style.
  -- Plot these four rather than the native real signals.
  ---------------------------------------------------------------------------
  setpoint_plot_uA <=
    to_signed(integer(s20_to_real(setpoint, FB_FS_A) * 1.0e6), 32);
  feedback_plot_uA <=
    to_signed(integer(s20_to_real(feedback, FB_FS_A) * 1.0e6), 32);
  plant_current_plot_uA <=
    to_signed(integer(plant_current_a * 1.0e6), 32);
  control_plot_uV <=
    to_signed(integer(s20_to_real(control_out, CTRL_FS_V) * 1.0e6), 32);

  ---------------------------------------------------------------------------
  -- Log the current step response at the 100 kHz sample rate to CSV.
  -- 1 ns after the rising edge allows DUT/testbench signal deltas to settle.
  -- Control output may continue computing after this instant; the logged
  -- value is the command available at the sampled instant, not the future one.
  ---------------------------------------------------------------------------
  csv_proc: process
    file csv_file : text open write_mode is "step_response.csv";
    variable l : line;
  begin
    write(l, string'("time_s,setpoint_A,feedback_A,plant_current_A,control_V," &
                     "setpoint_counts,feedback_counts,control_counts,done"));
    writeline(csv_file, l);

    loop
      wait until rising_edge(clk);
      if acq_trig = '1' then
        wait for 1 ns;
        write(l, real(now / 1 ns) * 1.0e-9);
        write(l, string'(","));
        write(l, s20_to_real(setpoint, FB_FS_A));
        write(l, string'(","));
        write(l, s20_to_real(feedback, FB_FS_A));
        write(l, string'(","));
        write(l, plant_current_a);
        write(l, string'(","));
        write(l, s20_to_real(control_out, CTRL_FS_V));
        write(l, string'(","));
        write(l, to_integer(setpoint));
        write(l, string'(","));
        write(l, to_integer(feedback));
        write(l, string'(","));
        write(l, to_integer(control_out));
        write(l, string'(","));
        if done = '1' then
          write(l, string'("1"));
        else
          write(l, string'("0"));
        end if;
        writeline(csv_file, l);
        if test_complete then
          file_close(csv_file);
          wait;
        end if;
      end if;
    end loop;
  end process;

  ---------------------------------------------------------------------------
  -- Original pseudo-random noise source. DELIBERATELY NOT added to feedback
  -- so the first step test measures the controller without sensor noise.
  ---------------------------------------------------------------------------
  noise_proc: process(rst, clk)
    variable seed : integer := 7;
    variable nval : integer;
  begin
    if rst = '1' then
      noise <= to_signed(0, 20);
    elsif rising_edge(clk) then
      if acq_trig = '1' then
        seed := (seed * 17 + 3) mod 100;
        nval := seed - 50;
        noise <= to_signed(nval, 20);
      end if;
    end if;
  end process;

  ---------------------------------------------------------------------------
  -- RL plant, exactly as in the original testbench.
  -- I[n+1] = A_PLANT * I[n] + B_PLANT * V[n]
  -- A_PLANT = exp(-R * Ts / L), B_PLANT = (1 - A_PLANT) / R
  ---------------------------------------------------------------------------
  plant_proc: process(rst, clk)
    variable v_cmd  : real;
    variable i_next : real;
  begin
    if rst = '1' then
      plant_current_a <= 0.0;
      plant_voltage_v <= 0.0;
      feedback <= (others => '0');
    elsif rising_edge(clk) then
      if acq_trig = '1' then
        v_cmd := s20_to_real(control_out, CTRL_FS_V);
        if v_cmd > CTRL_FS_V then
          v_cmd := CTRL_FS_V;
        elsif v_cmd < -CTRL_FS_V then
          v_cmd := -CTRL_FS_V;
        end if;

        plant_voltage_v <= v_cmd;
        i_next := A_PLANT * plant_current_a + B_PLANT * v_cmd;
        plant_current_a <= i_next;
        feedback <= real_to_s20(i_next, FB_FS_A);  -- noise deliberately off
      end if;
    end if;
  end process;

end architecture;
