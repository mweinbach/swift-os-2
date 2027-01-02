// Generated from hardware facts. The record format is described at ClockTable.

extension GlymurClocks {
    /// Global clock controller. The out-of-band serial clocks serve the secure world and are locked.
    public static var gcc: ClockTable {
        ClockTable(name: "gcc", compatible: "qcom,glymur-gcc", aperture: 0x1f9000, storage: 24576, text: """
in 0 19200000
in 1 19200000
in 2 32000
in 42 0
map 0=i0 1=0 5=i2 6=1
map 0=i0 5=i2
map 0=i0 1=0 6=1
map 0=i0 1=0 4=2 5=5 6=1
map 0=i0 1=0 4=2 6=1
map 0=i0 1=0 2=9 5=5 6=1
map 0=i0 1=0 5=5 6=1
map 0=i0
map 0=i0 1=3 6=4
map 0=340 1=i38 3=i6
map 0=345 1=i40 2=396 3=i11
map 0=350 1=i42 3=i16
map 0=i0 5=5
map 0=i35 2=i0
map 0=i36 2=i0
map 0=i32 2=i0
map 0=i33 2=i0
map 0=i34 2=i0
map 0=i0 1=0 2=8 6=1
map 0=i3 2=i38
map 0=i4 2=i38
map 0=i37 2=i0
map 0=i0 1=0 2=7 5=i2
map 0=i5 1=i37
map 0=i7 2=i37
map 0=i0 1=0 2=7
map 0=i8 2=i40
map 0=i9 2=i40
map 0=i39 2=i0
map 0=i0 1=0 2=7 3=8 5=i2
map 0=i10 1=i39
map 0=i0 1=0 3=6 6=1
map 0=i12 2=i39
map 0=i13 2=i42
map 0=i14 2=i42
map 0=i41 2=i0
map 0=i15 1=i41
map 0=i17 2=i41
rates 50000000:6:11 100000000:1:11 200000000:1:5
rates 19200000:0:1
rates 19200000:0:1 100000000:6:5
rates 60000000:1:19
rates 7372800:6:1:384:15625 14745600:6:1:768:15625 19200000:0:1 29491200:6:1:1536:15625 32000000:6:1:8:75 48000000:6:1:4:25 64000000:6:1:16:75 75000000:6:7 80000000:6:1:4:15 96000000:6:1:8:25 100000000:1:11 120000000:1:9 150000000:6:3 200000000:1:5 403000000:5:3
rates 7372800:6:1:384:15625 14745600:6:1:768:15625 19200000:0:1 29491200:6:1:1536:15625 32000000:6:1:8:75 48000000:6:1:4:25 64000000:6:1:16:75 75000000:6:7 80000000:6:1:4:15 96000000:6:1:8:25 100000000:1:11 120000000:1:9 150000000:6:3 200000000:1:5
rates 7372800:6:1:384:15625 14745600:6:1:768:15625 19200000:0:1 29491200:6:1:1536:15625 32000000:6:1:8:75 48000000:6:1:4:25 64000000:6:1:16:75 75000000:6:7 80000000:6:1:4:15 96000000:6:1:8:25 100000000:1:11 120000000:1:9
rates 7372800:6:1:384:15625 14745600:6:1:768:15625 19200000:0:1 29491200:6:1:1536:15625 32000000:6:1:8:75 48000000:6:1:4:25 64000000:6:1:16:75 75000000:6:7 80000000:6:1:4:15 96000000:6:1:8:25 100000000:1:11
rates 400000:0:23:1:4 25000000:6:23 50000000:6:11 100000000:6:5 202000000:2:7
rates 400000:0:23:1:4 25000000:6:23 75000000:1:15
rates 25000000:6:23 100000000:6:5 201500000:5:7 403000000:5:3
rates 100000000:6:5 201500000:5:7 403000000:5:3
rates 60000000:1:19 120000000:1:9
rates 66666667:6:8 133333333:1:8 200000000:1:5 240000000:1:4
rates 177666750:2:7 355333500:2:3
rates 19200000:0:1 125000000:2:7 250000000:2:3
rates 19200000:0:1 177666750:3:7 355333500:3:3
rates 100000000:6:5 311000000:3:5
pll 0 gcc_gpll0 0x0 0x62040 0 i0 - v
div 1 gcc_gpll0_out_even 0x18 10 4 0 o
pll 2 gcc_gpll1 0x1000 0x62040 1 i0 - v
pll 3 gcc_gpll14 0xe000 0x62040 14 i0 - v
div 4 gcc_gpll14_out_even 0xe018 10 4 3 o
pll 5 gcc_gpll4 0x4000 0x62040 4 i0 - v
pll 6 gcc_gpll5 0x5000 0x62040 5 i0 - v
pll 7 gcc_gpll7 0x7000 0x62040 7 i0 - v
pll 8 gcc_gpll8 0x8000 0x62040 8 i0 - v
pll 9 gcc_gpll9 0x9000 0x62040 9 i0 - v
branch 10 gcc_aggre_noc_pcie_3a_west_sf_axi_clk 0xdc0bc 0x62008 27 - v
branch 11 gcc_aggre_noc_pcie_3b_west_sf_axi_clk 0x941ec 0x62008 28 - v
branch 12 gcc_aggre_noc_pcie_4_west_sf_axi_clk 0x881d0 0x62008 29 - v
branch 13 gcc_aggre_noc_pcie_5_east_sf_axi_clk 0xc30d0 0x62008 30 - v
branch 14 gcc_aggre_noc_pcie_6_west_sf_axi_clk 0x8a1d0 0x62008 31 - v
branch 15 gcc_aggre_ufs_phy_axi_clk 0x77000 0x77000 0 279 pvg
branch 17 gcc_aggre_usb2_prim_axi_clk 0xbc17c 0xbc17c 0 297 pvg
branch 18 gcc_aggre_usb3_mp_axi_clk 0x9a004 0x9a004 0 303 pvg
branch 19 gcc_aggre_usb3_prim_axi_clk 0x3f00c 0x3f00c 0 309 pvg
branch 20 gcc_aggre_usb3_sec_axi_clk 0xe2004 0xe2004 0 315 pvg
branch 21 gcc_aggre_usb3_tert_axi_clk 0xe1004 0xe1004 0 321 pvg
branch 22 gcc_aggre_usb4_0_axi_clk 0x2b000 0x2b000 0 355 pvg
branch 23 gcc_aggre_usb4_1_axi_clk 0x2d000 0x2d000 0 384 pvg
branch 24 gcc_aggre_usb4_2_axi_clk 0xe0000 0xe0000 0 414 pvg
branch 25 gcc_av1e_ahb_clk 0x9b02c 0x9b02c 0 - ks
branch 26 gcc_av1e_axi_clk 0x9b030 0x9b030 0 - sg
branch 27 gcc_av1e_xo_clk 0x9b044 0x9b044 0 - ks
branch 28 gcc_boot_rom_ahb_clk 0x34038 0x62020 27 - vg
branch 29 gcc_camera_ahb_clk 0x26004 0x26004 0 - ks
branch 30 gcc_camera_hf_axi_clk 0x26014 0x26014 0 - sg
branch 31 gcc_camera_sf_axi_clk 0x26028 0x26028 0 - sg
branch 32 gcc_camera_xo_clk 0x26040 0x26040 0 - ks
branch 33 gcc_cfg_noc_pcie_anoc_ahb_clk 0x82004 0x62008 19 - vg
branch 34 gcc_cfg_noc_pcie_anoc_south_ahb_clk 0xba2ec 0x62008 16 - vg
branch 35 gcc_cfg_noc_usb2_prim_axi_clk 0xbc178 0xbc178 0 297 pvg
branch 36 gcc_cfg_noc_usb3_mp_axi_clk 0x9a000 0x9a000 0 303 pvg
branch 37 gcc_cfg_noc_usb3_prim_axi_clk 0x3f000 0x3f000 0 309 pvg
branch 38 gcc_cfg_noc_usb3_sec_axi_clk 0xe2000 0xe2000 0 315 pvg
branch 39 gcc_cfg_noc_usb3_tert_axi_clk 0xe1000 0xe1000 0 321 pvg
branch 40 gcc_cfg_noc_usb_anoc_ahb_clk 0x3f004 0x62008 17 - vg
branch 41 gcc_cfg_noc_usb_anoc_south_ahb_clk 0x3f008 0x62008 18 - vg
branch 42 gcc_disp_ahb_clk 0x27004 0x27004 0 - ks
branch 43 gcc_disp_hf_axi_clk 0x27008 0x27008 0 - ks
branch 44 gcc_eva_ahb_clk 0x9b004 0x9b004 0 - ks
branch 45 gcc_eva_axi0_clk 0x9b008 0x9b008 0 - sg
branch 46 gcc_eva_axi0c_clk 0x9b01c 0x9b01c 0 - vg
branch 47 gcc_eva_xo_clk 0x9b024 0x9b024 0 - ks
branch 48 gcc_gp1_clk 0x64000 0x64000 0 49 p
root 49 gcc_gp1_clk_src 0x64004 16 0 0 -
branch 50 gcc_gp2_clk 0x92000 0x92000 0 51 p
root 51 gcc_gp2_clk_src 0x92004 16 0 0 -
branch 52 gcc_gp3_clk 0x93000 0x93000 0 53 p
root 53 gcc_gp3_clk_src 0x93004 16 0 0 -
branch 54 gcc_gpu_cfg_ahb_clk 0x71004 0x71004 0 - ks
branch 55 gcc_gpu_gemnoc_gfx_clk 0x71010 0x71010 0 - vg
branch 56 gcc_gpu_gpll0_clk_src 0x71024 0x62038 0 0 pvg
branch 57 gcc_gpu_gpll0_div_clk_src 0x7102c 0x62038 1 1 pvg
branch 58 gcc_pcie_0_aux_clk 0xc8018 0x62010 25 59 pv
root 59 gcc_pcie_0_aux_clk_src 0xc8168 16 1 1 -
branch 60 gcc_pcie_0_cfg_ahb_clk 0xba4a8 0x62010 24 - vg
branch 61 gcc_pcie_0_mstr_axi_clk 0xba498 0x62010 23 - sg
branch 62 gcc_pcie_0_phy_rchng_clk 0xc8038 0x62010 27 63 pv
root 63 gcc_pcie_0_phy_rchng_clk_src 0xc803c 0 2 2 -
branch 64 gcc_pcie_0_pipe_clk 0xc8028 0x62010 26 364 ps
branch 65 gcc_pcie_0_slv_axi_clk 0xba488 0x62010 22 - vg
branch 66 gcc_pcie_0_slv_q2a_axi_clk 0xba484 0x62010 21 - v
branch 67 gcc_pcie_1_aux_clk 0x2e018 0x62010 18 68 pv
root 68 gcc_pcie_1_aux_clk_src 0x2e168 16 1 1 -
branch 69 gcc_pcie_1_cfg_ahb_clk 0xba480 0x62010 17 - vg
branch 70 gcc_pcie_1_mstr_axi_clk 0xba470 0x62010 16 - sg
branch 71 gcc_pcie_1_phy_rchng_clk 0x2e038 0x62010 20 72 pv
root 72 gcc_pcie_1_phy_rchng_clk_src 0x2e03c 0 2 2 -
branch 73 gcc_pcie_1_pipe_clk 0x2e028 0x62010 19 393 ps
branch 74 gcc_pcie_1_slv_axi_clk 0xba460 0x62010 15 - vg
branch 75 gcc_pcie_1_slv_q2a_axi_clk 0xba45c 0x62010 14 - v
branch 76 gcc_pcie_2_aux_clk 0xc0018 0x62018 0 77 pv
root 77 gcc_pcie_2_aux_clk_src 0xc0168 16 1 1 -
branch 78 gcc_pcie_2_cfg_ahb_clk 0xba4d0 0x62010 31 - vg
branch 79 gcc_pcie_2_mstr_axi_clk 0xba4c0 0x62010 30 - sg
branch 80 gcc_pcie_2_phy_rchng_clk 0xc0038 0x62018 2 81 pv
root 81 gcc_pcie_2_phy_rchng_clk_src 0xc003c 0 2 2 -
branch 82 gcc_pcie_2_pipe_clk 0xc0028 0x62018 1 423 ps
branch 83 gcc_pcie_2_slv_axi_clk 0xba4b0 0x62010 29 - vg
branch 84 gcc_pcie_2_slv_q2a_axi_clk 0xba4ac 0x62010 28 - v
branch 85 gcc_pcie_3a_aux_clk 0xdc04c 0x62028 16 86 pvg
root 86 gcc_pcie_3a_aux_clk_src 0xdc08c 16 1 1 -
branch 87 gcc_pcie_3a_cfg_ahb_clk 0xba4f0 0x62028 15 - vg
branch 88 gcc_pcie_3a_mstr_axi_clk 0xdc038 0x62028 14 - sg
branch 89 gcc_pcie_3a_phy_rchng_clk 0xdc06c 0x62028 18 90 pvg
root 90 gcc_pcie_3a_phy_rchng_clk_src 0xdc070 0 2 2 -
branch 91 gcc_pcie_3a_pipe_clk 0xdc05c 0x62028 17 92 psgme
phy 92 gcc_pcie_3a_pipe_clk_src 0xdc088 i18 -
branch 93 gcc_pcie_3a_slv_axi_clk 0xdc024 0x62028 13 - vg
branch 94 gcc_pcie_3a_slv_q2a_axi_clk 0xdc01c 0x62028 12 - vg
branch 95 gcc_pcie_3b_aux_clk 0x94050 0x62028 25 96 pv
root 96 gcc_pcie_3b_aux_clk_src 0x941b8 16 1 1 -
branch 97 gcc_pcie_3b_cfg_ahb_clk 0xba4f4 0x62028 24 - vg
branch 98 gcc_pcie_3b_mstr_axi_clk 0x94038 0x62028 23 - sg
branch 99 gcc_pcie_3b_phy_rchng_clk 0x94084 0x62028 28 100 pv
root 100 gcc_pcie_3b_phy_rchng_clk_src 0x94088 0 2 2 -
branch 101 gcc_pcie_3b_pipe_clk 0x94060 0x62028 26 102 psme
phy 102 gcc_pcie_3b_pipe_clk_src 0x941b4 i19 -
branch 103 gcc_pcie_3b_pipe_div2_clk 0x94074 0x62028 27 104 ps
div 104 gcc_pcie_3b_pipe_div_clk_src 0x94070 0 4 102 p
branch 105 gcc_pcie_3b_slv_axi_clk 0x94024 0x62028 22 - vg
branch 106 gcc_pcie_3b_slv_q2a_axi_clk 0x9401c 0x62028 21 - v
branch 107 gcc_pcie_4_aux_clk 0x88040 0x62030 17 108 pv
root 108 gcc_pcie_4_aux_clk_src 0x881a8 16 1 1 -
branch 109 gcc_pcie_4_cfg_ahb_clk 0xba4fc 0x62030 16 - vg
branch 110 gcc_pcie_4_mstr_axi_clk 0x88030 0x62030 15 - sg
branch 111 gcc_pcie_4_phy_rchng_clk 0x88074 0x62030 20 112 pv
root 112 gcc_pcie_4_phy_rchng_clk_src 0x88078 0 2 2 -
branch 113 gcc_pcie_4_pipe_clk 0x88050 0x62030 18 114 psme
phy 114 gcc_pcie_4_pipe_clk_src 0x881a4 i20 -
branch 115 gcc_pcie_4_pipe_div2_clk 0x88064 0x62030 19 116 ps
div 116 gcc_pcie_4_pipe_div_clk_src 0x88060 0 4 114 p
branch 117 gcc_pcie_4_slv_axi_clk 0x88020 0x62030 14 - vg
branch 118 gcc_pcie_4_slv_q2a_axi_clk 0x8801c 0x62030 13 - v
branch 119 gcc_pcie_5_aux_clk 0xc304c 0x62030 5 120 pv
root 120 gcc_pcie_5_aux_clk_src 0xc30a0 16 1 1 -
branch 121 gcc_pcie_5_cfg_ahb_clk 0xba4f8 0x62030 4 - vg
branch 122 gcc_pcie_5_mstr_axi_clk 0xc3038 0x62030 3 - sg
branch 123 gcc_pcie_5_phy_rchng_clk 0xc3080 0x62030 8 124 pv
root 124 gcc_pcie_5_phy_rchng_clk_src 0xc3084 0 2 2 -
branch 125 gcc_pcie_5_pipe_clk 0xc305c 0x62030 6 126 psme
phy 126 gcc_pcie_5_pipe_clk_src 0xc309c i21 -
branch 127 gcc_pcie_5_pipe_div2_clk 0xc3070 0x62030 7 128 ps
div 128 gcc_pcie_5_pipe_div_clk_src 0xc306c 0 4 126 p
branch 129 gcc_pcie_5_slv_axi_clk 0xc3024 0x62030 2 - vg
branch 130 gcc_pcie_5_slv_q2a_axi_clk 0xc301c 0x62030 1 - v
branch 131 gcc_pcie_6_aux_clk 0x8a040 0x62030 27 132 pv
root 132 gcc_pcie_6_aux_clk_src 0x8a1a8 16 1 1 -
branch 133 gcc_pcie_6_cfg_ahb_clk 0xba500 0x62030 26 - vg
branch 134 gcc_pcie_6_mstr_axi_clk 0x8a030 0x62030 25 - sg
branch 135 gcc_pcie_6_phy_rchng_clk 0x8a074 0x62030 30 136 pv
root 136 gcc_pcie_6_phy_rchng_clk_src 0x8a078 0 2 2 -
branch 137 gcc_pcie_6_pipe_clk 0x8a050 0x62030 28 138 psme
phy 138 gcc_pcie_6_pipe_clk_src 0x8a1a4 i22 -
branch 139 gcc_pcie_6_pipe_div2_clk 0x8a064 0x62030 29 140 ps
div 140 gcc_pcie_6_pipe_div_clk_src 0x8a060 0 4 138 p
branch 141 gcc_pcie_6_slv_axi_clk 0x8a020 0x62030 24 - vg
branch 142 gcc_pcie_6_slv_q2a_axi_clk 0x8a01c 0x62030 23 - v
branch 143 gcc_pcie_noc_pwrctl_clk 0xba2ac 0x62008 7 - v
branch 144 gcc_pcie_noc_qosgen_extref_clk 0xba2a8 0x62008 6 - v
branch 145 gcc_pcie_noc_sf_center_clk 0xba2b0 0x62008 8 - vg
branch 146 gcc_pcie_noc_slave_sf_east_clk 0xba2b8 0x62008 9 - vg
branch 147 gcc_pcie_noc_slave_sf_west_clk 0xba2c0 0x62008 10 - vg
branch 148 gcc_pcie_noc_tsctr_clk 0xba2a4 0x62008 5 - vg
branch 149 gcc_pcie_phy_3a_aux_clk 0x6c038 0x62028 19 150 pvg
root 150 gcc_pcie_phy_3a_aux_clk_src 0x6c01c 16 1 1 -
branch 151 gcc_pcie_phy_3b_aux_clk 0x75034 0x62028 31 152 pv
root 152 gcc_pcie_phy_3b_aux_clk_src 0x7501c 16 1 1 -
branch 153 gcc_pcie_phy_4_aux_clk 0xd3030 0x62030 21 154 pv
root 154 gcc_pcie_phy_4_aux_clk_src 0xd3018 16 1 1 -
branch 155 gcc_pcie_phy_5_aux_clk 0xd2030 0x62030 11 156 pv
root 156 gcc_pcie_phy_5_aux_clk_src 0xd2018 16 1 1 -
branch 157 gcc_pcie_phy_6_aux_clk 0xd4030 0x62030 31 158 pv
root 158 gcc_pcie_phy_6_aux_clk_src 0xd4018 16 1 1 -
branch 159 gcc_pcie_rscc_cfg_ahb_clk 0xb8004 0x62038 2 - vg
branch 160 gcc_pcie_rscc_xo_clk 0xb8008 0x62038 3 - v
branch 161 gcc_pdm2_clk 0x3300c 0x3300c 0 162 p
root 162 gcc_pdm2_clk_src 0x33010 0 2 3 -
branch 163 gcc_pdm_ahb_clk 0x33004 0x33004 0 - vg
branch 164 gcc_pdm_xo4_clk 0x33008 0x33008 0 - -
branch 165 gcc_qmip_av1e_ahb_clk 0x9b048 0x9b048 0 - vg
branch 166 gcc_qmip_camera_cmd_ahb_clk 0x26010 0x26010 0 - vg
branch 167 gcc_qmip_camera_nrt_ahb_clk 0x26008 0x26008 0 - vg
branch 168 gcc_qmip_camera_rt_ahb_clk 0x2600c 0x2600c 0 - vg
branch 169 gcc_qmip_gpu_ahb_clk 0x71008 0x71008 0 - vg
branch 170 gcc_qmip_pcie_3a_ahb_clk 0xdc018 0x62028 11 - vg
branch 171 gcc_qmip_pcie_3b_ahb_clk 0x94018 0x62028 20 - vg
branch 172 gcc_qmip_pcie_4_ahb_clk 0x88018 0x62030 12 - vg
branch 173 gcc_qmip_pcie_5_ahb_clk 0xc3018 0x62030 0 - vg
branch 174 gcc_qmip_pcie_6_ahb_clk 0x8a018 0x62030 22 - vg
branch 175 gcc_qmip_video_cv_cpu_ahb_clk 0x32018 0x32018 0 - vg
branch 176 gcc_qmip_video_cvp_ahb_clk 0x32008 0x32008 0 - vg
branch 177 gcc_qmip_video_v_cpu_ahb_clk 0x32014 0x32014 0 - vg
branch 178 gcc_qmip_video_vcodec1_ahb_clk 0x32010 0x32010 0 - vg
branch 179 gcc_qmip_video_vcodec_ahb_clk 0x3200c 0x3200c 0 - vg
branch 180 gcc_qupv3_oob_core_2x_clk 0xc5040 0x62018 5 - xv
branch 181 gcc_qupv3_oob_core_clk 0xc502c 0x62018 4 - xv
branch 182 gcc_qupv3_oob_m_ahb_clk 0xe7004 0xe7004 0 - xvg
branch 183 gcc_qupv3_oob_qspi_s0_clk 0xe7040 0x62018 9 184 xpv
root 184 gcc_qupv3_oob_qspi_s0_clk_src 0xe7044 16 3 4 xq
branch 185 gcc_qupv3_oob_qspi_s1_clk 0xe729c 0x62018 10 186 xpv
root 186 gcc_qupv3_oob_qspi_s1_clk_src 0xe7170 16 4 5 xq
branch 187 gcc_qupv3_oob_s0_clk 0xe7014 0x62018 6 188 xpv
div 188 gcc_qupv3_oob_s0_clk_src 0xe7024 0 4 184 xp
branch 189 gcc_qupv3_oob_s1_clk 0xe7028 0x62018 7 190 xpv
div 190 gcc_qupv3_oob_s1_clk_src 0xe7038 0 4 186 xp
branch 191 gcc_qupv3_oob_s_ahb_clk 0xc5028 0x62018 3 - xvg
branch 192 gcc_qupv3_oob_tcxo_clk 0xe703c 0x62018 8 - xv
branch 193 gcc_qupv3_wrap0_core_2x_clk 0xc5448 0x62020 12 - v
branch 194 gcc_qupv3_wrap0_core_clk 0xc5434 0x62020 11 - v
branch 195 gcc_qupv3_wrap0_qspi_s2_clk 0x2879c 0x62020 22 196 pv
root 196 gcc_qupv3_wrap0_qspi_s2_clk_src 0x287a0 16 4 5 q
branch 197 gcc_qupv3_wrap0_qspi_s3_clk 0x288cc 0x62020 23 198 pv
root 198 gcc_qupv3_wrap0_qspi_s3_clk_src 0x288d0 16 4 5 q
branch 199 gcc_qupv3_wrap0_qspi_s6_clk 0x28798 0x62020 21 200 pv
root 200 gcc_qupv3_wrap0_qspi_s6_clk_src 0x2866c 16 4 5 q
branch 201 gcc_qupv3_wrap0_s0_clk 0x28004 0x62020 13 202 pv
root 202 gcc_qupv3_wrap0_s0_clk_src 0x28014 16 4 6 q
branch 203 gcc_qupv3_wrap0_s1_clk 0x28140 0x62020 14 204 pv
root 204 gcc_qupv3_wrap0_s1_clk_src 0x28150 16 4 6 q
branch 205 gcc_qupv3_wrap0_s2_clk 0x2827c 0x62020 15 206 pv
div 206 gcc_qupv3_wrap0_s2_clk_src 0x2828c 0 4 196 p
branch 207 gcc_qupv3_wrap0_s3_clk 0x28290 0x62020 16 208 pv
div 208 gcc_qupv3_wrap0_s3_clk_src 0x282a0 0 4 198 p
branch 209 gcc_qupv3_wrap0_s4_clk 0x282a4 0x62020 17 210 pv
root 210 gcc_qupv3_wrap0_s4_clk_src 0x282b4 16 4 7 q
branch 211 gcc_qupv3_wrap0_s5_clk 0x283e0 0x62020 18 212 pv
root 212 gcc_qupv3_wrap0_s5_clk_src 0x283f0 16 4 7 q
branch 213 gcc_qupv3_wrap0_s6_clk 0x2851c 0x62020 19 214 pv
div 214 gcc_qupv3_wrap0_s6_clk_src 0x2852c 0 4 200 p
branch 215 gcc_qupv3_wrap0_s7_clk 0x28530 0x62020 20 216 pv
root 216 gcc_qupv3_wrap0_s7_clk_src 0x28540 16 4 7 q
branch 217 gcc_qupv3_wrap1_core_2x_clk 0xc5198 0x62018 14 - v
branch 218 gcc_qupv3_wrap1_core_clk 0xc5184 0x62018 13 - v
branch 219 gcc_qupv3_wrap1_qspi_s2_clk 0xb379c 0x62018 24 220 pv
root 220 gcc_qupv3_wrap1_qspi_s2_clk_src 0xb37a0 16 4 5 q
branch 221 gcc_qupv3_wrap1_qspi_s3_clk 0xb38cc 0x62018 25 222 pv
root 222 gcc_qupv3_wrap1_qspi_s3_clk_src 0xb38d0 16 4 5 q
branch 223 gcc_qupv3_wrap1_qspi_s6_clk 0xb3798 0x62018 23 224 pv
root 224 gcc_qupv3_wrap1_qspi_s6_clk_src 0xb366c 16 4 5 q
branch 225 gcc_qupv3_wrap1_s0_clk 0xb3004 0x62018 15 226 pv
root 226 gcc_qupv3_wrap1_s0_clk_src 0xb3014 16 4 6 q
branch 227 gcc_qupv3_wrap1_s1_clk 0xb3140 0x62018 16 228 pv
root 228 gcc_qupv3_wrap1_s1_clk_src 0xb3150 16 4 6 q
branch 229 gcc_qupv3_wrap1_s2_clk 0xb327c 0x62018 17 230 pv
div 230 gcc_qupv3_wrap1_s2_clk_src 0xb328c 0 4 220 p
branch 231 gcc_qupv3_wrap1_s3_clk 0xb3290 0x62018 18 232 pv
div 232 gcc_qupv3_wrap1_s3_clk_src 0xb32a0 0 4 222 p
branch 233 gcc_qupv3_wrap1_s4_clk 0xb32a4 0x62018 19 234 pv
root 234 gcc_qupv3_wrap1_s4_clk_src 0xb32b4 16 4 7 q
branch 235 gcc_qupv3_wrap1_s5_clk 0xb33e0 0x62018 20 236 pv
root 236 gcc_qupv3_wrap1_s5_clk_src 0xb33f0 16 4 7 q
branch 237 gcc_qupv3_wrap1_s6_clk 0xb351c 0x62018 21 238 pv
div 238 gcc_qupv3_wrap1_s6_clk_src 0xb352c 0 4 224 p
branch 239 gcc_qupv3_wrap1_s7_clk 0xb3530 0x62018 22 240 pv
root 240 gcc_qupv3_wrap1_s7_clk_src 0xb3540 16 4 7 q
branch 241 gcc_qupv3_wrap2_core_2x_clk 0xc52f0 0x62018 29 - v
branch 242 gcc_qupv3_wrap2_core_clk 0xc52dc 0x62018 28 - v
branch 243 gcc_qupv3_wrap2_qspi_s2_clk 0xb479c 0x62020 7 244 pv
root 244 gcc_qupv3_wrap2_qspi_s2_clk_src 0xb47a0 16 4 5 q
branch 245 gcc_qupv3_wrap2_qspi_s3_clk 0xb48cc 0x62020 8 246 pv
root 246 gcc_qupv3_wrap2_qspi_s3_clk_src 0xb48d0 16 4 5 q
branch 247 gcc_qupv3_wrap2_qspi_s6_clk 0xb4798 0x62020 6 248 pv
root 248 gcc_qupv3_wrap2_qspi_s6_clk_src 0xb466c 16 4 5 q
branch 249 gcc_qupv3_wrap2_s0_clk 0xb4004 0x62018 30 250 pv
root 250 gcc_qupv3_wrap2_s0_clk_src 0xb4014 16 4 6 q
branch 251 gcc_qupv3_wrap2_s1_clk 0xb4140 0x62018 31 252 pv
root 252 gcc_qupv3_wrap2_s1_clk_src 0xb4150 16 4 6 q
branch 253 gcc_qupv3_wrap2_s2_clk 0xb427c 0x62020 0 254 pv
div 254 gcc_qupv3_wrap2_s2_clk_src 0xb428c 0 4 244 p
branch 255 gcc_qupv3_wrap2_s3_clk 0xb4290 0x62020 1 256 pv
div 256 gcc_qupv3_wrap2_s3_clk_src 0xb42a0 0 4 246 p
branch 257 gcc_qupv3_wrap2_s4_clk 0xb42a4 0x62020 2 258 pv
root 258 gcc_qupv3_wrap2_s4_clk_src 0xb42b4 16 4 7 q
branch 259 gcc_qupv3_wrap2_s5_clk 0xb43e0 0x62020 3 260 pv
root 260 gcc_qupv3_wrap2_s5_clk_src 0xb43f0 16 4 7 q
branch 261 gcc_qupv3_wrap2_s6_clk 0xb451c 0x62020 4 262 pv
div 262 gcc_qupv3_wrap2_s6_clk_src 0xb452c 0 4 248 p
branch 263 gcc_qupv3_wrap2_s7_clk 0xb4530 0x62020 5 264 pv
root 264 gcc_qupv3_wrap2_s7_clk_src 0xb4540 16 4 7 q
branch 265 gcc_qupv3_wrap_0_m_ahb_clk 0xc542c 0x62020 9 - vg
branch 266 gcc_qupv3_wrap_0_s_ahb_clk 0xc5430 0x62020 10 - vg
branch 267 gcc_qupv3_wrap_1_m_ahb_clk 0xc517c 0x62018 11 - vg
branch 268 gcc_qupv3_wrap_1_s_ahb_clk 0xc5180 0x62018 12 - vg
branch 269 gcc_qupv3_wrap_2_m_ahb_clk 0xc52d4 0x62018 26 - vg
branch 270 gcc_qupv3_wrap_2_s_ahb_clk 0xc52d8 0x62018 27 - vg
branch 271 gcc_sdcc2_ahb_clk 0xb0014 0xb0014 0 - -
branch 272 gcc_sdcc2_apps_clk 0xb0004 0xb0004 0 273 p
root 273 gcc_sdcc2_apps_clk_src 0xb001c 8 5 8 f
branch 274 gcc_sdcc4_ahb_clk 0xdf014 0xdf014 0 - -
branch 275 gcc_sdcc4_apps_clk 0xdf004 0xdf004 0 276 p
root 276 gcc_sdcc4_apps_clk_src 0xdf01c 8 3 9 f
branch 277 gcc_ufs_phy_ahb_clk 0xba504 0xba504 0 - vg
branch 278 gcc_ufs_phy_axi_clk 0x7701c 0x7701c 0 279 pvg
root 279 gcc_ufs_phy_axi_clk_src 0x77038 8 6 10 -
branch 281 gcc_ufs_phy_ice_core_clk 0x77080 0x77080 0 282 pvgm
root 282 gcc_ufs_phy_ice_core_clk_src 0x77090 0 6 11 -
branch 284 gcc_ufs_phy_phy_aux_clk 0x770c0 0x770c0 0 285 pvg
root 285 gcc_ufs_phy_phy_aux_clk_src 0x770c4 0 7 1 -
branch 287 gcc_ufs_phy_rx_symbol_0_clk 0x77034 0x77034 0 288 pd
phy 288 gcc_ufs_phy_rx_symbol_0_clk_src 0x7706c i29 -
branch 289 gcc_ufs_phy_rx_symbol_1_clk 0x770dc 0x770dc 0 290 pd
phy 290 gcc_ufs_phy_rx_symbol_1_clk_src 0x770f0 i30 -
branch 291 gcc_ufs_phy_tx_symbol_0_clk 0x77030 0x77030 0 292 pd
phy 292 gcc_ufs_phy_tx_symbol_0_clk_src 0x7705c i31 -
branch 293 gcc_ufs_phy_unipro_core_clk 0x77070 0x77070 0 294 pvg
root 294 gcc_ufs_phy_unipro_core_clk_src 0x770a8 0 6 11 -
branch 296 gcc_usb20_master_clk 0xbc018 0xbc018 0 297 p
root 297 gcc_usb20_master_clk_src 0xbc030 8 8 12 -
branch 298 gcc_usb20_mock_utmi_clk 0xbc02c 0xbc02c 0 300 p
root 299 gcc_usb20_mock_utmi_clk_src 0xbc048 0 8 1 -
div 300 gcc_usb20_mock_utmi_postdiv_clk_src 0xbc174 0 4 299 p
branch 301 gcc_usb20_sleep_clk 0xbc028 0xbc028 0 - -
branch 302 gcc_usb30_mp_master_clk 0x9a024 0x9a024 0 303 p
root 303 gcc_usb30_mp_master_clk_src 0x9a03c 8 2 13 -
branch 304 gcc_usb30_mp_mock_utmi_clk 0x9a038 0x9a038 0 306 p
root 305 gcc_usb30_mp_mock_utmi_clk_src 0x9a054 0 2 1 -
div 306 gcc_usb30_mp_mock_utmi_postdiv_clk_src 0x9a06c 0 4 305 p
branch 307 gcc_usb30_mp_sleep_clk 0x9a034 0x9a034 0 - -
branch 308 gcc_usb30_prim_master_clk 0x3f030 0x3f030 0 309 p
root 309 gcc_usb30_prim_master_clk_src 0x3f04c 8 2 13 -
branch 310 gcc_usb30_prim_mock_utmi_clk 0x3f048 0x3f048 0 312 p
root 311 gcc_usb30_prim_mock_utmi_clk_src 0x3f064 0 2 1 -
div 312 gcc_usb30_prim_mock_utmi_postdiv_clk_src 0x3f07c 0 4 311 p
branch 313 gcc_usb30_prim_sleep_clk 0x3f044 0x3f044 0 - -
branch 314 gcc_usb30_sec_master_clk 0xe2024 0xe2024 0 315 p
root 315 gcc_usb30_sec_master_clk_src 0xe203c 8 2 13 -
branch 316 gcc_usb30_sec_mock_utmi_clk 0xe2038 0xe2038 0 318 p
root 317 gcc_usb30_sec_mock_utmi_clk_src 0xe2054 0 2 1 -
div 318 gcc_usb30_sec_mock_utmi_postdiv_clk_src 0xe206c 0 4 317 p
branch 319 gcc_usb30_sec_sleep_clk 0xe2034 0xe2034 0 - -
branch 320 gcc_usb30_tert_master_clk 0xe1024 0xe1024 0 321 p
root 321 gcc_usb30_tert_master_clk_src 0xe103c 8 2 13 -
branch 322 gcc_usb30_tert_mock_utmi_clk 0xe1038 0xe1038 0 324 p
root 323 gcc_usb30_tert_mock_utmi_clk_src 0xe1054 0 2 1 -
div 324 gcc_usb30_tert_mock_utmi_postdiv_clk_src 0xe106c 0 4 323 p
branch 325 gcc_usb30_tert_sleep_clk 0xe1034 0xe1034 0 - -
mux 326 gcc_usb34_prim_phy_pipe_clk_src 0x2b0b8 2 9 -
mux 327 gcc_usb34_sec_phy_pipe_clk_src 0x2d0c4 2 10 -
mux 328 gcc_usb34_tert_phy_pipe_clk_src 0xe00bc 2 11 -
branch 329 gcc_usb3_mp_phy_aux_clk 0x9a070 0x9a070 0 330 p
root 330 gcc_usb3_mp_phy_aux_clk_src 0x9a088 0 12 1 -
branch 331 gcc_usb3_mp_phy_com_aux_clk 0x9a074 0x9a074 0 330 p
branch 332 gcc_usb3_mp_phy_pipe_0_clk 0x9a078 0x9a078 0 333 ps
mux 333 gcc_usb3_mp_phy_pipe_0_clk_src 0x9a07c 2 13 -
branch 334 gcc_usb3_mp_phy_pipe_1_clk 0x9a080 0x9a080 0 335 ps
mux 335 gcc_usb3_mp_phy_pipe_1_clk_src 0x9a084 2 14 -
branch 336 gcc_usb3_prim_phy_aux_clk 0x3f080 0x3f080 0 337 p
root 337 gcc_usb3_prim_phy_aux_clk_src 0x3f090 0 12 1 -
branch 338 gcc_usb3_prim_phy_com_aux_clk 0x3f084 0x3f084 0 337 p
branch 339 gcc_usb3_prim_phy_pipe_clk 0x3f088 0x3f088 0 326 psg
mux 340 gcc_usb3_prim_phy_pipe_clk_src 0x3f08c 2 15 -
branch 341 gcc_usb3_sec_phy_aux_clk 0xe2070 0xe2070 0 342 p
root 342 gcc_usb3_sec_phy_aux_clk_src 0xe2080 0 12 1 -
branch 343 gcc_usb3_sec_phy_com_aux_clk 0xe2074 0xe2074 0 342 p
branch 344 gcc_usb3_sec_phy_pipe_clk 0xe2078 0xe2078 0 327 psg
mux 345 gcc_usb3_sec_phy_pipe_clk_src 0xe207c 2 16 -
branch 346 gcc_usb3_tert_phy_aux_clk 0xe1070 0xe1070 0 347 p
root 347 gcc_usb3_tert_phy_aux_clk_src 0xe1080 0 12 1 -
branch 348 gcc_usb3_tert_phy_com_aux_clk 0xe1074 0xe1074 0 347 p
branch 349 gcc_usb3_tert_phy_pipe_clk 0xe1078 0xe1078 0 328 psg
mux 350 gcc_usb3_tert_phy_pipe_clk_src 0xe107c 2 17 -
branch 351 gcc_usb4_0_cfg_ahb_clk 0xba450 0xba450 0 - vg
branch 352 gcc_usb4_0_dp0_clk 0x2b070 0x2b070 0 356 p
branch 353 gcc_usb4_0_dp1_clk 0x2b124 0x2b124 0 358 p
branch 354 gcc_usb4_0_master_clk 0x2b01c 0x2b01c 0 355 p
root 355 gcc_usb4_0_master_clk_src 0x2b02c 8 18 14 -
mux 356 gcc_usb4_0_phy_dp0_clk_src 0x2b080 2 19 -
mux 358 gcc_usb4_0_phy_dp1_clk_src 0x2b134 2 20 -
branch 360 gcc_usb4_0_phy_p2rr2p_pipe_clk 0x2b0f4 0x2b0f4 0 361 ps
mux 361 gcc_usb4_0_phy_p2rr2p_pipe_clk_src 0x2b0f0 2 21 -
branch 362 gcc_usb4_0_phy_pcie_pipe_clk 0x2b04c 0x62010 11 364 ps
root 363 gcc_usb4_0_phy_pcie_pipe_clk_src 0x2b104 0 22 15 -
mux 364 gcc_usb4_0_phy_pcie_pipe_mux_clk_src 0x2b120 1 23 -
branch 367 gcc_usb4_0_phy_rx0_clk 0x2b0c4 0x2b0c4 0 368 p
phy 368 gcc_usb4_0_phy_rx0_clk_src 0x2b0c0 i23 -
branch 369 gcc_usb4_0_phy_rx1_clk 0x2b0d8 0x2b0d8 0 370 p
phy 370 gcc_usb4_0_phy_rx1_clk_src 0x2b0d4 i24 -
mux 371 gcc_usb4_0_phy_sys_clk_src 0x2b100 2 24 -
branch 373 gcc_usb4_0_phy_usb_pipe_clk 0x2b0bc 0x2b0bc 0 326 psg
branch 374 gcc_usb4_0_sb_if_clk 0x2b048 0x2b048 0 375 p
root 375 gcc_usb4_0_sb_if_clk_src 0x2b0a0 0 7 1 -
branch 376 gcc_usb4_0_sys_clk 0x2b05c 0x2b05c 0 371 pm
branch 377 gcc_usb4_0_tmu_clk 0x2b09c 0x2b09c 0 378 pvg
root 378 gcc_usb4_0_tmu_clk_src 0x2b084 0 25 15 -
branch 379 gcc_usb4_0_uc_hrr_clk 0x2b06c 0x2b06c 0 371 p
branch 380 gcc_usb4_1_cfg_ahb_clk 0xba454 0xba454 0 - vg
branch 381 gcc_usb4_1_dp0_clk 0x2d07c 0x2d07c 0 385 p
branch 382 gcc_usb4_1_dp1_clk 0x2d144 0x2d144 0 387 p
branch 383 gcc_usb4_1_master_clk 0x2d01c 0x2d01c 0 384 p
root 384 gcc_usb4_1_master_clk_src 0x2d02c 8 18 14 -
mux 385 gcc_usb4_1_phy_dp0_clk_src 0x2d08c 2 26 -
mux 387 gcc_usb4_1_phy_dp1_clk_src 0x2d154 2 27 -
branch 389 gcc_usb4_1_phy_p2rr2p_pipe_clk 0x2d118 0x2d118 0 390 ps
mux 390 gcc_usb4_1_phy_p2rr2p_pipe_clk_src 0x2d114 2 28 -
branch 391 gcc_usb4_1_phy_pcie_pipe_clk 0x2d04c 0x62010 12 393 ps
root 392 gcc_usb4_1_phy_pcie_pipe_clk_src 0x2d128 0 29 16 -
mux 393 gcc_usb4_1_phy_pcie_pipe_mux_clk_src 0x2d140 1 30 -
root 396 gcc_usb4_1_phy_pll_pipe_clk_src 0x2d0c8 0 31 17 -
branch 397 gcc_usb4_1_phy_rx0_clk 0x2d0e8 0x2d0e8 0 398 p
phy 398 gcc_usb4_1_phy_rx0_clk_src 0x2d0e4 i25 -
branch 399 gcc_usb4_1_phy_rx1_clk 0x2d0fc 0x2d0fc 0 400 p
phy 400 gcc_usb4_1_phy_rx1_clk_src 0x2d0f8 i26 -
mux 401 gcc_usb4_1_phy_sys_clk_src 0x2d124 2 32 -
branch 403 gcc_usb4_1_phy_usb_pipe_clk 0x2d0e0 0x2d0e0 0 327 psg
branch 404 gcc_usb4_1_sb_if_clk 0x2d048 0x2d048 0 405 p
root 405 gcc_usb4_1_sb_if_clk_src 0x2d0ac 0 7 1 -
branch 406 gcc_usb4_1_sys_clk 0x2d05c 0x2d05c 0 401 p
branch 407 gcc_usb4_1_tmu_clk 0x2d0a8 0x2d0a8 0 408 pvg
root 408 gcc_usb4_1_tmu_clk_src 0x2d090 0 25 15 -
branch 409 gcc_usb4_1_uc_hrr_clk 0x2d06c 0x2d06c 0 401 pm
branch 410 gcc_usb4_2_cfg_ahb_clk 0xba458 0xba458 0 - vg
branch 411 gcc_usb4_2_dp0_clk 0xe0070 0xe0070 0 415 p
branch 412 gcc_usb4_2_dp1_clk 0xe0128 0xe0128 0 417 p
branch 413 gcc_usb4_2_master_clk 0xe001c 0xe001c 0 414 p
root 414 gcc_usb4_2_master_clk_src 0xe002c 8 18 14 -
mux 415 gcc_usb4_2_phy_dp0_clk_src 0xe0084 2 33 -
mux 417 gcc_usb4_2_phy_dp1_clk_src 0xe013c 2 34 -
branch 419 gcc_usb4_2_phy_p2rr2p_pipe_clk 0xe00f8 0xe00f8 0 420 ps
mux 420 gcc_usb4_2_phy_p2rr2p_pipe_clk_src 0xe00f4 2 35 -
branch 421 gcc_usb4_2_phy_pcie_pipe_clk 0xe004c 0x62010 13 423 ps
root 422 gcc_usb4_2_phy_pcie_pipe_clk_src 0xe0108 0 29 15 -
mux 423 gcc_usb4_2_phy_pcie_pipe_mux_clk_src 0xe0124 1 36 -
branch 426 gcc_usb4_2_phy_rx0_clk 0xe00c8 0xe00c8 0 427 p
phy 427 gcc_usb4_2_phy_rx0_clk_src 0xe00c4 i27 -
branch 428 gcc_usb4_2_phy_rx1_clk 0xe00dc 0xe00dc 0 429 p
phy 429 gcc_usb4_2_phy_rx1_clk_src 0xe00d8 i28 -
mux 430 gcc_usb4_2_phy_sys_clk_src 0xe0104 2 37 -
branch 432 gcc_usb4_2_phy_usb_pipe_clk 0xe00c0 0xe00c0 0 328 psg
branch 433 gcc_usb4_2_sb_if_clk 0xe0048 0xe0048 0 434 p
root 434 gcc_usb4_2_sb_if_clk_src 0xe00a4 0 7 1 -
branch 435 gcc_usb4_2_sys_clk 0xe005c 0xe005c 0 430 pm
branch 436 gcc_usb4_2_tmu_clk 0xe00a0 0xe00a0 0 437 pvg
root 437 gcc_usb4_2_tmu_clk_src 0xe0088 0 25 15 -
branch 438 gcc_usb4_2_uc_hrr_clk 0xe006c 0xe006c 0 430 p
branch 439 gcc_video_ahb_clk 0x32004 0x32004 0 - ks
branch 440 gcc_video_axi0_clk 0x3201c 0x3201c 0 - sg
branch 441 gcc_video_axi0c_clk 0x32030 0x32030 0 - sg
branch 442 gcc_video_axi1_clk 0x32044 0x32044 0 - sg
branch 443 gcc_video_xo_clk 0x32058 0x32058 0 - ks
reset 0 0x9b028 0 -
reset 1 0x26000 0 -
reset 2 0x27000 0 -
reset 3 0x9b000 0 -
reset 4 0x71000 0 -
reset 5 0xbc2d0 0 -
reset 6 0xbc2dc 0 -
reset 7 0xbc2d8 0 -
reset 8 0xbc2e0 0 -
reset 9 0xc8000 0 -
reset 10 0x7f018 0 -
reset 11 0x7f024 0 -
reset 12 0x7f020 0 -
reset 13 0x7f028 0 -
reset 14 0x2e000 0 -
reset 15 0x281d0 0 -
reset 16 0x281dc 0 -
reset 17 0x281d8 0 -
reset 18 0x281e0 0 -
reset 19 0xc0000 0 -
reset 20 0xdc000 0 -
reset 21 0x7b0a0 0 -
reset 22 0x7b0ac 0 -
reset 23 0x6c000 0 -
reset 24 0x7b0b0 0 -
reset 25 0x94000 0 -
reset 26 0x7a0c0 0 -
reset 27 0x7a0cc 0 -
reset 28 0x75000 0 -
reset 29 0x7a0c8 0 -
reset 30 0x88000 0 -
reset 31 0x980c0 0 -
reset 32 0x980cc 0 -
reset 33 0xd3000 0 -
reset 34 0x980d0 0 -
reset 35 0xc3000 0 -
reset 36 0x850c0 0 -
reset 37 0x850cc 0 -
reset 38 0xd2000 0 -
reset 39 0x850d0 0 -
reset 40 0x8a000 0 -
reset 41 0x3a0b0 0 -
reset 42 0x3a0bc 0 -
reset 43 0xd4000 0 -
reset 44 0x3a0c0 0 -
reset 45 0xba294 0 -
reset 46 0x6f000 0 -
reset 47 0x7f00c 0 -
reset 48 0x7f010 0 -
reset 49 0xb8000 0 -
reset 50 0x33000 0 -
reset 51 0x28000 0 -
reset 52 0xb3000 0 -
reset 53 0xb4000 0 -
reset 54 0xe7000 0 x
reset 55 0xca000 0 -
reset 56 0xe6000 0 -
reset 57 0xad024 0 -
reset 58 0xae000 0 -
reset 59 0xc9000 0 -
reset 60 0xe9000 0 -
reset 61 0xb0000 0 -
reset 62 0xdf000 0 -
reset 63 0x281e4 0 -
reset 64 0x77004 0 -
reset 65 0xbc000 0 -
reset 66 0x9a00c 0 -
reset 67 0x3f018 0 -
reset 68 0xe200c 0 -
reset 69 0xe100c 0 -
reset 70 0x54008 0 -
reset 71 0x54028 0 -
reset 72 0xdb000 0 -
reset 73 0x2c000 0 -
reset 74 0xbe000 0 -
reset 75 0x54000 0 -
reset 76 0x54020 0 -
reset 77 0xdb004 0 -
reset 78 0x2c004 0 -
reset 79 0xbe004 0 -
reset 80 0x54004 0 -
reset 81 0x54024 0 -
reset 82 0x2b004 0 -
reset 83 0xdb010 0 -
reset 84 0x2d004 0 -
reset 85 0xe0004 0 -
reset 86 0xdb020 0 -
reset 87 0x2c020 0 -
reset 88 0xbe020 0 -
reset 89 0x3201c 2 -
reset 90 0x32044 2 -
reset 91 0x32000 0 -
reset 92 0x32030 2 -
reset 93 0x600c0 0 -
reset 94 0x600c0 1 -
reset 95 0x600c0 2 -
reset 96 0x600c0 3 -
reset 97 0x600c0 4 -
reset 98 0x600c0 5 -
reset 99 0x600c0 6 -
reset 100 0x600c0 7 -
reset 101 0x600c0 8 -
reset 102 0x600c0 9 -
reset 103 0x600c0 10 -
reset 104 0x600c0 11 -
reset 105 0x600ac 0 -
reset 106 0x600ac 1 -
reset 107 0x600ac 2 -
reset 108 0x600ac 3 -
reset 109 0x600ac 4 -
reset 110 0x600ac 5 -
reset 111 0x600ac 6 -
reset 112 0x600ac 7 -
reset 113 0x600ac 8 -
reset 114 0x600ac 9 -
reset 115 0x600ac 10 -
reset 116 0x600ac 11 -
reset 117 0x600c4 0 -
reset 118 0x600c4 1 -
reset 119 0x600c4 2 -
reset 120 0x600c4 3 -
reset 121 0x600c4 4 -
reset 122 0x600c4 5 -
reset 123 0x600c4 6 -
reset 124 0x600c4 7 -
reset 125 0x600c4 8 -
reset 126 0x600c4 9 -
reset 127 0x600c4 10 -
reset 128 0x600c4 11 -
domain 0 gcc_pcie_0_tunnel_gdsc 0xc8004 0xc8004 0x6214c 2 0x22f - cfv
domain 1 gcc_pcie_1_tunnel_gdsc 0x2e004 0x2e004 0x6214c 1 0x22f - cfv
domain 2 gcc_pcie_2_tunnel_gdsc 0xc0004 0xc0004 0x6214c 3 0x22f - cfv
domain 3 gcc_pcie_3a_gdsc 0xdc004 0xdc004 0x6214c 4 0x22f - cfv
domain 4 gcc_pcie_3a_phy_gdsc 0x6c004 0x6c004 0x6214c 5 0x222 - cfv
domain 5 gcc_pcie_3b_gdsc 0x94004 0x94004 0x6214c 6 0x22f - cfv
domain 6 gcc_pcie_3b_phy_gdsc 0x75004 0x75004 0x6214c 7 0x222 - cfv
domain 7 gcc_pcie_4_gdsc 0x88004 0x88004 0x6214c 10 0x22f - cfv
domain 8 gcc_pcie_4_phy_gdsc 0xd3004 0xd3004 0x6214c 11 0x222 - cfv
domain 9 gcc_pcie_5_gdsc 0xc3004 0xc3004 0x6214c 8 0x22f - cfv
domain 10 gcc_pcie_5_phy_gdsc 0xd2004 0xd2004 0x6214c 9 0x222 - cfv
domain 11 gcc_pcie_6_gdsc 0x8a004 0x8a004 0x6214c 12 0x22f - cfv
domain 12 gcc_pcie_6_phy_gdsc 0xd4004 0xd4004 0x6214c 13 0x222 - cfv
domain 13 gcc_ufs_phy_gdsc 0x77008 0x77008 0x77008 0 0x22f - cf
domain 14 gcc_usb20_prim_gdsc 0xbc004 0xbc004 0xbc004 0 0x22f - cfr
domain 15 gcc_usb30_mp_gdsc 0x9a010 0x9a010 0x9a010 0 0x22f - cfr
domain 16 gcc_usb30_prim_gdsc 0x3f01c 0x3f01c 0x3f01c 0 0x22f - cfr
domain 17 gcc_usb30_sec_gdsc 0xe2010 0xe2010 0xe2010 0 0x22f - cfr
domain 18 gcc_usb30_tert_gdsc 0xe1010 0xe1010 0xe1010 0 0x22f - cfr
domain 19 gcc_usb3_mp_ss0_phy_gdsc 0x5400c 0x5400c 0x5400c 0 0x222 - cfr
domain 20 gcc_usb3_mp_ss1_phy_gdsc 0x5402c 0x5402c 0x5402c 0 0x222 - cfr
domain 21 gcc_usb4_0_gdsc 0x2b008 0x2b008 0x2b008 0 0x22f - cf
domain 22 gcc_usb4_1_gdsc 0x2d008 0x2d008 0x2d008 0 0x22f - cf
domain 23 gcc_usb4_2_gdsc 0xe0008 0xe0008 0xe0008 0 0x22f - cf
domain 24 gcc_usb_0_phy_gdsc 0xdb024 0xdb024 0xdb024 0 0x222 - cfr
domain 25 gcc_usb_1_phy_gdsc 0x2c024 0x2c024 0x2c024 0 0x222 - cfr
domain 26 gcc_usb_2_phy_gdsc 0xbe024 0xbe024 0xbe024 0 0x222 - cfr
""")
    }
}
