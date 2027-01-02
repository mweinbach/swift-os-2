/// Pull settings in the encoding the pin controller uses.
public enum GlymurPinBias: UInt8 { case none = 0, down = 1, hold = 2, up = 3 }

/// Pin functions of the Snapdragon X2 Elite top-level pin controller.
public enum GlymurPins {
    public static var count: UInt32 { 250 }
    public static var islandFunction: UInt32 { 11 }
    public static var compatible: StaticString { "qcom,glymur-tlmm" }

    /// The number in a name such as "gpio67".
    public static func pin(named name: UnsafeRawBufferPointer) -> UInt32? {
        guard Bytes.hasPrefix(name, "gpio"), name.count > 4, name.count <= 7,
              let n = ClockText.parse(Bytes.rest(name, from: 4)), n < UInt64(count) else { return nil }
        return UInt32(n)
    }

    static func row(_ pin: UInt32) -> ClockText? {
        guard pin < count else { return nil }
        var t = ClockText(Bytes.view(table))
        var i: UInt32 = 0
        while t.nextLine() {
            if i == pin { _ = t.word(); return t }
            i += 1
        }
        return nil
    }

    /// The mux index that selects `function` on `pin`.
    public static func function(pin: UInt32, named function: UnsafeRawBufferPointer) -> UInt32? {
        guard var t = row(pin), function.count > 0, !ClockText.isDash(function) else { return nil }
        if Bytes.equal(function, "gpio") { return 0 }
        var i: UInt32 = 1
        while !t.done {
            if Bytes.equal(t.word(), function) { return i }
            i += 1
        }
        return nil
    }
    public static func function(pin: UInt32, named function: StaticString) -> UInt32? {
        self.function(pin: pin, named: Bytes.view(function))
    }

    public static func functionName(pin: UInt32, index: UInt32) -> UnsafeRawBufferPointer? {
        guard var t = row(pin) else { return nil }
        if index == 0 { return Bytes.view("gpio") }
        var i: UInt32 = 1
        while !t.done {
            let w = t.word()
            if i == index { return ClockText.isDash(w) ? nil : w }
            i += 1
        }
        return nil
    }

    /// The power domain controller line that carries this pin's wake interrupt.
    public static func wakeLine(pin: UInt32) -> UInt32? {
        var i = 0
        while i < wake.count {
            if UInt32(wake[i] >> 8) == pin { return UInt32(wake[i] & 0xff) }
            i += 1
        }
        return nil
    }

    static let wake: [85 of UInt16] = [
        0x0074, 0x0272, 0x0373, 0x04af, 0x05b0, 0x076f, 0x0b81, 0x0d82, 0x0f70, 0x1371,
        0x17bb, 0x1bbc, 0x1c79, 0x1d7a, 0x1e88, 0x1fcb, 0x20bd, 0x22ae, 0x23be, 0x24bf,
        0x277c, 0x2bc0, 0x2fc1, 0x337b, 0x3585, 0x377d, 0x3b83, 0x4086, 0x4196, 0x42ba,
        0x4384, 0x44c3, 0x4787, 0x4bc4, 0x4fc5, 0x53c6, 0x54b5, 0x55c7, 0x57c8, 0x5bc9,
        0x5cb6, 0x5db7, 0x5eb8, 0x5fb9, 0x62ca, 0x699d, 0x7180, 0x7975, 0x7b76, 0x7d77,
        0x8178, 0x837e, 0x84a0, 0x85c2, 0x867f, 0x8d89, 0x8f9f, 0x908a, 0x918b, 0x938c,
        0x948d, 0x9692, 0x9793, 0x9994, 0x9a90, 0x9c95, 0x9d97, 0xa38e, 0xac8f, 0xb591,
        0xc1a1, 0xc498, 0xcbb1, 0xd0b2, 0xd7a2, 0xd999, 0xdc9a, 0xdd9b, 0xe4b3, 0xe6b4,
        0xe8ce, 0xeaac, 0xebad, 0xf29e, 0xf49c,
    ]

    // Pin number, then the functions for mux indices 1 and up.
    static var table: StaticString { """
0 qup0_se0 ibi_i3c
1 qup0_se0 ibi_i3c
2 qup0_se0
3 qup0_se0
4 qup0_se1 qup0_se6 ibi_i3c
5 qup0_se1 qup0_se6 ibi_i3c
6 qup0_se1 qup0_se6 i2c0_s_sda phase_flag
7 qup0_se1 qup0_se6 i2c0_s_scl phase_flag
8 qup0_se2 phase_flag
9 qup0_se2 phase_flag
10 qup0_se2 phase_flag
11 qup0_se2 phase_flag
12 qup0_se3 qup0_se7 phase_flag
13 qup0_se3 qup0_se7 phase_flag
14 qup0_se3 qup0_se7 phase_flag
15 qup0_se3 qup0_se7 phase_flag
16 qup0_se4 phase_flag
17 qup0_se4 qup0_se2 phase_flag
18 qup0_se4 qup0_se2 phase_flag - qdss_cti
19 qup0_se4 qup0_se2 phase_flag - qdss_cti
20 qup0_se5 - phase_flag
21 qup0_se5 qup0_se3 - phase_flag
22 qup0_se5 qup0_se3 - phase_flag
23 qup0_se5 qup0_se3 phase_flag - qdss_cti
24 phase_flag
25 phase_flag
26 phase_flag
27 phase_flag - qdss_cti
28 pll_bist_sync tsense_pwm
29 tsense_pwm
30 tsense_pwm
31 tsense_pwm
32 qup1_se0 ibi_i3c
33 qup1_se0 ibi_i3c qup1_se3
34 qup1_se0 qup1_se3 tsense_pwm
35 qup1_se0 qup1_se3 pll_clk_aux
36 qup1_se1 ibi_i3c
37 qup1_se1 ibi_i3c
38 qup1_se1 atest_usb ddr_pxi vsense_trigger_mirnat
39 qup1_se1 sys_throttle - atest_usb ddr_pxi
40 qup1_se2 qup3_se1 - atest_usb ddr_pxi
41 qup1_se2 qup3_se1 qup3_se0 atest_usb ddr_pxi
42 qup1_se2 qup3_se1 qup0_se1 atest_usb ddr_pxi
43 qup1_se2 qup3_se1 - atest_usb ddr_pxi
44 qup1_se3 - atest_usb ddr_pxi
45 qup1_se3 cmu_rng - atest_usb ddr_pxi
46 qup1_se3 cmu_rng - atest_usb ddr_pxi
47 qup1_se3 cmu_rng - atest_usb ddr_pxi
48 qup1_se4 qup3_se1 cmu_rng - atest_usb ddr_pxi
49 qup1_se4 qup1_se2 qup3_se1 - atest_usb ddr_pxi
50 qup1_se4 qup1_se2 qup3_se1 - atest_usb ddr_pxi
51 qup1_se4 qup1_se2 qup3_se1 dbg_out_clk atest_usb ddr_pxi
52 qup1_se5 qup1_se7 jitter_bist atest_usb ddr_pxi
53 qup1_se5 qup1_se7 gp_mn atest_usb ddr_pxi
54 qup1_se5 qup1_se7 ddr_bist_start atest_usb ddr_pxi
55 qup1_se5 qup1_se7 ddr_bist_stop atest_usb ddr_pxi
56 qup1_se6 ddr_bist_fail
57 qup1_se6 ddr_bist_complete
58 qup1_se6
59 qup1_se6
60 aoss_cti
61 aoss_cti
62 aoss_cti
63 aoss_cti
64 qup2_se0 ibi_i3c gcc_gp2
65 qup2_se0 qup2_se3 ibi_i3c atest_usb ddr_pxi
66 qup2_se0 qup2_se3 atest_usb ddr_pxi
67 qup2_se0 qup2_se3
68 qup2_se1 ibi_i3c
69 qup2_se1 ibi_i3c
70 qup2_se1
71 qup2_se1 gcc_gp1
72 qup2_se2 gcc_gp1 atest_usb ddr_pxi
73 qup2_se2 gcc_gp2 atest_usb ddr_pxi
74 qup2_se2 gcc_gp3
75 qup2_se2
76 qup2_se3 phase_flag
77 qup2_se3 phase_flag
78 qup2_se3 phase_flag
79 qup2_se3
80 qup2_se4 qup2_se7 atest_usb ddr_pxi
81 qup2_se4 qup2_se2 qup2_se7 atest_usb ddr_pxi
82 qup2_se4 qup2_se2 qup2_se7 gcc_gp3
83 qup2_se4 qup2_se2 qup2_se7
84 qup2_se5
85 qup2_se5
86 qup2_se5
87 qup2_se5
88 qup2_se6
89 qup2_se6
90 qup2_se6
91 qup2_se6
92 tmess_prng
93 tmess_prng
94 sys_throttle tmess_prng
95 tmess_prng
96 cam_mclk qdss_gpio
97 cam_mclk qdss_gpio
98 cam_mclk mdp_vsync_p usb0_tmu usb1_tmu usb2_tmu
99 cam_mclk qdss_gpio
100 cam_asc_mclk4 qdss_gpio
101 cci_i2c_sda qdss_gpio
102 cci_i2c_scl qdss_gpio
103 cci_i2c_sda qdss_gpio
104 cci_i2c_scl qdss_gpio
105 cci_i2c_sda mdp_vsync_s usb1_dbg
106 cci_i2c_scl mdp_vsync_e usb1_dbg
107 qdss_gpio
108 qdss_gpio
109 cci_timer mdp_vsync_out qdss_gpio
110 cci_timer mdp_vsync_out qdss_gpio
111 cci_timer cci_async_in mdp_vsync_out qdss_gpio
112 cci_timer cci_async_in mdp_vsync_out qdss_gpio
113 cci_timer cci_async_in mdp_vsync_out qdss_gpio
114 mdp_vsync_out mdp_vsync_out
115 mdp_vsync_out mdp_vsync_out edp1_lcd
116
117
118 host2wlan_sol
119 edp0_hot edp1_lcd
120 edp0_lcd
121 usb0_phy_ps
122 usb0_dp
123 usb1_phy_ps
124 usb1_dp
125 usb2_phy_ps
126 usb2_dp
127 qspi0 sdc4_clk qup3_se0
128 qspi0 sdc4_data qup3_se0
129 qspi0 sdc4_data qup3_se0
130 qspi0 sdc4_data qup3_se0
131 qspi0 sdc4_data qup3_se0
132 qspi0 sdc4_cmd qup3_se0
133 qspi0 tb_trig_sdc4 qup3_se0
134 audio_ext_mclk0
135 i2s0_sck
136 i2s0_data
137 i2s0_data tb_trig_sdc2
138 i2s0_ws tsense_pwm
139 i2s1_sck tsense_pwm
140 i2s1_data tsense_pwm
141 i2s1_ws tsense_therm
142 i2s1_data audio_ext_mclk1 audio_ref_clk
143 pcie3a_rst_n
144 pcie3a_clk
145
146
147 pcie4_clk_req_n
148
149 qdss_gpio
150 pcie6_clk_req_n
151 qdss_gpio
152 qdss_gpio
153 pcie5_clk_req_n
154
155
156 pcie3b_clk
157
158
159
160 resout_gpio_n
161 qdss_cti
162 sd_write_protect qdss_cti
163 usb0_sbrx prng_rosc phase_flag - atest_char
164 usb0_sbtx prng_rosc phase_flag - atest_char
165 usb0_sbtx
166
167
168 eusb_ac_en
169 eusb_ac_en
170
171
172 usb1_sbrx phase_flag - atest_char
173 usb1_sbtx cri_trng phase_flag
174 usb1_sbtx
175
176
177 eusb_ac_en
178 eusb_ac_en
179
180
181 usb2_sbrx
182 usb2_sbtx
183 usb2_sbtx
184 phase_flag - atest_char
185
186 eusb_ac_en prng_rosc phase_flag
187 eusb_ac_en
188 prng_rosc phase_flag - atest_char
189
190
191
192 - - - - - - - - - - egpio
193 - - - - - - - - - - egpio
194 - - - - - - - - - - egpio
195 - - - - - - - - - - egpio
196 - - - - - - - - - - egpio
197 - - - - - - - - - - egpio
198 - - - - - - - - - - egpio
199 - - - - - - - - - - egpio
200 - - - - - - - - - - egpio
201 - - - - - - - - - - egpio
202 - - - - - - - - - - egpio
203 - - - - - - - - - - egpio
204 - - - - - - - - - - egpio
205 - - - - - - - - - - egpio
206 - - - - - - - - - - egpio
207 - - - - - - - - - - egpio
208 - - - - - - - - - - egpio
209 - - - - - - - - - - egpio
210 - - - - - - - - - - egpio
211 - - - - - - - - - - egpio
212 - - - - - - - - - - egpio
213 - - - - - - - - - - egpio
214 wcn_sw_ctrl - - - - - - - - - egpio
215 - qdss_cti - - - - - - - - egpio
216 - - - - - - - - - - egpio
217 - qdss_cti - - - - - - - - egpio
218 - - - - - - - - - - egpio
219 - qdss_gpio - - - - - - - - egpio
220 - qdss_gpio - - - - - - - - egpio
221 wcn_sw - qdss_gpio - - - - - - - egpio
222 - qdss_gpio - - - - - - - - egpio
223 - qdss_gpio - - - - - - - - egpio
224 - qdss_gpio - - - - - - - - egpio
225 - qdss_gpio - - - - - - - - egpio
226 - qdss_gpio - - - - - - - - egpio
227 - qdss_gpio - - - - - - - - egpio
228 - qdss_gpio - - - - - - - - egpio
229 - - - - - - - - - - egpio
230 - - - - - - - - - - egpio
231 qdss_gpio - - - - - - - - - egpio
232 qdss_gpio - - - - - - - - - egpio
233 qdss_gpio - - - - - - - - - egpio
234 qdss_gpio - - - - - - - - - egpio
235 asc_cci qdss_gpio - - - - - - - - egpio
236 asc_cci qdss_gpio - - - - - - - - egpio
237 qdss_gpio - - - - - - - - - egpio
238 qdss_gpio - - - - - - - - - egpio
239 - - - - - - - - - - egpio
240 - - - - - - - - - - egpio
241 - - - - - - - - - - egpio
242 - - - - - - - - - - egpio
243 - - - - - - - - - - egpio
244 - - - - - - - - - - egpio
245 smb_acok_n
246
247 qup3_se0
248 pmc_uva_n
249 pmc_oca_n
""" }
}

extension TLMM {
    public static func glymur(regs: Regs, reserved: UnsafeRawBufferPointer,
                              interruptStorage: UnsafeMutableBufferPointer<UInt16> = UnsafeMutableBufferPointer(start: nil, count: 0)) -> TLMM? {
        let lines = min(GlymurPins.count, UInt32(min(regs.apertureByteCount / 0x1000, 1024)))
        return TLMM(regs: regs, lines: lines, reserved: reserved, interruptStorage: interruptStorage)
    }

    /// Configures a Glymur pin by the names firmware uses. An empty
    /// function keeps the current one.
    public mutating func applyGlymur(pin name: UnsafeRawBufferPointer, function: UnsafeRawBufferPointer = Bytes.empty,
                                     bias: GlymurPinBias? = nil, milliamps: UInt8? = nil,
                                     output: Bool? = nil, input: Bool = false) -> DriverStatus {
        if let pin = GlymurPins.pin(named: name) {
            var f: UInt32?
            if function.count > 0 {
                guard let i = GlymurPins.function(pin: pin, named: function) else { return .invalidArgument }
                f = i
            }
            return apply(pin: pin, function: f, bias: bias, milliamps: milliamps, output: output, input: input)
        }
        // The card slot pads share one register and have no mux.
        let pull: UInt32, drive: UInt32
        if Bytes.equal(name, "sdc2_clk") { pull = 14; drive = 6 }
        else if Bytes.equal(name, "sdc2_cmd") { pull = 11; drive = 3 }
        else if Bytes.equal(name, "sdc2_data") { pull = 9; drive = 0 }
        else { return .invalidArgument }
        guard regs.apertureByteCount >= 0xff004 else { return .unsupported }
        var clear: UInt32 = 0, set: UInt32 = 0
        if let b = bias { clear |= 3 << pull; set |= UInt32(b.rawValue) << pull }
        if let m = milliamps {
            guard m >= 2, m <= 16, m % 2 == 0 else { return .invalidArgument }
            clear |= 7 << drive; set |= UInt32(m / 2 - 1) << drive
        }
        regs.modify32(0xff000, clear: clear, set: set)
        return .success
    }
}
