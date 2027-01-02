// Generated from hardware facts. The record format is described at ClockTable.

extension GlymurClocks {
    /// Camera clock controller. Input 0 is its bus clock in the global controller.
    public static var camcc: ClockTable {
        ClockTable(name: "camcc", compatible: "qcom,glymur-camcc", aperture: 0x20000, storage: 8192, text: """
in 0 0 29
in 1 19200000
in 2 19200000
in 3 32000
map 0=i1 1=77 2=78 3=79 5=88
map 0=i1 6=84
map 0=i1 6=86
map 0=i1 4=81
map 0=i1 3=82 5=82
map 0=i3
map 0=i2
rates 160000000:3:4 200000000:3:3 400000000:3:1 600000000:2:1
rates 240000000:2:4 300000000:2:3 400000000:3:1
rates 30000000:5:31 37500000:2:31
rates 300000000:1:7 400000000:1:5 480000000:1:4
rates 266666667:3:2 400000000:3:1
rates 80000000:2:14 100000000:2:11 200000000:2:5 300000000:1:7 400000000:1:5
rates 300000000:2:3 400000000:3:1 480000000:5:1 600000000:1:3
rates 345600000:6:1 432000000:6:1 594000000:6:1 675000000:6:1 727000000:6:1
rates 266666667:3:2 400000000:3:1 480000000:5:1
rates 304000000:4:1 364000000:4:1 500000000:4:1 600000000:4:1 700000000:4:1
rates 160000000:3:4 200000000:3:3 400000000:3:1 480000000:5:1 600000000:2:1
rates 19200000:0:1 24000000:5:19:1:4 68571429:5:27
rates 60000000:5:15 75000000:2:15 150000000:2:7 300000000:1:7
rates 32000:0:1
rates 64000000:5:14 80000000:2:14
rates 19200000:0:1
setup 0x3e 0x8000 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00008408 0x00000002
setup 0x1f 0xaaaa 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000408 0x00000002
setup 0x32 0x0 0x12000000 0x00890263 0x1af04237 0x00000000 0 0
setup 0x24 0x0 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000408 0x00000002
setup 0x24 0x0 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000408 0x00000002
setup 0x32 0x0 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000408 0x00000002
branch 0 cam_cc_bps_ahb_clk 0x10274 0x10274 0 94 p
branch 1 cam_cc_bps_clk 0x103a4 0x103a4 0 2 p
root 2 cam_cc_bps_clk_src 0x10278 0 0 0 h
branch 3 cam_cc_bps_fast_ahb_clk 0x10144 0x10144 0 34 p
branch 4 cam_cc_camnoc_axi_nrt_clk 0x137e0 0x137e0 0 6 pvg
branch 5 cam_cc_camnoc_axi_rt_clk 0x137cc 0x137cc 0 6 p
root 6 cam_cc_camnoc_axi_rt_clk_src 0x137b4 0 0 1 h
branch 7 cam_cc_camnoc_dcd_xo_clk 0x137f0 0x137f0 0 95 p
branch 8 cam_cc_camnoc_xo_clk 0x137f4 0x137f4 0 95 p
branch 9 cam_cc_cci_0_clk 0x13638 0x13638 0 10 p
root 10 cam_cc_cci_0_clk_src 0x1350c 8 0 2 h
branch 11 cam_cc_cci_1_clk 0x13768 0x13768 0 12 p
root 12 cam_cc_cci_1_clk_src 0x1363c 8 0 2 h
branch 13 cam_cc_core_ahb_clk 0x13944 0x13944 0 94 pd
branch 14 cam_cc_cpas_ahb_clk 0x1376c 0x1376c 0 94 p
branch 15 cam_cc_cpas_bps_clk 0x103b4 0x103b4 0 2 p
branch 16 cam_cc_cpas_fast_ahb_clk 0x1377c 0x1377c 0 34 p
branch 17 cam_cc_cpas_ife_0_clk 0x11154 0x11154 0 40 p
branch 18 cam_cc_cpas_ife_1_clk 0x12040 0x12040 0 44 p
branch 19 cam_cc_cpas_ife_lite_clk 0x1313c 0x1313c 0 49 p
branch 20 cam_cc_cpas_ipe_nps_clk 0x1050c 0x1050c 0 55 p
root 21 cam_cc_cphy_rx_clk_src 0x11168 0 0 3 h
branch 22 cam_cc_csi0phytimer_clk 0x150f8 0x150f8 0 23 p
root 23 cam_cc_csi0phytimer_clk_src 0x150e0 0 0 4 h
branch 24 cam_cc_csi1phytimer_clk 0x1511c 0x1511c 0 25 p
root 25 cam_cc_csi1phytimer_clk_src 0x15104 0 0 4 h
branch 26 cam_cc_csi4phytimer_clk 0x15250 0x15250 0 27 p
root 27 cam_cc_csi4phytimer_clk_src 0x15124 0 0 4 h
branch 28 cam_cc_csid_clk 0x137a4 0x137a4 0 29 p
root 29 cam_cc_csid_clk_src 0x1378c 0 0 3 h
branch 30 cam_cc_csid_csiphy_rx_clk 0x15100 0x15100 0 21 p
branch 31 cam_cc_csiphy0_clk 0x150fc 0x150fc 0 21 p
branch 32 cam_cc_csiphy1_clk 0x15120 0x15120 0 21 p
branch 33 cam_cc_csiphy4_clk 0x15254 0x15254 0 21 p
root 34 cam_cc_fast_ahb_clk_src 0x10018 0 0 5 h
branch 35 cam_cc_gdsc_clk 0x13960 0x13960 0 - ks
branch 36 cam_cc_icp_ahb_clk 0x13508 0x13508 0 94 p
branch 37 cam_cc_icp_clk 0x134f8 0x134f8 0 38 p
root 38 cam_cc_icp_clk_src 0x133cc 0 0 6 h
branch 39 cam_cc_ife_0_clk 0x11144 0x11144 0 40 p
root 40 cam_cc_ife_0_clk_src 0x11018 0 1 7 h
branch 41 cam_cc_ife_0_dsp_clk 0x11158 0x11158 0 40 p
branch 42 cam_cc_ife_0_fast_ahb_clk 0x11164 0x11164 0 34 p
branch 43 cam_cc_ife_1_clk 0x12030 0x12030 0 44 p
root 44 cam_cc_ife_1_clk_src 0x12018 0 2 7 h
branch 45 cam_cc_ife_1_dsp_clk 0x12044 0x12044 0 44 p
branch 46 cam_cc_ife_1_fast_ahb_clk 0x12050 0x12050 0 34 p
branch 47 cam_cc_ife_lite_ahb_clk 0x13280 0x13280 0 94 p
branch 48 cam_cc_ife_lite_clk 0x1312c 0x1312c 0 49 p
root 49 cam_cc_ife_lite_clk_src 0x13000 0 0 8 h
branch 50 cam_cc_ife_lite_cphy_rx_clk 0x1327c 0x1327c 0 21 p
branch 51 cam_cc_ife_lite_csid_clk 0x1326c 0x1326c 0 52 p
root 52 cam_cc_ife_lite_csid_clk_src 0x13140 0 0 8 h
branch 53 cam_cc_ipe_nps_ahb_clk 0x10528 0x10528 0 94 p
branch 54 cam_cc_ipe_nps_clk 0x104fc 0x104fc 0 55 p
root 55 cam_cc_ipe_nps_clk_src 0x103d0 0 3 9 h
branch 56 cam_cc_ipe_nps_fast_ahb_clk 0x1052c 0x1052c 0 34 p
branch 57 cam_cc_ipe_pps_clk 0x10510 0x10510 0 55 p
branch 58 cam_cc_ipe_pps_fast_ahb_clk 0x10530 0x10530 0 34 p
branch 59 cam_cc_jpeg_clk 0x133b0 0x133b0 0 60 p
root 60 cam_cc_jpeg_clk_src 0x13284 0 0 10 h
branch 61 cam_cc_mclk0_clk 0x15018 0x15018 0 62 p
root 62 cam_cc_mclk0_clk_src 0x15000 8 4 11 h
branch 63 cam_cc_mclk1_clk 0x15034 0x15034 0 64 p
root 64 cam_cc_mclk1_clk_src 0x1501c 8 4 11 h
branch 65 cam_cc_mclk2_clk 0x15050 0x15050 0 66 p
root 66 cam_cc_mclk2_clk_src 0x15038 8 4 11 h
branch 67 cam_cc_mclk3_clk 0x1506c 0x1506c 0 68 p
root 68 cam_cc_mclk3_clk_src 0x15054 8 4 11 h
branch 69 cam_cc_mclk4_clk 0x15088 0x15088 0 70 p
root 70 cam_cc_mclk4_clk_src 0x15070 8 4 11 h
branch 71 cam_cc_mclk5_clk 0x150a4 0x150a4 0 72 p
root 72 cam_cc_mclk5_clk_src 0x1508c 8 4 11 h
branch 73 cam_cc_mclk6_clk 0x150c0 0x150c0 0 74 p
root 74 cam_cc_mclk6_clk_src 0x150a8 8 4 11 h
branch 75 cam_cc_mclk7_clk 0x150dc 0x150dc 0 76 p
root 76 cam_cc_mclk7_clk_src 0x150c4 8 4 11 h
pll 77 cam_cc_pll0 0x0 - 0 i1 0 -
div 78 cam_cc_pll0_out_even 0x18 10 4 77 po
div 79 cam_cc_pll0_out_odd 0x18 14 4 77 po
pll 80 cam_cc_pll1 0x1000 - 0 i1 1 t
div 81 cam_cc_pll1_out_even 0x1018 10 4 80 po
pll 82 cam_cc_pll2 0x2000 - 0 i1 2 i
pll 83 cam_cc_pll3 0x3000 - 0 i1 3 t
div 84 cam_cc_pll3_out_even 0x3018 10 4 83 po
pll 85 cam_cc_pll4 0x4000 - 0 i1 4 t
div 86 cam_cc_pll4_out_even 0x4018 10 4 85 po
pll 87 cam_cc_pll5 0x5000 - 0 i1 5 -
div 88 cam_cc_pll5_out_even 0x5018 10 4 87 po
branch 89 cam_cc_qdss_debug_clk 0x13928 0x13928 0 90 p
root 90 cam_cc_qdss_debug_clk_src 0x137fc 0 0 12 h
branch 91 cam_cc_qdss_debug_xo_clk 0x1392c 0x1392c 0 95 p
branch 92 cam_cc_sleep_clk 0x1397c 0x1397c 0 - ks
root 93 cam_cc_sleep_clk_src 0x13964 0 5 13 -
root 94 cam_cc_slow_ahb_clk_src 0x10148 8 0 14 h
root 95 cam_cc_xo_clk_src 0x13948 0 6 15 h
reset 0 0x10000 0 -
reset 1 0x133c8 0 -
reset 2 0x11000 0 -
reset 3 0x12000 0 -
reset 4 0x103b8 0 -
reset 5 0x137f8 0 -
domain 0 cam_cc_bps_gdsc 0x10004 0x10004 0x10004 0 0x22f 4 cft
domain 1 cam_cc_ife_0_gdsc 0x11004 0x11004 0x11004 0 0x22f 4 cf
domain 2 cam_cc_ife_1_gdsc 0x12004 0x12004 0x12004 0 0x22f 4 cf
domain 3 cam_cc_ipe_0_gdsc 0x103bc 0x103bc 0x103bc 0 0x22f 4 cft
domain 4 cam_cc_titan_top_gdsc 0x13930 0x13930 0x13930 0 0x22f - cf
""")
    }
}
