// Generated from hardware facts. The record format is described at ClockTable.

extension GlymurClocks {
    /// Display clock controller.
    public static var dispcc: ClockTable {
        ClockTable(name: "dispcc", compatible: "qcom,glymur-dispcc", aperture: 0x20000, storage: 8192, text: """
in 0 19200000
in 1 32000
link 2
vco 3 2
link 4
vco 5 4
link 6
vco 7 6
link 8
vco 9 8
link 14
vco 15 14
link 16
vco 17 16
map 0=i0 1=i11 3=i13
map 0=i0 4=89 6=89
map 0=i0 1=i11 2=i10 3=i13 4=i12
map 0=i0
map 0=i0 1=i2 2=i4 3=i6 4=i8 5=i16 6=i14
map 0=i0 1=i15 2=i3 3=i9 4=i5 5=i17 6=i7
map 0=i0 2=i10 4=i12
map 0=i0 1=88 4=89 6=89
map 0=i1
rates 19200000:0:1
rates 19200000:0:1 37500000:4:31 75000000:4:15
rates 19200000:0:1 85714286:1:5 100000000:1:5 150000000:1:5 156000000:1:5 205000000:1:5 337000000:1:5 417000000:1:5 532000000:1:5 600000000:1:5 660000000:1:5 717000000:1:5
rates 32000:0:1
setup 0xd 0x6492 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000008 0x00000002
setup 0x1f 0x4000 0x25c400e7 0x0a8060e0 0xf51dea20 0 0x00000008 0x00000002
branch 0 disp_cc_esync0_clk 0x80b8 0x80b8 0 1 p
root 1 disp_cc_esync0_clk_src 0x80c0 16 0 0 -
branch 2 disp_cc_esync1_clk 0x80bc 0x80bc 0 3 p
root 3 disp_cc_esync1_clk_src 0x80d8 16 0 0 -
branch 4 disp_cc_mdss_accu_shift_clk 0xe060 0xe060 0 93 pv
branch 5 disp_cc_mdss_ahb1_clk 0xa028 0xa028 0 7 p
branch 6 disp_cc_mdss_ahb_clk 0x80b0 0x80b0 0 7 p
root 7 disp_cc_mdss_ahb_clk_src 0x8360 0 1 1 h
branch 8 disp_cc_mdss_byte0_clk 0x8034 0x8034 0 9 p
root 9 disp_cc_mdss_byte0_clk_src 0x8180 0 2 - l
div 10 disp_cc_mdss_byte0_div_clk_src 0x8198 0 4 9 w
branch 11 disp_cc_mdss_byte0_intf_clk 0x8038 0x8038 0 10 p
branch 12 disp_cc_mdss_byte1_clk 0x803c 0x803c 0 13 p
root 13 disp_cc_mdss_byte1_clk_src 0x819c 0 2 - l
div 14 disp_cc_mdss_byte1_div_clk_src 0x81b4 0 4 13 w
branch 15 disp_cc_mdss_byte1_intf_clk 0x8040 0x8040 0 14 p
branch 16 disp_cc_mdss_dptx0_aux_clk 0x8064 0x8064 0 17 p
root 17 disp_cc_mdss_dptx0_aux_clk_src 0x8234 0 3 0 -
branch 18 disp_cc_mdss_dptx0_link_clk 0x804c 0x804c 0 19 p
root 19 disp_cc_mdss_dptx0_link_clk_src 0x81e8 0 4 - l
div 20 disp_cc_mdss_dptx0_link_div_clk_src 0x8200 0 4 19 p
branch 21 disp_cc_mdss_dptx0_link_dpin_clk 0x837c 0x837c 0 22 p
div 22 disp_cc_mdss_dptx0_link_dpin_div_clk_src 0x838c 0 4 19 p
branch 23 disp_cc_mdss_dptx0_link_intf_clk 0x8054 0x8054 0 20 p
branch 24 disp_cc_mdss_dptx0_pixel0_clk 0x805c 0x805c 0 25 p
root 25 disp_cc_mdss_dptx0_pixel0_clk_src 0x8204 16 5 0 w
branch 26 disp_cc_mdss_dptx0_pixel1_clk 0x8060 0x8060 0 27 p
root 27 disp_cc_mdss_dptx0_pixel1_clk_src 0x821c 16 5 0 w
branch 28 disp_cc_mdss_dptx0_usb_router_link_intf_clk 0x8050 0x8050 0 20 p
branch 29 disp_cc_mdss_dptx1_aux_clk 0x8080 0x8080 0 30 p
root 30 disp_cc_mdss_dptx1_aux_clk_src 0x8298 0 3 0 -
branch 31 disp_cc_mdss_dptx1_link_clk 0x8070 0x8070 0 32 p
root 32 disp_cc_mdss_dptx1_link_clk_src 0x827c 0 4 - l
div 33 disp_cc_mdss_dptx1_link_div_clk_src 0x8294 0 4 32 p
branch 34 disp_cc_mdss_dptx1_link_dpin_clk 0x8380 0x8380 0 35 p
div 35 disp_cc_mdss_dptx1_link_dpin_div_clk_src 0x8390 0 4 32 p
branch 36 disp_cc_mdss_dptx1_link_intf_clk 0x8078 0x8078 0 33 p
branch 37 disp_cc_mdss_dptx1_pixel0_clk 0x8068 0x8068 0 38 p
root 38 disp_cc_mdss_dptx1_pixel0_clk_src 0x824c 16 5 0 w
branch 39 disp_cc_mdss_dptx1_pixel1_clk 0x806c 0x806c 0 40 p
root 40 disp_cc_mdss_dptx1_pixel1_clk_src 0x8264 16 5 0 w
branch 41 disp_cc_mdss_dptx1_usb_router_link_intf_clk 0x8074 0x8074 0 33 p
branch 42 disp_cc_mdss_dptx2_aux_clk 0x8098 0x8098 0 43 p
root 43 disp_cc_mdss_dptx2_aux_clk_src 0x82fc 0 3 0 -
branch 44 disp_cc_mdss_dptx2_link_clk 0x808c 0x808c 0 45 p
root 45 disp_cc_mdss_dptx2_link_clk_src 0x82b0 0 4 - l
div 46 disp_cc_mdss_dptx2_link_div_clk_src 0x82c8 0 4 45 p
branch 47 disp_cc_mdss_dptx2_link_dpin_clk 0x8384 0x8384 0 48 p
div 48 disp_cc_mdss_dptx2_link_dpin_div_clk_src 0x8394 0 4 45 p
branch 49 disp_cc_mdss_dptx2_link_intf_clk 0x8090 0x8090 0 46 p
branch 50 disp_cc_mdss_dptx2_pixel0_clk 0x8084 0x8084 0 51 p
root 51 disp_cc_mdss_dptx2_pixel0_clk_src 0x82cc 16 5 0 w
branch 52 disp_cc_mdss_dptx2_pixel1_clk 0x8088 0x8088 0 53 p
root 53 disp_cc_mdss_dptx2_pixel1_clk_src 0x82e4 16 5 0 w
branch 54 disp_cc_mdss_dptx2_usb_router_link_intf_clk 0x8378 0x8378 0 46 p
branch 55 disp_cc_mdss_dptx3_aux_clk 0x80a8 0x80a8 0 56 p
root 56 disp_cc_mdss_dptx3_aux_clk_src 0x8348 0 3 0 -
branch 57 disp_cc_mdss_dptx3_link_clk 0x80a0 0x80a0 0 58 p
root 58 disp_cc_mdss_dptx3_link_clk_src 0x832c 0 4 - l
div 59 disp_cc_mdss_dptx3_link_div_clk_src 0x8344 0 4 58 p
branch 60 disp_cc_mdss_dptx3_link_dpin_clk 0x8388 0x8388 0 61 p
div 61 disp_cc_mdss_dptx3_link_dpin_div_clk_src 0x8398 0 4 58 p
branch 62 disp_cc_mdss_dptx3_link_intf_clk 0x80a4 0x80a4 0 59 p
branch 63 disp_cc_mdss_dptx3_pixel0_clk 0x809c 0x809c 0 64 p
root 64 disp_cc_mdss_dptx3_pixel0_clk_src 0x8314 16 5 0 w
branch 65 disp_cc_mdss_esc0_clk 0x8044 0x8044 0 66 p
root 66 disp_cc_mdss_esc0_clk_src 0x81b8 0 6 0 -
branch 67 disp_cc_mdss_esc1_clk 0x8048 0x8048 0 68 p
root 68 disp_cc_mdss_esc1_clk_src 0x81d0 0 6 0 -
branch 69 disp_cc_mdss_mdp1_clk 0xa004 0xa004 0 71 p
branch 70 disp_cc_mdss_mdp_clk 0x8010 0x8010 0 71 p
root 71 disp_cc_mdss_mdp_clk_src 0x8150 0 7 2 h
branch 72 disp_cc_mdss_mdp_lut1_clk 0xa014 0xa014 0 71 pv
branch 73 disp_cc_mdss_mdp_lut_clk 0x8020 0x8020 0 71 pv
branch 74 disp_cc_mdss_non_gdsc_ahb_clk 0xc004 0xc004 0 7 pv
branch 75 disp_cc_mdss_pclk0_clk 0x8004 0x8004 0 76 p
root 76 disp_cc_mdss_pclk0_clk_src 0x8108 8 2 - w
branch 77 disp_cc_mdss_pclk1_clk 0x8008 0x8008 0 78 p
root 78 disp_cc_mdss_pclk1_clk_src 0x8120 8 2 - w
branch 79 disp_cc_mdss_pclk2_clk 0x800c 0x800c 0 80 p
root 80 disp_cc_mdss_pclk2_clk_src 0x8138 8 2 - w
branch 81 disp_cc_mdss_rscc_ahb_clk 0xc00c 0xc00c 0 7 p
branch 82 disp_cc_mdss_rscc_vsync_clk 0xc008 0xc008 0 85 p
branch 83 disp_cc_mdss_vsync1_clk 0xa024 0xa024 0 85 p
branch 84 disp_cc_mdss_vsync_clk 0x8030 0x8030 0 85 p
root 85 disp_cc_mdss_vsync_clk_src 0x8168 0 3 0 -
branch 86 disp_cc_osc_clk 0x80b4 0x80b4 0 87 p
root 87 disp_cc_osc_clk_src 0x80f0 0 3 0 -
pll 88 disp_cc_pll0 0x0 - 0 i0 0 t
pll 89 disp_cc_pll1 0x1000 - 0 i0 1 -
branch 90 disp_cc_sleep_clk 0xe07c 0xe07c 0 - ks
root 91 disp_cc_sleep_clk_src 0xe064 0 8 3 -
branch 92 disp_cc_xo_clk 0xe05c 0xe05c 0 - ks
root 93 disp_cc_xo_clk_src 0xe044 0 3 0 -
reset 0 0x8000 0 -
reset 1 0xa000 0 -
reset 2 0xc000 0 -
domain 0 disp_cc_mdss_core_gdsc 0x9000 0x9000 0x9000 0 0x22f - cfh
domain 1 disp_cc_mdss_core_int2_gdsc 0xb000 0xb000 0xb000 0 0x22f - cfh
""")
    }
}
