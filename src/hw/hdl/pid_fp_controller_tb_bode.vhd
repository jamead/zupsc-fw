library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
-- This is the core floating point package
use ieee.float_pkg.all;
use std.textio.all; -- CSV output from testbench

library xil_defaultlib;
use xil_defaultlib.psc_pkg.ALL;

entity pid_fp_controller_tb is
end pid_fp_controller_tb;

architecture sim of pid_fp_controller_tb is

  -- Component under test
  component pid_fp_controller
    port (
      clk           : in  std_logic;
      rst           : in  std_logic;
      start         : in  std_logic;
      pid_cntrl     : in  t_pid_cntrl_onech;
      pid_stat      : out t_pid_stat_onech;
      setpoint      : in  signed(19 downto 0);
      feedback      : in  signed(19 downto 0);
      control_out   : out signed(19 downto 0);
      done          : out std_logic
    );
  end component;

  -- Testbench signals
  signal clk           : std_logic := '0';
  signal rst           : std_logic := '1';
  signal acq_trig      : std_logic := '0';
  signal done          : std_logic;
  signal setpoint      : signed(19 downto 0) := (others => '0');
  signal feedback      : signed(19 downto 0);


  signal pid_cntrl     : t_pid_cntrl_onech;
  signal pid_stat      : t_pid_stat_onech;

  signal noise         : signed(19 downto 0);

  signal control_out   : signed(19 downto 0);

  constant clk_period  : time := 10 ns;

  --------------------------------------------------------------------------
  -- Plant parameters
  --------------------------------------------------------------------------
  constant R_OHM       : real := 0.01;
  constant L_H         : real := 10.0e-6;
  constant TS_S        : real := 10.0e-6;   -- 100 kHz loop update

  constant A_PLANT     : real := exp(-(R_OHM * TS_S) / L_H);
  constant B_PLANT     : real := (1.0 - A_PLANT) / R_OHM;

  --------------------------------------------------------------------------
  -- Scaling between DUT counts and physical units
  --
  -- Adjust these to match your real design.
  -- Here:
  --   control_out full scale  -> +/-10 V
  --   feedback/setpoint full scale -> +/-100 A
  --------------------------------------------------------------------------
  constant CTRL_FS_V   : real := 10.0;
  constant FB_FS_A     : real := 100.0;
  constant S20_MAX     : integer := 2**19 - 1;  -- 524287
  constant S20_MIN     : integer := -(2**19);   -- -524288

  --------------------------------------------------------------------------
  -- Plant state
  --------------------------------------------------------------------------
  signal plant_current_a : real := 0.0;
  signal plant_voltage_v : real := 0.0;
  
  -- Automated closed-loop sine sweep configuration.
  type t_frequency_array is array (natural range <>) of integer;
  constant FREQUENCIES_HZ : t_frequency_array :=
    (100, 200, 500, 1000, 2000, 4000, 6000, 8000, 10000);
  constant SINE_BIAS_A       : real := 2.5;
  constant SINE_AMPLITUDE_A  : real := 0.25;
  constant INITIAL_HOLD_SAMPLES : integer := 2000; -- 20 ms at 100 kHz
  constant SETTLE_CYCLES    : integer := 5;
  constant MEASURE_CYCLES   : integer := 10;

  signal sweep_frequency_hz : integer := 0;
  signal capture_enable    : boolean := false;
  signal sweep_complete    : boolean := false;

  --------------------------------------------------------------------------
  -- Helper functions
  --------------------------------------------------------------------------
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

  function s20_to_real(x : signed(19 downto 0); full_scale : real) return real is
  begin
    return real(to_integer(x)) * full_scale / real(S20_MAX);
  end function;

  function real_to_s20(x : real; full_scale : real) return signed is
    variable xi : integer;
  begin
    xi := integer(x * real(S20_MAX) / full_scale);

    xi := clamp_int(xi, S20_MIN, S20_MAX);
    return to_signed(xi, 20);
  end function;



begin

  --------------------------------------------------------------------------
  -- Clock generation
  --------------------------------------------------------------------------
  clk_process : process
  begin
    clk <= '0';
    wait for clk_period/2;
    clk <= '1';
    wait for clk_period/2;
  end process;

  --------------------------------------------------------------------------
  -- PID Controller instantiation
  --------------------------------------------------------------------------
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

  --------------------------------------------------------------------------
  -- Trigger: exactly 10 us between rising edges of acq_trig.
  -- (Original testbench was 10.01 us due to its extra high pulse.)
  --------------------------------------------------------------------------
  acq_clk: process
  begin
    wait for 200 ns;
    for i in 0 to 100000 loop
      acq_trig <= '1';
      wait for clk_period;
      acq_trig <= '0';
      wait for 10 us - clk_period;
    end loop;
    wait;
  end process;

  --------------------------------------------------------------------------
  -- Setup for controller under test
  --------------------------------------------------------------------------
  stimulus: process
  begin
    pid_cntrl.kp         <= std_logic_vector(to_float(0.4, 8, 23));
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

  --------------------------------------------------------------------------
  -- One sine-wave frequency at a time.
  -- Hold DC at 2.5 A to settle first. For each frequency, discard 5 cycles
  -- and record 10 cycles. Change frequency only at the acquisition trigger.
  -- The DUT and plant both run on the same trigger (100 kHz).
  --------------------------------------------------------------------------
  sweep_proc: process
    variable n_settle : integer;
    variable n_measure : integer;
    variable cmd_a : real;
  begin
    setpoint <= (others => '0');
    wait until rst = '0';

    for n in 1 to INITIAL_HOLD_SAMPLES loop
      wait until rising_edge(clk) and acq_trig = '1';
      setpoint <= real_to_s20(SINE_BIAS_A, FB_FS_A);
    end loop;

    for k in FREQUENCIES_HZ'range loop
      sweep_frequency_hz <= FREQUENCIES_HZ(k);
      n_settle := integer(ceil(real(SETTLE_CYCLES) /
                              (real(FREQUENCIES_HZ(k)) * TS_S)));
      n_measure := integer(ceil(real(MEASURE_CYCLES) /
                               (real(FREQUENCIES_HZ(k)) * TS_S)));

      for n in 0 to n_settle + n_measure - 1 loop
        wait until rising_edge(clk) and acq_trig = '1';
        cmd_a := SINE_BIAS_A + SINE_AMPLITUDE_A *
                 sin(2.0 * MATH_PI * real(FREQUENCIES_HZ(k)) * real(n) * TS_S);
        setpoint <= real_to_s20(cmd_a, FB_FS_A);
        -- Logger at this same edge observes old values of all signals;
        -- that is OK: setpoint and feedback remain coherently sampled.
        capture_enable <= n >= n_settle;
      end loop;
      capture_enable <= false;
    end loop;

    sweep_complete <= true;
    report "Bode sweep complete; wrote bode_samples.csv" severity note;
    wait;
  end process;

  --------------------------------------------------------------------------
  -- Log the steady-state samples to CSV, once per 100 kHz update.
  -- Data are real physical units, suitable for Python sine fitting.
  --------------------------------------------------------------------------
  csv_proc: process
    file csv_file : text open write_mode is "bode_samples.csv";
    variable l : line;
  begin
    write(l, string'("freq_hz,time_s,setpoint_A,feedback_A,control_V,plant_current_A"));
    writeline(csv_file, l);
    loop
      wait until rising_edge(clk);
      if acq_trig = '1' and capture_enable then
        write(l, sweep_frequency_hz);
        write(l, string'(","));
        write(l, real(now / 1 ns) * 1.0e-9);
        write(l, string'(","));
        write(l, s20_to_real(setpoint, FB_FS_A));
        write(l, string'(","));
        write(l, s20_to_real(feedback, FB_FS_A));
        write(l, string'(","));
        write(l, s20_to_real(control_out, CTRL_FS_V));
        write(l, string'(","));
        write(l, plant_current_a);
        writeline(csv_file, l);
      end if;
      if sweep_complete then
        file_close(csv_file);
        wait;
      end if;
    end loop;
  end process;

  --------------------------------------------------------------------------
  -- Simple pseudo-random noise generator
  --------------------------------------------------------------------------
  noise_proc : process(rst, clk)
    variable seed : integer := 7;
    variable nval : integer;
  begin
    if rst = '1' then
      noise <= to_signed(0, 20);
    elsif rising_edge(clk) then
      if acq_trig = '1' then
        seed := (seed * 17 + 3) mod 100;
        nval := seed - 50;  -- Range: -50 to +49 counts
        noise <= to_signed(nval, 20);
      end if;
    end if;
  end process;

  --------------------------------------------------------------------------
  -- RL plant model
  --
  -- control_out -> commanded voltage
  -- plant current updated once per acq_trig
  -- feedback = plant current + noise
  
  --  i[n+1] = ai[n] + bv[n]
  --  a = e^(-RTs/L),  b = (1-a)/R​
  --------------------------------------------------------------------------
  plant_proc : process(rst, clk)
    variable v_cmd   : real;
    variable i_next  : real;
  begin
    if rst = '1' then
      plant_current_a <= 0.0;
      plant_voltage_v <= 0.0;
      feedback        <= (others => '0');

    elsif rising_edge(clk) then
      if acq_trig = '1' then

        -- Convert PID output counts to volts
        v_cmd := s20_to_real(control_out, CTRL_FS_V);

        -- Optional voltage clamp
        if v_cmd > CTRL_FS_V then
          v_cmd := CTRL_FS_V;
        elsif v_cmd < -CTRL_FS_V then
          v_cmd := -CTRL_FS_V;
        end if;

        plant_voltage_v <= v_cmd;

        -- Exact discrete-time RL plant update
        i_next := A_PLANT * plant_current_a + B_PLANT * v_cmd;

        plant_current_a <= i_next;

        -- Convert plant current back to feedback counts and add noise
        feedback <= real_to_s20(i_next, FB_FS_A); -- + noise;
      end if;
    end if;
  end process;

end architecture;