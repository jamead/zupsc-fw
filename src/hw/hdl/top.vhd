
library IEEE;
use IEEE.std_logic_1164.ALL;
use IEEE.numeric_std.ALL;

library UNISIM;
use UNISIM.VCOMPONENTS.ALL;
 
library desyrdl;
use desyrdl.common.all;
use desyrdl.pkg_pl_regs.all;

library xil_defaultlib;
use xil_defaultlib.psc_pkg.ALL;
 

library work;
use work.psc_pkg.ALL;


entity top is
generic(
    FPGA_VERSION			: integer := 1;
    SIM_MODE				: integer := 0
    );
  port (
  
    -- 20-bit ADC Channels for DCCT (8 - LTC2376)
    dcct_adc_cnv            : out std_logic_vector(3 downto 0);
    dcct_adc_busy           : in std_logic_vector(3 downto 0);
    dcct_adc_sck            : out std_logic_vector(3 downto 0);
    dcct_adc_sdo            : in std_logic_vector(7 downto 0);
    
    -- 20-bit DAC Channels (4 - AD5781)
    stpt_dac_sck            : out std_logic_vector(3 downto 0);
    stpt_dac_sdo            : out std_logic_vector(3 downto 0);
    stpt_dac_sync           : out std_logic_vector(3 downto 0);
    
    -- 16-bit ADC Channels for monitoring (4 - ADS5868)
    mon_adc_cnv             : out std_logic_vector(3 downto 0);
    mon_adc_sck             : out std_logic_vector(3 downto 0);
    mon_adc_fs              : out std_logic_vector(3 downto 0);
    mon_adc_rst             : out std_logic_vector(3 downto 0);
    mon_adc_busy            : out std_logic_vector(3 downto 0);
    mon_adc_sdo             : in std_logic_vector(3 downto 0);

    -- command / status (4 bits per channel)
    dig_in                  : in std_logic_vector(15 downto 0);
    dig_out                 : out std_logic_vector(15 downto 0);
    
    dcct_flt                : in std_logic_vector(3 downto 0);
         
    -- Embedded Event Receiver
    gth_evr_refclk_p        : in std_logic;
    gth_evr_refclk_n        : in std_logic;
    gth_evr_tx_p            : out std_logic;
    gth_evr_tx_n            : out std_logic;
    gth_evr_rx_p            : in std_logic;
    gth_evr_rx_n            : in std_logic;
    
    --FOFB gigE interface
--    gth_gige_refclk_p       : in std_logic;
--    gth_gige_refclk_n       : in std_logic;
    gth_fofb_rx_p           : in std_logic;
    gth_fofb_rx_n           : in std_logic;
    gth_fofb_tx_p           : out std_logic;
    gth_fofb_tx_n           : out std_logic;
    
    --sfp info
    sfp_led                 : out std_logic_vector(11 downto 0);
    sfp_rxlos               : in std_logic_vector(5 downto 0);
    
    --front panel
    fp_in                   : in std_logic_vector(3 downto 0);
    fp_out                  : out std_logic_vector(3 downto 0);
    fp_led                  : out std_logic_vector(7 downto 0);
    dbg                     : out std_logic_vector(19 downto 0); 

    --enables power to AFE (power sequencing)
    afe_enb                 : out std_logic


  );
end top;
 

architecture behv of top is

   signal pl_reset              : std_logic;
   signal pl_resetn             : std_logic;
   signal pl_clk0               : std_logic;
 
   signal gtx_gige_refclk       : std_logic;
   signal gtx_evr_refclk        : std_logic;
   
   
   signal acq_trig              : std_logic; 
   signal acq_freq              : std_logic_vector(31 downto 0);  
   --signal tenkhz_trig           : std_logic;
   signal adc_done              : std_logic;   
 
   signal m_axi4_m2s            : t_pl_regs_m2s;
   signal m_axi4_s2m            : t_pl_regs_s2m;
 
   signal s_axi4_m2s            : t_pl_snapshot_axi4_m2s;
   signal s_axi4_s2m            : t_pl_snapshot_axi4_s2m;  
   signal ss_buf_stat           : t_snapshot_stat; 
   
   signal fault_params          : t_fault_params;
   signal fault_stat            : t_fault_stat;
       
   signal dcct_adcs             : t_dcct_adcs;
   signal dcct_adcs_ave         : t_dcct_adcs_ave;
   signal dcct_params           : t_dcct_adcs_params;

   signal mon_params            : t_mon_adcs_params;
   signal mon_adcs              : t_mon_adcs;
   signal mon_adcs_ave          : t_mon_adcs_ave;
   
   signal evr_params            : t_evr_params;
   signal evr_trigs             : t_evr_trigs;
   
   signal evr_tbt_trig          : std_logic;
   signal evr_fa_trig           : std_logic;
   signal evr_sa_trig           : std_logic;
   signal evr_gps_trig          : std_logic;
   signal evr_dma_trig          : std_logic;  
   signal evr_ts                : std_logic_vector(63 downto 0); 
   signal evr_rcvd_clk          : std_logic;
   signal evr_ref_clk           : std_logic;
   
   
   signal dig_cntrl             : t_dig_cntrl;
   signal dig_stat              : t_dig_stat;
   
   signal pid_cntrl             : t_pid_cntrl;
   signal pid_stat              : t_pid_stat;   
   
   signal fofb_params           : t_fofb_params;
   signal fofb_stat             : t_fofb_stat;
   signal fofb_data             : t_fofb_data;
   
   signal accum_done            : std_logic_vector(3 downto 0);
   
   signal dac_cntrl             : t_dac_cntrl;
   signal dac_stat              : t_dac_stat;  
   signal pl_temp               : std_logic_vector(11 downto 0); 
   
   signal ioc_access_led        : std_logic;
   signal tenhz_datasend_led    : std_logic;

   signal sa_trig_stretch       : std_logic;
   
   signal gth_refclk            : std_logic;
  
   --debug signals (connect to ila)
   attribute mark_debug                 : string;
   attribute mark_debug of pl_reset : signal is "true";
   attribute mark_debug of pl_resetn : signal is "true";


   attribute mark_debug of acq_trig: signal is "true";
   attribute mark_debug of dcct_adc_cnv  : signal is "true";
   attribute mark_debug of dcct_adc_busy : signal is "true";
   attribute mark_debug of dcct_adc_sck : signal is "true";
   attribute mark_debug of dcct_adc_sdo : signal is "true";
  
  
   attribute mark_debug of mon_adc_cnv : signal is "true";
   attribute mark_debug of mon_adc_sck : signal is "true";
   attribute mark_debug of mon_adc_sdo : signal is "true";
   attribute mark_debug of mon_adc_fs  : signal is "true";

   
   
   
   
   --attribute mark_debug of evr_params : signal is "true";
   --attribute mark_debug of evr_trigs : signal is "true";
   --attribute mark_debug of m_axi4_m2s      : signal is "true";
   --attribute mark_debug of m_axi4_s2m      : signal is "true";



begin

afe_enb <= '1';

fp_led(0) <= tenhz_datasend_led;   
fp_led(2) <= ioc_access_led;  
fp_led(4) <= evr_trigs.onehz_trig_stretch; 
fp_led(6) <= '0';  
fp_led(1) <= '0'; --'0';
fp_led(3) <= '0';
fp_led(5) <= '0';
fp_led(7) <= '0';

sfp_led(0) <= evr_trigs.gps_trig;
sfp_led(11 downto 1) <= 11d"0";

dbg(0) <= evr_rcvd_clk;
dbg(1) <= '0';
dbg(2) <= '0';
dbg(3) <= '0'; 
dbg(4) <= pl_clk0;
dbg(5) <= acq_trig;
dbg(19 downto 6) <= (others => '0');

fp_out(3) <= '0';
fp_out(2) <= '0';
fp_out(1) <= acq_trig; --tenkhz_trig;
fp_out(0) <= pl_clk0;

pl_reset <= not pl_resetn; 



--fofb: entity work.fofb_top
--  port map(
--    pl_clk0 => pl_clk0,
--    reset => pl_reset,
--    gtrefclk_p => gtx_gige_refclk_p,
--    gtrefclk_n => gtx_gige_refclk_n,   
--    rxp => gtx_gige_rx_p,
--    rxn => gtx_gige_rx_n,
--    txp => gtx_gige_tx_p,
--    txn => gtx_gige_tx_n,
--    fofb_params => fofb_params,
--    fofb_stat => fofb_stat,
--	fofb_data => fofb_data 
--);
  

-- reads 8 channels of DCCT ADC's (2 per channel)
read_dcct_adcs: entity work.DCCT_ADC_module
  port map(
    clk => pl_clk0, 
    reset => pl_reset, 
    start => acq_trig, --tenkhz_trig,  
    dcct_params => dcct_params,
    dcct_out => dcct_adcs, 
    sdi => dcct_adc_sdo, 
    cnv => dcct_adc_cnv, 
    sclk => dcct_adc_sck, 
    busy => dcct_adc_busy,
	done => adc_done 
);


---- reads 4 monitor ADC's
read_mon_adcs: entity work.adc_8ch_module
  port map(
    clk => pl_clk0, 
    reset => pl_reset, 
    start => acq_trig, --tenkhz_trig, 
    mon_params => mon_params,  
    mon_adcs => mon_adcs,
    sdo => mon_adc_sdo,
    rst => mon_adc_rst,
    cnv => mon_adc_cnv, 
    fs => mon_adc_fs, 
    sck => mon_adc_sck,
    done => open
);


write_dacs: entity work.dac_ctrlr
  port map(
    clk => pl_clk0,  
    reset => pl_reset, 
    tenkhz_trig => adc_done, --acq_trig, --tenkhz_trig,
    dcct_adcs => dcct_adcs,  
    pid_cntrl => pid_cntrl,
    pid_stat => pid_stat,      
    fofb_data => fofb_data,
    dac_cntrl => dac_cntrl,
    dac_stat => dac_stat,  	
    sync => stpt_dac_sync,  
    sclk => stpt_dac_sck, 
    sdo => stpt_dac_sdo 	
);



fault_gen: entity work.fault_module
  port map(
    clk => pl_clk0,
    reset => pl_reset,
    tenkhz_trig => acq_trig, --tenkhz_trig,
    fault_params => fault_params,
    dcct_adcs => dcct_adcs,
    mon_adcs => mon_adcs,
    dac_stat => dac_stat,
    rcom => 4d"0" & dig_out, --rcom
    rsts => 4d"0" & dig_in, --rsts
    fault_stat => fault_stat 
);  
    
    
--accumulator (not yet integrated)
accum: entity work.adc_accumulator_top
  port map(
    clk => pl_clk0,
    reset => pl_reset,
    start => adc_done, 
    dcct_params => dcct_params, 
    mon_params => mon_params,
    dcct_adcs => dcct_adcs,
    mon_adcs => mon_adcs,
    dcct_adcs_ave => dcct_adcs_ave,
    mon_adcs_ave => mon_adcs_ave,
    done => accum_done
);
    
    
--generates the 10KHz triggers
sroc_gen: entity work.tenkhz_gen 
  port map(
    clk => pl_clk0,  
    reset => pl_reset,  	  
    evr_trigs => evr_trigs,
    evr_params => evr_params,
    flt_10kHz => open,  
    acq_freq => acq_freq,
    acq_trig => acq_trig
	--tenkhz_trig => tenkhz_trig
    ); 
    
    
--PS digital inputs/outputs
dig_io: entity work.digio_logic
  port map(
    clk => pl_clk0,
    reset => pl_reset,
    tenkhz_trig => acq_trig, --tenkhz_trig,
    fault => fault_stat,   
    rcom => dig_out, --rcom
    rsts => dcct_flt & dig_in, --rsts    
    dig_cntrl => dig_cntrl,
    dig_stat => dig_stat
);



-- Kiman FOFB
fofb: entity work.fofb_top 
  port map(
    sys_clk => pl_clk0, 
    sys_rst => pl_reset, 
    gth_reset => evr_params.reset, --gtx_rst,
    gth_refclk => gth_refclk, 	 -- 312.3 MHz reference clock
    trig => evr_trigs.fa_trig, 
    tx_p => gth_fofb_tx_p, 
    tx_n => gth_fofb_tx_n, 
    rx_p => gth_fofb_rx_p, 
    rx_n => gth_fofb_rx_n, 
    fofb_data => fofb_data 
);





--embedded event receiver
evr: entity work.evr_top 
  generic map (
    SIM_MODE => SIM_MODE
  )
  port map(
    sys_clk => pl_clk0,
    sys_rst => pl_reset, 
    gth_refclk_p => gth_evr_refclk_p,  -- 312.5 MHz reference clock
    gth_refclk_n => gth_evr_refclk_n,
    gth_tx_p => gth_evr_tx_p,
    gth_tx_n => gth_evr_tx_n,
    gth_rx_p => gth_evr_rx_p,
    gth_rx_n => gth_evr_rx_n,
    evr_params => evr_params,
    evr_trigs => evr_trigs,
    evr_rcvd_clk => evr_rcvd_clk,
    gth_refclk => gth_refclk
);	



--registers from/to ARM
ps_regs: entity work.ps_io
  generic map (
    FPGA_VERSION => FPGA_VERSION
    )
  port map (
    pl_clock => pl_clk0, 
    pl_reset => pl_reset, 
    m_axi4_m2s => m_axi4_m2s, 
    m_axi4_s2m => m_axi4_s2m,
    dcct_params => dcct_params,
    dcct_adcs => dcct_adcs_ave, 
    mon_adcs => mon_adcs_ave,
    mon_params => mon_params,
    dac_cntrl => dac_cntrl,
    dac_stat => dac_stat,
    ss_buf_stat => ss_buf_stat,
    evr_params => evr_params,
    evr_trigs => evr_trigs,
    dig_cntrl => dig_cntrl,
    dig_stat => dig_stat,
    fault_params => fault_params,
    fault_stat => fault_stat,
    pid_cntrl => pid_cntrl,
    pid_stat => pid_stat,    
    fofb_params => fofb_params,
	fofb_stat => fofb_stat,
	acq_freq => acq_freq,
    ioc_access_led => ioc_access_led,
    tenhz_datasend_led => tenhz_datasend_led               
  );

    
----store snapshot data to DDR 
--adc2ddr : entity work.axi4_write_adc
--  port map (
--    clk => pl_clk0,
--    reset => pl_reset,
--    trigger => acq_trig, --tenkhz_trig, -- and dig_cntrl.ps1.spare, 
--    s_axi4_m2s => s_axi4_m2s,
--    s_axi4_s2m => s_axi4_s2m,
--    dcct_adcs => dcct_adcs,
--    mon_adcs => mon_adcs,
--    dac_stat => dac_stat,
--    pid_stat => pid_stat,
--    ss_buf_stat => ss_buf_stat       
--  );


sys: component system
  port map (   
    pl_clk0 => pl_clk0,
    pl_resetn => pl_resetn,  

    m_axi_araddr => m_axi4_m2s.araddr, 
    m_axi_arprot => m_axi4_m2s.arprot,
    m_axi_arready => m_axi4_s2m.arready,
    m_axi_arvalid => m_axi4_m2s.arvalid,
    m_axi_awaddr => m_axi4_m2s.awaddr,
    m_axi_awprot => m_axi4_m2s.awprot,
    m_axi_awready => m_axi4_s2m.awready,
    m_axi_awvalid => m_axi4_m2s.awvalid,
    m_axi_bready => m_axi4_m2s.bready,
    m_axi_bresp => m_axi4_s2m.bresp,
    m_axi_bvalid => m_axi4_s2m.bvalid,
    m_axi_rdata => m_axi4_s2m.rdata,
    m_axi_rready => m_axi4_m2s.rready,
    m_axi_rresp => m_axi4_s2m.rresp,
    m_axi_rvalid => m_axi4_s2m.rvalid,
    m_axi_wdata => m_axi4_m2s.wdata,
    m_axi_wready => m_axi4_s2m.wready,
    m_axi_wstrb => m_axi4_m2s.wstrb,
    m_axi_wvalid => m_axi4_m2s.wvalid,
    
    s_axi_awaddr => s_axi4_m2s.awaddr, 
    s_axi_awburst => s_axi4_m2s.awburst, 
    s_axi_awcache => s_axi4_m2s.awcache, 
    s_axi_awlen => s_axi4_m2s.awlen, 
    s_axi_awlock => s_axi4_m2s.awlock, 
    s_axi_awprot => s_axi4_m2s.awprot, 
    s_axi_awqos => s_axi4_m2s.awqos, 
    s_axi_awready => s_axi4_s2m.awready, 
    s_axi_awsize => s_axi4_m2s.awsize, 
    s_axi_awvalid => s_axi4_m2s.awvalid, 
    s_axi_bready => s_axi4_m2s.bready, 
    s_axi_bresp => s_axi4_s2m.bresp, 
    s_axi_bvalid => s_axi4_s2m.bvalid, 
    s_axi_wdata => s_axi4_m2s.wdata, 
    s_axi_wlast => s_axi4_m2s.wlast, 
    s_axi_wready => s_axi4_s2m.wready, 
    s_axi_wstrb => s_axi4_m2s.wstrb, 
    s_axi_wvalid => s_axi4_m2s.wvalid         
  );

   
    
end behv;
