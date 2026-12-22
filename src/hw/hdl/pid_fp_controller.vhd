--PID Controller

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library xil_defaultlib;
use xil_defaultlib.psc_pkg.ALL;


entity pid_fp_controller is
  port (
    clk         : in  std_logic;
    rst         : in  std_logic;
    start       : in  std_logic; 
    pid_cntrl   : in t_pid_cntrl_onech;
 	pid_stat    : out t_pid_stat_onech;          
    setpoint    : in  signed(19 downto 0);
    feedback    : in  signed(19 downto 0); 
    control_out : out signed(19 downto 0); 
    pid_done    : out std_logic
);
end entity;


architecture behv of pid_fp_controller is


  signal setpt_f           : std_logic_vector(31 downto 0);
  signal fdbk_f            : std_logic_vector(31 downto 0);
  signal err_f             : std_logic_vector(31 downto 0);
  signal err_sign_reg      : std_logic; 
  signal pterm_f           : std_logic_vector(31 downto 0); 
  signal delta_iterm_f     : std_logic_vector(31 downto 0);
  signal iterm_f           : std_logic_vector(31 downto 0);

  signal ilimit_pos        : std_logic_vector(7 downto 0);
  signal ilimit_neg        : std_logic_vector(7 downto 0);  
  signal pid_sum_f         : std_logic_vector(31 downto 0);
  signal setptout_fp       : std_logic_vector(31 downto 0);   
  signal setptout          : std_logic_vector(19 downto 0); 
  
  signal setpt_f_valid     : std_logic;
  signal err_valid         : std_logic;
  signal delta_iterm_valid : std_logic;
  signal iterm_valid       : std_logic;
  signal sum_valid         : std_logic;
  
  
  signal delta_iterm_f64   : std_logic_vector(63 downto 0);
  signal delta_iterm64_valid : std_logic;
  signal iterm_f64         : std_logic_vector(63 downto 0);
  signal iterm64_valid     : std_logic;
  signal iterm_prev_f      : std_logic_vector(63 downto 0) := (others => '0');


  
--  attribute mark_debug     : string; 
--  attribute mark_debug of setpoint: signal is "true";
--  attribute mark_debug of feedback: signal is "true";
--  attribute mark_debug of start: signal is "true";
--  attribute mark_debug of pid_cntrl: signal is "true";
--  attribute mark_debug of setpt_f: signal is "true";
--  attribute mark_debug of fdbk_f: signal is "true";
--  attribute mark_debug of pterm_f: signal is "true";  
--  attribute mark_debug of err_f: signal is "true";   
--  attribute mark_debug of setptout_fp: signal is "true";
--  attribute mark_debug of control_out: signal is "true";



begin

pid_stat.setptin_f <= setpt_f;
pid_stat.fdbk_f <= fdbk_f;
pid_stat.error_f <= err_f;
pid_stat.pterm_f <= pterm_f;
pid_stat.iterm_f <= iterm_f;
pid_stat.dterm_f <= delta_iterm_f;
pid_stat.sumterm_f <= pid_sum_f;

pid_stat.setptout <= control_out;

control_out <= signed(setptout_fp(31 downto 12));


--fixed to float conversion for set point
setpt_conv : entity work.fix20_to_float
  PORT MAP (
    aclk => clk,
    s_axis_a_tvalid => start, --'1',
    s_axis_a_tdata => std_logic_vector(resize(setpoint,24)),
    m_axis_result_tvalid => setpt_f_valid, --open,
    m_axis_result_tdata => setpt_f
  );


--fixed to float conversion for feedback
fdbk_conv : entity work.fix20_to_float
  PORT MAP (
    aclk => clk,
    s_axis_a_tvalid => start, --'1',
    s_axis_a_tdata => std_logic_vector(resize(feedback,24)),
    m_axis_result_tvalid => open,
    m_axis_result_tdata => fdbk_f
  );
  

--Error = setpoint - feedback
error_term : entity work.fp_sub
  PORT MAP (
    aclk => clk,
    s_axis_a_tvalid => setpt_f_valid, --start, --'1',
    s_axis_a_tdata => setpt_f,
    s_axis_b_tvalid => '1',
    s_axis_b_tdata => fdbk_f,
    m_axis_result_tvalid => err_valid, 
    m_axis_result_tdata => err_f
  );


-- P = Kp * error
p_term: entity work.fp_mult
  port map (
    aclk  => clk,
    s_axis_a_tvalid => err_valid, 
    s_axis_a_tdata => pid_cntrl.kp,
    s_axis_b_tvalid => '1',
    s_axis_b_tdata => err_f,
    m_axis_result_tvalid => open,
    m_axis_result_tdata => pterm_f
 );
 
 
 -- deltaI = Ki * error
delta_i_term: entity work.fp_mult
  port map (
    aclk  => clk,
    s_axis_a_tvalid => err_valid, 
    s_axis_a_tdata => pid_cntrl.ki,
    s_axis_b_tvalid => '1',  
    s_axis_b_tdata => err_f,
    m_axis_result_tvalid => delta_iterm_valid, 
    m_axis_result_tdata => delta_iterm_f
 );
 
 
-- Convert deltaI from 32-bit to 64-bit floating point
delta_i_conv : entity work.fp32_to_fp64
  port map (
    aclk                  => clk,
    s_axis_a_tvalid       => delta_iterm_valid,
    s_axis_a_tdata        => delta_iterm_f,
    m_axis_result_tvalid  => delta_iterm64_valid,
    m_axis_result_tdata   => delta_iterm_f64
  ); 
 
 
 
  
-- Accumulator deltaI + Iterm
integral_term : entity work.fp_add64
  port map (
    aclk => clk,
    s_axis_a_tvalid => delta_iterm64_valid, 
    s_axis_a_tdata => delta_iterm_f64,
    s_axis_b_tvalid => delta_iterm64_valid,  
    s_axis_b_tdata => iterm_prev_f,
    m_axis_result_tvalid => iterm64_valid, 
    m_axis_result_tdata => iterm_f64
  );
  
    
integeral_limit_hi : entity work.fp_lim_hi
    port map (
        aclk => clk,
        s_axis_a_tvalid => iterm_valid,
        s_axis_a_tready => open,
        s_axis_a_tdata => iterm_f,
        s_axis_b_tvalid => '1',
        s_axis_b_tready => open,
        s_axis_b_tdata => pid_cntrl.ilimit_pos,
        m_axis_result_tvalid => open, --ilimit_hi_valid,
        m_axis_result_tdata => ilimit_pos -- '1' if a >= to b (float compare)
    ); 
    
 integeral_limit_lo : entity work.fp_lim_lo
    port map (
        aclk => clk,
        s_axis_a_tvalid => iterm_valid,
        s_axis_a_tready => open,
        s_axis_a_tdata => iterm_f,
        s_axis_b_tvalid => '1',
        s_axis_b_tready => open,
        s_axis_b_tdata => pid_cntrl.ilimit_neg,
        m_axis_result_tvalid => open, --ilimit_lo_valid,
        m_axis_result_tdata => ilimit_neg-- '1' if a =< to b (float compare)
    ); 



-- Latch the 64-bit integral for the next update
process(clk)
begin
  if rising_edge(clk) then
    if rst = '1' or pid_cntrl.ireset = '1' then
      iterm_prev_f <= (others => '0');
    elsif iterm64_valid = '1' then
      iterm_prev_f <= iterm_f64;
    end if;
  end if;
end process;




-- latch the integral for the next update
--process(clk)
--begin
--  if (rising_edge(clk)) then
--    if (start = '1') then
--      if (ilimit_pos = x"01") then
--        iterm_prev_f <= pid_cntrl.ilimit_pos;
--      elsif (ilimit_neg = x"01") then
--        iterm_prev_f <= pid_cntrl.ilimit_neg;
--      else
--        iterm_prev_f <= iterm_f64;
--      end if;
--    end if;
--    if (pid_cntrl.ireset = '1') then
--       iterm_prev_f <= (others => '0');
--    end if;
--  end if;
--end process;



-- I = Ki * integral
-- i_term: entity work.fp_mult
--  port map (
--    aclk                => clk,
--    s_axis_a_tvalid     => err_int_valid, 
--    s_axis_a_tdata      => pid_cntrl.ki,
--    s_axis_b_tvalid     => err_int_valid, 
--    s_axis_b_tdata      => err_int_f,
--    m_axis_result_tvalid => iterm_valid, 
--    m_axis_result_tdata  => iterm_f
-- );


-- Convert integral term from 64-bit to 32-bit floating point
iterm_conv : entity work.fp64_to_fp32
  port map (
    aclk                  => clk,
    s_axis_a_tvalid       => iterm64_valid,
    --s_axis_a_tready       => open,
    s_axis_a_tdata        => iterm_f64,
    m_axis_result_tvalid  => iterm_valid,
    --m_axis_result_tready  => '1',
    m_axis_result_tdata   => iterm_f
  );





-- PID = P + I + D  (forget D for now)
sum_term : entity work.fp_add
  PORT MAP (
    aclk => clk,
    s_axis_a_tvalid => iterm_valid, 
    s_axis_a_tdata => pterm_f,
    s_axis_b_tvalid => iterm_valid, 
    s_axis_b_tdata => iterm_f,
    m_axis_result_tvalid => sum_valid, --open,
    m_axis_result_tdata => pid_sum_f
  );


-- Convert to Fixed20 and Output to DAC
setpt_out : entity work.float_to_fix20
  PORT MAP (
    aclk => clk,
    s_axis_a_tvalid =>  sum_valid, --'1',
    s_axis_a_tdata => pid_sum_f,
    m_axis_result_tvalid => pid_done, --open,
    m_axis_result_tdata => setptout_fp
  );


    
end architecture;
