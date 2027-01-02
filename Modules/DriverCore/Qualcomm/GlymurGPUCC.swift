// Generated from hardware facts. The record format is described at ClockTable.

extension GlymurClocks {
    /// GPU clock controller. Inputs 1 and 2 come from the global controller.
    public static var gpucc: ClockTable {
        ClockTable(name: "gpucc", compatible: "qcom,glymur-gpucc", aperture: 0x9800, storage: 4096, text: """
in 0 19200000
in 1 600000000 56
in 2 300000000 57
map 0=i0 5=i1 6=i2
map 0=i0 1=23 2=24 3=23 5=i1 6=i2
rates 200000000:5:5
rates 19200000:0:1 575000000:2:1 700000000:2:1 725000000:2:1 750000000:2:1
rates 200000000:5:5 300000000:5:3 400000000:5:2
setup 0x3b 0xe555 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000408 0x00000002
branch 0 gpu_cc_ahb_clk 0x90bc 0x90bc 0 21 pd
branch 1 gpu_cc_cb_clk 0x93a4 0x93a4 0 - ks
branch 2 gpu_cc_cx_accu_shift_clk 0x9108 0x9108 0 - v
branch 3 gpu_cc_cx_ff_clk 0x90ec 0x90ec 0 9 p
branch 4 gpu_cc_cx_gmu_clk 0x90d4 0x90d4 0 11 kpv
branch 5 gpu_cc_cxo_aon_clk 0x9008 0x9008 0 - ks
branch 6 gpu_cc_cxo_clk 0x90e4 0x90e4 0 - -
branch 7 gpu_cc_demet_clk 0x9010 0x9010 0 - v
branch 8 gpu_cc_dpm_clk 0x910c 0x910c 0 - -
root 9 gpu_cc_ff_clk_src 0x9474 0 0 0 -
branch 10 gpu_cc_freq_measure_clk 0x900c 0x900c 0 - -
root 11 gpu_cc_gmu_clk_src 0x9318 0 1 1 -
branch 12 gpu_cc_gpu_smmu_vote_clk 0x7000 0x7000 0 - v
branch 13 gpu_cc_gx_accu_shift_clk 0x9070 0x9070 0 - v
branch 14 gpu_cc_gx_acd_ahb_ff_clk 0x9068 0x9068 0 9 p
branch 15 gpu_cc_gx_ahb_ff_clk 0x9064 0x9064 0 9 p
branch 16 gpu_cc_gx_gmu_clk 0x9060 0x9060 0 11 p
branch 17 gpu_cc_gx_rcg_ahb_ff_clk 0x906c 0x906c 0 9 pv
branch 18 gpu_cc_hub_aon_clk 0x93ec 0x93ec 0 19 kpv
root 19 gpu_cc_hub_clk_src 0x93f0 0 1 2 -
branch 20 gpu_cc_hub_cx_int_clk 0x90e8 0x90e8 0 19 kpv
div 21 gpu_cc_hub_div_clk_src 0x9430 0 4 19 p
branch 22 gpu_cc_memnoc_gfx_clk 0x90f0 0x90f0 0 - v
pll 23 gpu_cc_pll0 0x0 - 0 i0 0 t
div 24 gpu_cc_pll0_out_even 0x18 10 4 23 po
branch 25 gpu_cc_rscc_hub_aon_clk 0x93e8 0x93e8 0 19 p
branch 26 gpu_cc_rscc_xo_aon_clk 0x9004 0x9004 0 - ks
branch 27 gpu_cc_sleep_clk 0x90cc 0x90cc 0 - -
reset 0 0x93a0 0 -
reset 1 0x907c 0 -
reset 2 0x93e4 0 -
reset 3 0x9470 0 -
reset 4 0x9314 0 -
reset 5 0x905c 0 -
reset 6 0x9000 0 -
domain 0 gpu_cc_cx_gdsc 0x9080 0x9094 0x9080 0 0x22f - fv
""")
    }
}
