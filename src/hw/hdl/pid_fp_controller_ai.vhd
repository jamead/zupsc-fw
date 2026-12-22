-- zuPSC PI controller: weighted integral with a binary64 state.
-- All external ports/register widths are unchanged. See README_PI.md.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.psc_pkg.all;

entity pid_fp_controller is
  port (
    clk         : in  std_logic;
    rst         : in  std_logic;
    start       : in  std_logic;
    pid_cntrl   : in  t_pid_cntrl_onech;
    pid_stat    : out t_pid_stat_onech;
    setpoint    : in  signed(19 downto 0);
    feedback    : in  signed(19 downto 0);
    control_out : out signed(19 downto 0);
    pid_done    : out std_logic
  );
end entity;

architecture behv of pid_fp_controller is
  subtype f32 is std_logic_vector(31 downto 0);
  subtype f64 is std_logic_vector(63 downto 0);
  constant ZERO32 : f32 := (others => '0');
  constant ZERO64 : f64 := (others => '0');
  constant ONE32 : f32 := x"3F800000";
  constant ONE64 : f64 := x"3FF0000000000000";

  -- Exact IEEE-754 widening of normal single-precision values.
  -- The Xilinx floating-point IP flushes subnormals to signed zero.
  -- Only finite inputs are passed here.
  function widen(x : f32) return f64 is
    variable y : f64 := (others => '0');
  begin
    y(63) := x(31);
    if x(30 downto 23) /= x"00" then
      y(62 downto 52) := std_logic_vector(
        resize(unsigned(x(30 downto 23)), 11) + to_unsigned(896, 11));
      y(51 downto 29) := x(22 downto 0);
    end if;
    return y;
  end function;

  function finite_or_zero(x : f32) return f32 is
  begin
    if x(30 downto 23) = x"FF" then return ZERO32; end if;
    return x;
  end function;

  -- Legacy limit is an unsigned magnitude of the UNWEIGHTED sum.
  -- Multiply by abs(Ki) to retain existing IOC register units.
  -- Additionally cap integral magnitude at the normalized DAC rail.
  function limit64(x : f32) return f64 is
  begin
    if x(30 downto 23) = x"FF" and x(22 downto 0) /= "00000000000000000000000" then
      return ZERO64; -- NaN
    elsif unsigned(x(30 downto 0)) >= unsigned(ONE32(30 downto 0)) then
      return ONE64;
    else
      return widen('0' & x(30 downto 0));
    end if;
  end function;

  function clamp_i(x, lim : f64) return f64 is
  begin
    if x(62 downto 52) = "11111111111" and
       unsigned(x(51 downto 0)) /= 0 then
      return ZERO64; -- NaN
    elsif unsigned(x(62 downto 0)) > unsigned(lim(62 downto 0)) then
      return x(63) & lim(62 downto 0);
    end if;
    return x;
  end function;

  function clamp_dac(x : f32) return f32 is
  begin
    if x(30 downto 23) = x"FF" and unsigned(x(22 downto 0)) /= 0 then
      return ZERO32;
    elsif unsigned(x(30 downto 0)) >= unsigned(ONE32(30 downto 0)) then
      -- +1.0 is not representable in signed Q0.31. The largest
      -- single below 1.0 maps to the maximum 20-bit DAC code.
      if x(31) = '0' then return x"3F7FFFFF";
      else return x"BF800000"; end if;
    end if;
    return x;
  end function;

  type state_t is (FLUSH, IDLE, WAIT_INPUT, WAIT_ERROR, WAIT_PRODUCTS,
                   WAIT_DOUBLE, WAIT_SINGLE, WAIT_SUM, WAIT_DAC);
  signal state : state_t := FLUSH;
  signal flush_count : natural range 0 to 127 := 0;
  signal cancelled_i : std_logic := '0';

  signal launch, do_error, do_products, do_double, do_single, do_sum, do_dac : std_logic := '0';
  signal sp_in, fb_in : signed(19 downto 0) := (others => '0');
  signal kp_in, ki_in, limit_in : f32 := ZERO32;
  signal sp_result, fb_result, err_result, p_result, di_result, lim_result : f32;
  signal sp_valid, fb_valid, err_valid, p_valid, di_valid, lim_valid : std_logic;
  signal sp_reg, fb_reg, err_reg, p_reg, di_reg, i_reg, sum_reg : f32 := ZERO32;
  signal i_state : f64 := ZERO64;
  signal i_base, i_delta, i_limit, i_candidate, i_to_convert : f64 := ZERO64;
  signal double_valid, single_valid, sum_valid, dac_valid : std_logic;
  signal i_single, sum_result, dac_result : f32;
  signal dac_reg : signed(19 downto 0) := (others => '0');
begin
  pid_stat.setptin_f <= sp_reg;
  pid_stat.fdbk_f <= fb_reg;
  pid_stat.error_f <= err_reg;
  pid_stat.pterm_f <= p_reg;
  pid_stat.iterm_f <= i_reg;
  pid_stat.dterm_f <= di_reg; -- NEW meaning: Ki*error (increment), not raw sum
  pid_stat.sumterm_f <= sum_reg;
  pid_stat.setptout <= dac_reg;
  control_out <= dac_reg;

  -- Both AXI operands are valid together. Explicit latches and result-valid
  -- strobes avoid relying on invalid-cycle data or matching unrelated latencies.
  setpt_conv : entity work.fix20_to_float port map (
    aclk => clk, s_axis_a_tvalid => launch,
    s_axis_a_tdata => std_logic_vector(resize(sp_in,24)),
    m_axis_result_tvalid => sp_valid, m_axis_result_tdata => sp_result);
  fdbk_conv : entity work.fix20_to_float port map (
    aclk => clk, s_axis_a_tvalid => launch,
    s_axis_a_tdata => std_logic_vector(resize(fb_in,24)),
    m_axis_result_tvalid => fb_valid, m_axis_result_tdata => fb_result);
  error_term : entity work.fp_sub port map (
    aclk => clk, s_axis_a_tvalid => do_error, s_axis_a_tdata => sp_reg,
    s_axis_b_tvalid => do_error, s_axis_b_tdata => fb_reg,
    m_axis_result_tvalid => err_valid, m_axis_result_tdata => err_result);
  p_term : entity work.fp_mult port map (
    aclk => clk, s_axis_a_tvalid => do_products, s_axis_a_tdata => kp_in,
    s_axis_b_tvalid => do_products, s_axis_b_tdata => err_reg,
    m_axis_result_tvalid => p_valid, m_axis_result_tdata => p_result);
  i_increment : entity work.fp_mult port map (
    aclk => clk, s_axis_a_tvalid => do_products, s_axis_a_tdata => ki_in,
    s_axis_b_tvalid => do_products, s_axis_b_tdata => err_reg,
    m_axis_result_tvalid => di_valid, m_axis_result_tdata => di_result);
  i_limit_scale : entity work.fp_mult port map (
    aclk => clk, s_axis_a_tvalid => do_products, s_axis_a_tdata => '0' & ki_in(30 downto 0),
    s_axis_b_tvalid => do_products, s_axis_b_tdata => limit_in,
    m_axis_result_tvalid => lim_valid, m_axis_result_tdata => lim_result);
  integral_add : entity work.fp_pi_add64 port map (
    aclk => clk, s_axis_a_tvalid => do_double, s_axis_a_tdata => i_base,
    s_axis_b_tvalid => do_double, s_axis_b_tdata => i_delta,
    m_axis_result_tvalid => double_valid, m_axis_result_tdata => i_candidate);
  integral_readout : entity work.fp_pi_double_to_single port map (
    aclk => clk, s_axis_a_tvalid => do_single, s_axis_a_tdata => i_to_convert,
    m_axis_result_tvalid => single_valid, m_axis_result_tdata => i_single);
  sum_term : entity work.fp_add port map (
    aclk => clk, s_axis_a_tvalid => do_sum, s_axis_a_tdata => p_reg,
    s_axis_b_tvalid => do_sum, s_axis_b_tdata => i_reg,
    m_axis_result_tvalid => sum_valid, m_axis_result_tdata => sum_result);
  setpt_out : entity work.float_to_fix20 port map (
    aclk => clk, s_axis_a_tvalid => do_dac, s_axis_a_tdata => clamp_dac(sum_reg),
    m_axis_result_tvalid => dac_valid, m_axis_result_tdata => dac_result);

  process(clk)
    variable clamped : f64;
  begin
    if rising_edge(clk) then
      launch <= '0'; do_error <= '0'; do_products <= '0';
      do_double <= '0'; do_single <= '0'; do_sum <= '0'; do_dac <= '0';
      pid_done <= '0';
      if rst = '1' then
        -- IPs do not have reset ports. Drain any in-flight result before
        -- accepting a new sample. 128 clocks exceeds the individual IP latencies.
        state <= FLUSH; flush_count <= 0; cancelled_i <= '0';
        i_state <= ZERO64; i_to_convert <= ZERO64;
        sp_reg <= ZERO32; fb_reg <= ZERO32; err_reg <= ZERO32;
        p_reg <= ZERO32; di_reg <= ZERO32; i_reg <= ZERO32; sum_reg <= ZERO32;
        dac_reg <= (others => '0');
      else
        case state is
          when FLUSH =>
            if flush_count = 127 then state <= IDLE;
            else flush_count <= flush_count + 1; end if;
          when IDLE =>
            if start = '1' then
              sp_in <= setpoint; fb_in <= feedback;
              kp_in <= finite_or_zero(pid_cntrl.kp);
              ki_in <= finite_or_zero(pid_cntrl.ki);
              limit_in <= '0' & pid_cntrl.ilimit_pos(30 downto 0);
              cancelled_i <= pid_cntrl.ireset;
              launch <= '1'; state <= WAIT_INPUT;
            end if;
          when WAIT_INPUT =>
            -- Identical conversion cores, identical valid timing.
            if sp_valid = '1' and fb_valid = '1' then
              sp_reg <= sp_result; fb_reg <= fb_result;
              do_error <= '1'; state <= WAIT_ERROR;
            end if;
          when WAIT_ERROR =>
            if err_valid = '1' then
              err_reg <= err_result;
              do_products <= '1'; state <= WAIT_PRODUCTS;
            end if;
          when WAIT_PRODUCTS =>
            -- Three instances of the same multiplier IP.
            if p_valid = '1' and di_valid = '1' and lim_valid = '1' then
              p_reg <= p_result; di_reg <= finite_or_zero(di_result);
              i_base <= i_state;
              i_delta <= widen(finite_or_zero(di_result));
              i_limit <= limit64(lim_result);
              do_double <= '1'; state <= WAIT_DOUBLE;
            end if;
          when WAIT_DOUBLE =>
            if double_valid = '1' then
              clamped := clamp_i(i_candidate, i_limit);
              if cancelled_i = '1' or pid_cntrl.ireset = '1' then
                clamped := ZERO64;
              end if;
              i_state <= clamped;
              i_to_convert <= clamped;
              do_single <= '1'; state <= WAIT_SINGLE;
            end if;
          when WAIT_SINGLE =>
            if single_valid = '1' then
              if cancelled_i = '1' or pid_cntrl.ireset = '1' then
                i_reg <= ZERO32;
              else
                i_reg <= i_single;
              end if;
              do_sum <= '1'; state <= WAIT_SUM;
            end if;
          when WAIT_SUM =>
            if sum_valid = '1' then
              sum_reg <= sum_result;
              do_dac <= '1'; state <= WAIT_DAC;
            end if;
          when WAIT_DAC =>
            if dac_valid = '1' then
              dac_reg <= signed(dac_result(31 downto 12));
              pid_done <= '1'; state <= IDLE;
            end if;
        end case;
        -- Clear the state even between triggers. A reset arriving after the
        -- sum has launched may allow that one in-flight DAC update to complete;
        -- subsequent updates have zeroed integral state.
        if pid_cntrl.ireset = '1' then
          i_state <= ZERO64;
          cancelled_i <= '1';
        end if;
      end if;
    end if;
  end process;
end architecture;
