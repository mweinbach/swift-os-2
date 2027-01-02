import SwiftOSDriverCore
import SwiftOSFirmware

// MARK: - Device tree builder

/// Compiles a small subset of device tree source into a flattened blob.
/// The text is the body of the root node. `label:` gives a node a phandle
/// and `&label` refers to it. Properties of a node precede its children.
struct TreeSource {
    var structure: [UInt8] = []
    var strings: [UInt8] = []
    var names: [String: Int] = [:]
    var labels: [String: Int] = [:]
    var tokens: [String] = []
    var at = 0

    init() {}

    init(_ source: String) {
        tokenize(Array(source))
        // Descending handles, so lookup has to sort them.
        for t in tokens where t.hasSuffix(":") { labels[String(t.dropLast())] = 0x400 - labels.count * 3 }
        begin("")
        body()
        end()
    }

    mutating func tokenize(_ c: [Character]) {
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch.isWhitespace { i += 1; continue }
            if ch == "\"" {
                var e = i + 1
                while c[e] != "\"" { e += 1 }
                tokens.append(String(c[i...e])); i = e + 1
            } else if "{}=;<>[]".contains(ch) {
                tokens.append(String(ch)); i += 1
            } else {
                var e = i
                while e < c.count && !c[e].isWhitespace && !"{}=;<>[]\"".contains(c[e]) { e += 1 }
                tokens.append(String(c[i..<e])); i = e
            }
        }
    }

    mutating func take() -> String { at += 1; return tokens[at - 1] }

    mutating func body() {
        var label: String?
        while at < tokens.count {
            let t = take()
            if t == "}" { return }
            if t == ";" { continue }
            if t.hasSuffix(":") { label = String(t.dropLast()); continue }
            switch take() {
            case "{":
                begin(t)
                if let l = label { property("phandle", be32(labels[l]!)) }
                label = nil
                body()
                end()
            case ";": property(t, [])
            case "=":
                var v: [UInt8] = []
                var x = take()
                while x != ";" {
                    if x.hasPrefix("\"") { v += Array(x.dropFirst().dropLast().utf8) + [0] }
                    else if x == "<" {
                        var y = take()
                        while y != ">" { v += be32(cell(y)); y = take() }
                    } else if x == "[" {
                        var y = take()
                        while y != "]" { v.append(UInt8(y, radix: 16)!); y = take() }
                    }
                    x = take()
                }
                property(t, v)
            default: fatalError("bad tree source near \(t)")
            }
        }
    }

    func cell(_ s: String) -> Int {
        if s.hasPrefix("&") {
            guard let h = labels[String(s.dropFirst())] else { fatalError("no label \(s)") }
            return h
        }
        let v = s.hasPrefix("0x") ? Int(s.dropFirst(2), radix: 16) : Int(s)
        guard let v else { fatalError("bad cell \(s)") }
        return v & 0xffff_ffff
    }

    mutating func pad() { while structure.count % 4 != 0 { structure.append(0) } }
    mutating func token(_ v: Int...) { for x in v { structure += be32(x) } }
    mutating func begin(_ n: String) { token(1); structure += Array(n.utf8) + [0]; pad() }
    mutating func end() { token(2) }
    mutating func property(_ n: String, _ v: [UInt8]) {
        if names[n] == nil { names[n] = strings.count; strings += Array(n.utf8) + [0] }
        token(3, v.count, names[n]!)
        structure += v
        pad()
    }

    var blob: [UInt8] {
        let s = structure + be32(9), total = 56 + s.count + strings.count
        let header = [0xd00d_feed, total, 56, 56 + s.count, 40, 17, 16, 0, strings.count, s.count]
        return header.flatMap { be32($0) } + [UInt8](repeating: 0, count: 16) + s + strings
    }
}

func tree(_ blob: [UInt8]) -> DeviceTreeInventory { DeviceTreeInventory(keep(blob))! }

func index(_ source: String) -> DeviceTreeIndex {
    var a = arena()
    return DeviceTreeIndex(tree(TreeSource(source).blob), arena: &a)!
}

func discover(_ source: String) -> (Machine, DeviceTreeIndex) {
    var a = arena(DeviceTreeMachine.suggestedBytes)
    return DeviceTreeMachine.discover(tree(TreeSource(source).blob), arena: &a)!
}

func text(_ g: GraphText) -> String { string(g.bytes) }
func text(_ s: StaticString) -> String { string(Bytes.view(s)) }
func items<T>(_ l: FixedList<T>) -> [T] { (0..<l.count).map { l[$0] } }
func mmio(_ base: UInt64, _ length: UInt64) -> MMIORange { MMIORange(base: base, length: length) }

extension DeviceTreeIndex {
    func path(_ p: String) -> Int {
        var n = 0
        for part in p.split(separator: "/") {
            var found: Int?
            forEachChild(n) { if String(decoding: name($0), as: UTF8.self) == part { found = $0 } }
            guard let found else { fatalError("no node \(p)") }
            n = found
        }
        return n
    }
}

extension Machine {
    func device(_ node: String) -> Int {
        guard let d = graph.devices.firstIndex({ text($0.nodeName) == node }) else { fatalError("no device \(node)") }
        return d
    }
    func device(at base: UInt64) -> Int {
        guard let d = graph.devices.firstIndex({ $0.descriptor.registers.base == base }) else { fatalError("no device at \(base)") }
        return d
    }
    func order(_ d: Int) -> Int { graph.order.firstIndex { Int($0) == d }! }
    var summary: String { rendered { write(to: &$0) } }
}

// MARK: - A synthetic Snapdragon laptop

let rootCells = "#address-cells = <2>; #size-cells = <2>;"

func reg(_ base: Int, _ length: Int = 0x1000) -> String { "reg = <0 \(base) 0 \(length)>;" }
func cpu(_ i: Int, _ affinity: Int, _ capacity: Int) -> String {
    """
    cpu\(i): cpu@\(affinity) { device_type = "cpu"; compatible = "qcom,oryon-2"; reg = <0 \(affinity)>;
      enable-method = "psci"; capacity-dmips-mhz = <\(capacity)>; #cooling-cells = <2>;
      power-domains = <&pd\(i) &perf \(i / 2 + 4)>; power-domain-names = "psci", "perf"; };
    """
}
func idleState(_ label: String, _ param: Int, _ entry: Int, _ exit: Int, _ residency: Int) -> String {
    """
    \(label): \(label) { compatible = "domain-idle-state"; arm,psci-suspend-param = <\(param)>;
      entry-latency-us = <\(entry)>; exit-latency-us = <\(exit)>; min-residency-us = <\(residency)>; };
    """
}
func endpoint(_ me: String, _ peer: String) -> String { "\(me): endpoint { remote-endpoint = <&\(peer)>; };" }
func link(_ me: String, _ peer: String) -> String { "port { \(endpoint(me, peer)) };" }
func links(_ pairs: (String, String)...) -> String {
    "ports { #address-cells = <1>; #size-cells = <0>;"
        + pairs.enumerated().map { "port@\($0.offset) { reg = <\($0.offset)>; \(endpoint($0.element.0, $0.element.1)) };" }.joined()
        + " };"
}
func smp2p(_ n: String, _ client: Int, _ peer: Int) -> String {
    """
    smp2p-\(n) { compatible = "qcom,smp2p"; interrupts-extended = <&ipcc \(client) 2 1>; mboxes = <&ipcc \(client) 2>;
      qcom,smem = <\(peer * 100) \(peer * 100 + 1)>; qcom,local-pid = <0>; qcom,remote-pid = <\(peer)>;
      \(n)_out: master-kernel { qcom,entry-name = "master-kernel"; #qcom,smem-state-cells = <1>; };
      \(n)_in: slave-kernel { qcom,entry-name = "slave-kernel"; interrupt-controller; #interrupt-cells = <2>; }; };
    """
}
func remote(_ n: String, _ base: Int, _ client: Int, _ peer: Int, firmware: Bool, sessions: Int) -> String {
    let fw = firmware ? "firmware-name = \"qcom/test/\(n).mbn\", \"qcom/test/\(n)_dtb.mbn\";" : ""
    let calls = sessions == 0 ? "" : """
      fastrpc { compatible = "qcom,glymur-fastrpc"; qcom,glink-channels = "fastrpcglink-apps-dsp";
        #address-cells = <1>; #size-cells = <0>;
        \((1...sessions).map { "compute-cb@\($0) { compatible = \"qcom,fastrpc-compute-cb\"; reg = <\($0)>; iommus = <&smmu \(0x2400 + $0) 0>; };" }.joined())
        compute-cb@9 { compatible = "qcom,fastrpc-compute-cb"; reg = <9>; status = "disabled"; }; };
      """
    return """
    remoteproc@\(n) { compatible = "qcom,glymur-\(n)-pas", "qcom,sm8550-\(n)-pas"; \(reg(base)) \(fw)
      interrupts-extended = <&gic 0 \(100 + peer) 1 &\(n)_in 4 1 &\(n)_in 5 1 &\(n)_in 6 1 &\(n)_in 7 1>;
      interrupt-names = "wdog", "fatal", "ready", "handover", "stop-ack";
      memory-region = <&\(n)_mem &\(n)_dtb>; qcom,smem-states = <&\(n)_out 8 &\(n)_out 9>;
      qcom,smem-state-names = "ping", "stop"; power-domains = <&rpmhpd 1>; power-domain-names = "cx";
      glink-edge { interrupts-extended = <&ipcc \(client) 0 1>; mboxes = <&ipcc \(client) 0>; qcom,remote-pid = <\(peer)>;
        \(calls) }; };
    """
}
func carveouts(_ n: String, _ base: Int) -> String {
    "\(n)_mem: \(n)@\(base) { \(reg(base, 0x100_0000)) no-map; }; \(n)_dtb: \(n)-dtb@\(base + 0x100_0000) { \(reg(base + 0x100_0000, 0x8_0000)) };"
}
func pcie(_ base: Int, _ lanes: Int, _ reset: Int, _ inner: String = "") -> String {
    """
    pcie@\(base) { device_type = "pci"; compatible = "qcom,glymur-pcie", "qcom,pcie-x1e80100";
      reg = <0 \(base) 0 0x3000 0 0x78000000 0 0xf20>; reg-names = "parf", "dbi";
      #address-cells = <3>; #size-cells = <2>; ranges = <0x2000000 0 0x78200000 0 0x78200000 0 0x1000000>;
      dma-coherent; num-lanes = <\(lanes)>; clocks = <&gcc 7>; resets = <&gcc 3>; reset-names = "pci";
      pcie@0 { device_type = "pci"; compatible = "pciclass,0604"; reg = <0 0 0 0 0>;
        #address-cells = <3>; #size-cells = <2>; ranges; reset-gpios = <&tlmm \(reset) 1>; \(inner) }; };
    """
}
func i2c(_ base: Int, _ inner: String = "") -> String {
    """
    i2c@\(base) { compatible = "qcom,geni-i2c"; \(reg(base, 0x4000)) #address-cells = <1>; #size-cells = <0>;
      clock-frequency = <400000>; clocks = <&gcc 9>; clock-names = "se"; \(inner) };
    """
}
func trip(_ type: String, _ milli: Int, _ hysteresis: Int = 1000) -> String {
    "\(type)-\(milli) { temperature = <\(milli)>; hysteresis = <\(hysteresis)>; type = \"\(type)\"; };"
}

func laptop(_ board: String = "lenovo,yoga-slim7x-gen11") -> String {
    """
    \(rootCells) interrupt-parent = <&gic>; model = "Test Laptop"; compatible = "\(board)", "qcom,glymur";
    cpus { #address-cells = <2>; #size-cells = <0>;
      \(cpu(0, 0, 1000)) \(cpu(1, 0x100, 1000)) \(cpu(2, 0x10000, 2000))
      cpu@10100 { device_type = "cpu"; reg = <0 0x10100>; status = "disabled"; };
      cpu-map { cluster0 { core0 { cpu = <&cpu0>; }; core1 { cpu = <&cpu1>; }; }; cluster1 { core0 { cpu = <&cpu2>; }; }; };
      domain-idle-states { \(idleState("core_sleep", 4, 180, 320, 1000)) \(idleState("cluster_sleep", 0x1000054, 2000, 2100, 9000)) }; };
    psci { compatible = "arm,psci-1.0"; method = "smc";
      \((0..<3).map { "pd\($0): power-domain-cpu\($0) { #power-domain-cells = <0>; power-domains = <&cluster>; domain-idle-states = <&core_sleep>; };" }.joined())
      cluster: power-domain-cluster { #power-domain-cells = <0>; domain-idle-states = <&cluster_sleep>; }; };
    firmware { scm { compatible = "qcom,scm-glymur", "qcom,scm"; };
      scmi { compatible = "arm,scmi"; mboxes = <&cpucp 1 &cpucp 3>; mbox-names = "rx", "tx"; shmem = <&shmem>;
        #address-cells = <1>; #size-cells = <0>; perf: protocol@13 { reg = <0x13>; #power-domain-cells = <1>; }; }; };
    reserved-memory { \(rootCells) ranges;
      smem@ffe00000 { compatible = "qcom,smem"; \(reg(0xffe0_0000, 0x20_0000)) hwlocks = <&mutex 3>; no-map; };
      cmd-db@81c60000 { compatible = "qcom,cmd-db"; \(reg(0x81c6_0000, 0x2_0000)) };
      \(carveouts("soccp", 0x8800_0000)) \(carveouts("adsp", 0x8a00_0000)) \(carveouts("cdsp", 0x8d00_0000)) };
    \(smp2p("soccp", 46, 19)) \(smp2p("adsp", 3, 2)) \(smp2p("cdsp", 6, 5))
    soc@0 { compatible = "simple-bus"; \(rootCells) ranges = <0 0 0 0 0x10 0>;
      \(remote("soccp", 0xd0_0000, 46, 19, firmware: false, sessions: 0))
      \(remote("adsp", 0x680_0000, 3, 2, firmware: true, sessions: 0))
      \(remote("cdsp", 0x3230_0000, 6, 5, firmware: true, sessions: 3))
      gpu: gpu@3d00000 { compatible = "qcom,adreno-44070001", "qcom,adreno";
        reg = <0 0x3d00000 0 0x6c000 0 0x3d9e000 0 0x2000>; reg-names = "core", "cx_mem";
        interrupts = <0 300 4>; iommus = <&smmu 0x21 0>; operating-points-v2 = <&gpu_opp>; qcom,gmu = <&gmu>;
        #cooling-cells = <2>; interconnects = <&noc 5 7 &noc 1 7 &noc 6 7 &noc 2 7>; interconnect-names = "gfx-mem", "cpu-cfg";
        gpu_opp: opp-table { compatible = "operating-points-v2-adreno", "operating-points-v2"; clock-latency-ns = <200000>;
          opp-high { opp-hz = <0 1850000000>; opp-level = <456>; opp-peak-kBps = <18597657>; clock-latency-ns = <50000>; };
          opp-low { opp-hz = <0 310000000>; opp-level = <56>; opp-microwatt = <900000>; };
          opp-off { opp-hz = <0 900000000>; status = "disabled"; };
          opp-short { opp-hz = <700000000>; }; }; };
      gmu: gmu@3d6c000 { compatible = "qcom,adreno-gmu"; \(reg(0x3d6_c000)) clocks = <&gcc 4>; };
      lpi: pinctrl@7760000 { compatible = "qcom,glymur-lpass-lpi-pinctrl"; \(reg(0x776_0000)) gpio-controller; #gpio-cells = <2>; };
      geniqup@ac0000 { compatible = "qcom,geni-se-qup"; \(reg(0xac_0000)) \(rootCells) ranges;
        \(i2c(0xa8_0000, """
          touchscreen@14 { compatible = "hid-over-i2c"; reg = <0x14>; hid-descr-addr = <1>;
            interrupts-extended = <&tlmm 51 8>; post-power-on-delay-ms = <200>; vdd-supply = <&ldo2>; };
          """))
        \(i2c(0xa8_4000))
        \(i2c(0xb8_0000, """
          touchpad@2c { compatible = "hid-over-i2c"; reg = <0x2c>; hid-descr-addr = <0x20>; interrupts-extended = <&tlmm 3 8>; };
          keyboard@3a { compatible = "hid-over-i2c"; reg = <0x3a>; hid-descr-addr = <1>;
            interrupts-extended = <&tlmm 67 8>; wakeup-source; };
          """))
        serial@a98000 { compatible = "qcom,geni-uart"; \(reg(0xa9_8000, 0x4000)) pinctrl-0 = <&uart_pins>;
          bluetooth { compatible = "qcom,wcn7850-bt"; max-speed = <3200000>; vddaon-supply = <&pmu_aon>;
            local-bd-address = [66 55 44 33 22 02]; }; }; };
      \(pcie(0x1bf_0000, 2, 146, """
        wifi@0 { compatible = "pci17cb,1107"; reg = <0x10000 0 0 0 0>; vddaon-supply = <&pmu_aon>;
          local-mac-address = [02 22 33 44 55 66]; };
        """))
      \(pcie(0x1b4_0000, 4, 152))
      phy: phy@fd5000 { compatible = "qcom,glymur-qmp-usb3-dp-phy"; \(reg(0xfd_5000)) #phy-cells = <1>;
        \(links(("phy_c", "c0_ss"), ("phy_u", "u0_ss"), ("phy_d", "dp0_out"))) };
      usb@a600000 { compatible = "qcom,glymur-dwc3", "qcom,snps-dwc3"; \(reg(0xa60_0000, 0xfc100))
        phys = <&phy 0>; phy-names = "usb3-phy"; usb-role-switch; \(link("u0_ss", "phy_u")) };
      usb@a000000 { compatible = "qcom,snps-dwc3"; \(reg(0xa00_0000, 0xfc100)) \(link("u1_hs", "c1_hs")) };
      usb@a800000 { compatible = "qcom,snps-dwc3"; \(reg(0xa80_0000)) status = "disabled"; };
      mdss: display-subsystem@ae00000 { compatible = "qcom,glymur-mdss"; \(reg(0xae0_0000)) \(rootCells) ranges;
        interrupt-controller; #interrupt-cells = <1>;
        display-controller@ae01000 { compatible = "qcom,glymur-dpu"; \(reg(0xae0_1000)) interrupts-extended = <&mdss 0>;
          \(link("dpu_out", "dp0_in")) };
        displayport-controller@af54000 { compatible = "qcom,glymur-dp"; \(reg(0xaf5_4000)) phys = <&phy 1>;
          \(links(("dp0_in", "dpu_out"), ("dp0_out", "phy_d"))) };
        displayport-controller@af6c000 { compatible = "qcom,glymur-dp"; \(reg(0xaf6_c000)) \(link("edp_out", "panel_in"))
          aux-bus { panel { compatible = "samsung,atna40hq08"; enable-gpios = <&tlmm 18 0>;
            power-supply = <&vreg_edp>; backlight = <&backlight>; \(link("panel_in", "edp_out")) }; }; }; };
      camss@acb7000 { compatible = "qcom,glymur-camss"; \(reg(0xacb_7000)) };
      tsens: thermal-sensor@c22c000 { compatible = "qcom,glymur-tsens", "qcom,tsens-v2"; \(reg(0xc22_c000)) #thermal-sensor-cells = <1>; };
      tsens_off: thermal-sensor@c22d000 { compatible = "qcom,tsens-v2"; \(reg(0xc22_d000)) #thermal-sensor-cells = <1>; status = "disabled"; };
      arbiter@c400000 { compatible = "qcom,glymur-spmi-pmic-arb"; \(reg(0xc40_0000)) \(rootCells) ranges;
        spmi@c426000 { \(reg(0xc42_6000)) interrupt-controller; #interrupt-cells = <4>; #address-cells = <2>; #size-cells = <0>;
          pmic@0 { compatible = "qcom,pmk8850", "qcom,spmi-pmic"; reg = <0 0>; #address-cells = <1>; #size-cells = <0>;
            pon@1300 { compatible = "qcom,pmk8350-pon"; reg = <0x1300>;
              pwrkey { compatible = "qcom,pmk8350-pwrkey"; interrupts = <0 0x13 7 3>; linux,code = <116>; }; };
            rtc@6100 { compatible = "qcom,pmk8350-rtc"; reg = <0x6100>; interrupts = <0 0x62 1 1>; };
            alarm: temp-alarm@a00 { compatible = "qcom,spmi-temp-alarm"; reg = <0xa00>; #thermal-sensor-cells = <0>; }; }; }; };
      gcc: clock-controller@100000 { compatible = "qcom,glymur-gcc"; \(reg(0x10_0000))
        #clock-cells = <1>; #reset-cells = <1>; #power-domain-cells = <1>; };
      noc: interconnect@200000 { compatible = "qcom,glymur-hscnoc"; \(reg(0x20_0000)) #interconnect-cells = <2>; };
      mutex: hwlock@1f40000 { compatible = "qcom,tcsr-mutex"; \(reg(0x1f4_0000)) #hwlock-cells = <1>; };
      ipcc: mailbox@3e04000 { compatible = "qcom,glymur-ipcc", "qcom,ipcc"; \(reg(0x3e0_4000))
        interrupt-controller; #interrupt-cells = <3>; #mbox-cells = <2>; };
      pdc: interrupt-controller@b220000 { compatible = "qcom,glymur-pdc", "qcom,pdc"; \(reg(0xb22_0000)) #interrupt-cells = <2>; };
      tlmm: pinctrl@f100000 { compatible = "qcom,glymur-tlmm"; \(reg(0xf10_0000, 0xf0_0000)) gpio-controller; #gpio-cells = <2>;
        interrupt-controller; #interrupt-cells = <2>; gpio-ranges = <&tlmm 0 0 249>; gpio-reserved-ranges = <4 4 44 2>;
        uart_pins: uart-state { pins = "gpio0"; }; };
      smmu: iommu@15000000 { compatible = "qcom,glymur-smmu-500", "qcom,smmu-500"; \(reg(0x1500_0000)) #iommu-cells = <2>; };
      gic: interrupt-controller@17000000 { compatible = "arm,gic-v3"; \(reg(0x1700_0000, 0x10000))
        interrupt-controller; #interrupt-cells = <3>; };
      cpucp: mailbox@17610000 { compatible = "qcom,glymur-cpucp-mbox", "qcom,x1e80100-cpucp-mbox";
        reg = <0 0x17610000 0 0x8000 0 0x19980000 0 0x8000>; #mbox-cells = <1>; };
      sram@81e08600 { compatible = "mmio-sram"; \(reg(0x81e0_8600, 0x300)) #address-cells = <1>; #size-cells = <1>;
        ranges = <0 0 0x81e08600 0x300>; shmem: scp-shmem@180 { compatible = "arm,scmi-shmem"; reg = <0x180 0x180>; }; };
      rsc@18900000 { compatible = "qcom,rpmh-rsc"; reg = <0 0x18900000 0 0x10000 0 0x18910000 0 0x10000 0 0x18920000 0 0x10000>;
        qcom,tcs-offset = <0xd00>; qcom,drv-id = <2>;
        rpmhpd: power-controller { compatible = "qcom,glymur-rpmhpd"; #power-domain-cells = <1>; };
        regulators-0 { compatible = "qcom,pmh0101-rpmh-regulators"; qcom,pmic-id = "b";
          ldo1 { regulator-name = "vreg_l1b"; regulator-min-microvolt = <1800000>; regulator-always-on; };
          ldo2: ldo2 { regulator-name = "vreg_l2b"; regulator-min-microvolt = <1200000>; regulator-max-microvolt = <1800000>; };
          ldo3 { regulator-name = "vreg_l3b"; status = "disabled"; }; }; }; };
    thermal-zones {
      cpu-thermal { thermal-sensors = <&tsens 5>;
        trips { \(trip("passive", 95000)) \(trip("passive", 90000, 2000)) \(trip("active", 60000)) \(trip("critical", 110000)) };
        cooling-maps { map0 { cooling-device = <&cpu2 0 10>; }; }; };
      gpu-thermal { thermal-sensors = <&tsens 13>; trips { \(trip("hot", 100000)) \(trip("critical", 115000)) };
        cooling-maps { map0 { cooling-device = <&gpu 0xffffffff 0xffffffff>; }; }; };
      pmic-thermal { thermal-sensors = <&alarm>; trips { \(trip("critical", 125000)) }; };
      off-thermal { thermal-sensors = <&tsens 1>; status = "disabled"; };
      dead-thermal { thermal-sensors = <&tsens_off 1>; };
      none-thermal { polling-delay = <0>; }; };
    gpio-keys { compatible = "gpio-keys";
      switch-lid { gpios = <&tlmm 92 1>; linux,input-type = <5>; linux,code = <0>; wakeup-source; };
      switch-privacy { gpios = <&tlmm 99 1>; linux,input-type = <5>; linux,code = <9>; };
      switch-odd { gpios = <&tlmm 98 0>; linux,input-type = <5>; linux,code = <15>; };
      key-volume { gpios = <&tlmm 97 0>; linux,code = <115>; };
      key-off { gpios = <&tlmm 96 0>; linux,code = <114>; status = "disabled"; };
      key-bare { linux,code = <113>; }; };
    leds { compatible = "gpio-leds"; led-power { gpios = <&tlmm 10 0>; }; privacy-led { gpios = <&tlmm 111 0>; }; };
    backlight: backlight { compatible = "gpio-leds"; };
    pmic-glink { compatible = "qcom,glymur-pmic-glink", "qcom,pmic-glink"; #address-cells = <1>; #size-cells = <0>;
      connector@0 { compatible = "usb-c-connector"; reg = <0>; power-role = "dual"; data-role = "dual"; \(link("c0_ss", "phy_c")) };
      connector@2 { compatible = "usb-c-connector"; reg = <2>; power-role = "source"; data-role = "host"; \(link("c1_hs", "u1_hs")) }; };
    vreg_edp: regulator-edp { compatible = "regulator-fixed"; regulator-name = "VREG_EDP";
      regulator-min-microvolt = <3300000>; regulator-max-microvolt = <3300000>; gpio = <&tlmm 70 0>;
      enable-active-high; regulator-boot-on; };
    regulator-low { compatible = "regulator-fixed"; regulator-name = "VREG_LOW"; gpio = <&tlmm 71 0>; };
    sound { compatible = "qcom,glymur-sndcard"; audio-routing = "WooferLeft IN", "WSA_SPK1 OUT", "TweeterLeft IN", "WSA_SPK2 OUT",
      "WooferRight IN", "WSA2_SPK1 OUT", "VA DMIC0", "MIC BIAS1", "VA DMIC1", "MIC BIAS1", "VA DMIC0", "VA MIC BIAS1"; };
    wcn7850-pmu { compatible = "qcom,wcn7850-pmu"; vdd-supply = <&ldo2>; wlan-enable-gpios = <&tlmm 117 0>;
      bt-enable-gpios = <&tlmm 116 0>; regulators { pmu_aon: ldo0 { regulator-name = "vreg_pmu_aon"; }; }; };
    """
}

struct SilentBus: SPMIController {
    func read(slave: UInt8, register: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> DriverStatus { .unsupported }
    func write(slave: UInt8, register: UInt16, from buffer: UnsafeRawBufferPointer) -> DriverStatus { .unsupported }
}

@main
struct MachineTests {
    static func main() {
        navigation()
        translation()
        interrupts()
        inheritance()
        interruptMaps()
        spmi()
        graph()
        let source = TreeSource(laptop())
        var a = arena(DeviceTreeMachine.suggestedBytes)
        let (m, t) = DeviceTreeMachine.discover(tree(source.blob), arena: &a)!
        check(!m.overflowed && !m.graph.overflowed && a.used < DeviceTreeMachine.suggestedBytes)
        processors(m, t)
        fabric(m)
        compute(m)
        radios(m)
        inputs(m)
        ports(m)
        platform(m)
        dependencies(m)
        summary(m)
        boardProfile(m)
        fallbacks()
        overflow()
        governor()
        policy()
        malformed(source)
        arenas(source, used: a.used)
        print("machine tests: \(checksRun) checks passed")
    }

    // MARK: Index

    static func navigation() {
        let t = index("""
        \(rootCells) model = "Nav";
        a: bus@1000 { status = "okay"; dma-coherent; compatible = "vendor,bus", "simple-bus"; list = <7 8 9>;
          wide = <1 2>; flag; target = <&b &c>;
          b: leaf@10 { }; c: leaf@20 { inner { }; }; };
        off { status = "disabled"; child { compatible = "vendor,bus"; status = "okay"; }; };
        d: last { compatible = "vendor,bus"; status = "ok"; };
        """)
        check(t.count == 8 && DeviceTreeIndex.nodeCount(t.tree) == 8)
        let bus = t.path("bus@1000"), leaf = t.path("bus@1000/leaf@20"), inner = t.path("bus@1000/leaf@20/inner")
        check(t.parent(0) == nil && t.parent(inner) == leaf && t[inner].depth == 3 && t[bus].parent == 0)
        check(t[0].end == 8 && t[bus].end == 5 && t[inner].end == 5 && t[inner].device == -1)
        check(string(t.name(bus)) == "bus@1000" && string(t.baseName(bus)) == "bus" && string(t.baseName(inner)) == "inner")
        var kids: [String] = []
        t.forEachChild(0) { kids.append(string(t.name($0))) }
        check(kids == ["bus@1000", "off", "last"])
        check(t.child(bus, "leaf") == bus + 1 && t.child(bus, "leaf@20") == leaf && t.child(bus, "inner") == nil)
        var props: [String] = []
        t.forEachProperty(bus) { k, _ in props.append(string(k)); return props.count < 3 }
        check(props == ["phandle", "status", "dma-coherent"])
        check(t.has(bus, "flag") && t.property(bus, "flag")?.count == 0 && !t.has(bus, "missing"))
        check(t.cell(bus, "list") == 7 && t.cell(bus, "list", 2) == 9 && t.cell(bus, "list", 3) == nil && t.cell(bus, "flag") == nil)
        check(t.number(bus, "wide") == 0x1_0000_0002 && t.number(bus, "list") == nil && t.number(bus, "flag") == nil)
        check(string(t.string(0, "model")!) == "Nav" && string(t.string(bus, "compatible", 1)!) == "simple-bus")
        check(t.string(bus, "compatible", 2) == nil)
        check(t.node(phandle: t[leaf].phandle) == leaf && t.node(phandle: 0) == nil && t.node(phandle: 1) == nil)
        check(t.reference(bus, "target") == bus + 1 && t.reference(bus, "target", 1) == leaf && t.reference(bus, "list") == nil)
        let hidden = t.path("off/child"), last = t.path("last")
        check(t[bus].enabled && t[last].enabled && !t[hidden].enabled && t[inner].coherent && !t[last].coherent)
        check(t.isCompatible(bus, "simple-bus") && !t.isCompatible(bus, "simple") && !t.isCompatible(inner, "simple-bus"))
        check(t.find("vendor,bus") == bus && t.find("vendor,bus", after: bus) == last && t.find("vendor,bus", after: last) == nil)
    }

    static func translation() {
        let t = index("""
        \(rootCells)
        top { reg = <1 0x1000 0 0x100 0 0x2000 0 0x200>; };
        empty { reg = <0 0x1000 0 0>; };
        wrap { reg = <0xffffffff 0xffffff00 0 0x1000>; };
        bus { #address-cells = <1>; #size-cells = <1>; ranges = <0 0 0x40000000 0x1000 0x8000 1 0 0x1000>;
          one { reg = <0x100 0x10>; }; two { reg = <0x8800 0x800>; }; edge { reg = <0xf00 0x200>; }; gap { reg = <0x4000 4>; };
          flat { #address-cells = <1>; #size-cells = <1>; ranges; deep { reg = <0x20 4>; }; };
          closed { #address-cells = <1>; #size-cells = <1>; hidden { reg = <0x20 4>; }; }; };
        pci { device_type = "pci"; #address-cells = <3>; #size-cells = <2>; ranges; dev { reg = <0x10000 0 0x500 0 0x10>; }; };
        """)
        let top = t.path("top")
        check(t.range(top) == mmio(0x1_0000_1000, 0x100) && t.range(top, 1) == mmio(0x2000, 0x200) && t.range(top, 2) == nil)
        check(t.range(0) == nil && t.range(t.path("empty")) == nil && t.range(t.path("wrap")) == nil)
        check(t.range(t.path("bus/one")) == mmio(0x4000_0100, 0x10) && t.range(t.path("bus/two")) == mmio(0x1_0000_0800, 0x800))
        check(t.range(t.path("bus/edge")) == nil && t.range(t.path("bus/gap")) == nil)
        check(t.range(t.path("bus/flat/deep")) == mmio(0x4000_0020, 4))
        check(t.range(t.path("bus/closed/hidden")) == nil && t.rawRange(t.path("bus/closed/hidden")) == mmio(0x20, 4))
        check(t.range(t.path("pci/dev")) == nil && t.rawRange(t.path("pci/dev")) == mmio(0x500, 0x10))
    }

    static func interrupts() {
        let t = index("""
        interrupt-parent = <&gic>;
        gic: gic { compatible = "arm,gic-v3"; interrupt-controller; #interrupt-cells = <3>; };
        sub: sub { interrupt-controller; #interrupt-cells = <2>; own { interrupts = <5 2>; }; };
        wide: wide { #interrupt-cells = <3>; };
        bare: bare { };
        plain { interrupts = <0 10 4 1 3 4 9 0 4 2 1 1 0>; };
        moved { interrupt-parent = <&sub>; kid { interrupts = <6 1>; }; };
        mixed { interrupts-extended = <&gic 0 1 4 &wide 7 8 8 &sub 9>; };
        lost { interrupts-extended = <0x999 1 2>; };
        none { interrupt-parent = <&bare>; interrupts = <1>; };
        user { clocks = <&wide 1 2 3 0 &bare &sub 3 4 &sub 5>; };
        """)
        func routes(_ n: String) -> [(Int, InterruptRoute, Int, UInt32)] {
            var r: [(Int, InterruptRoute, Int, UInt32)] = []
            t.forEachInterrupt(t.path(n)) { r.append(($0, $1, $2, $3)) }
            return r
        }
        let gic = t.path("gic"), sub = t.path("sub"), h = t[sub].phandle
        let plain = routes("plain")
        check(plain.map { $0.1.number } == [42, 19, 4097] && plain.map { $0.0 } == [0, 1, 3])
        check(plain[0].1 == InterruptRoute(domain: .system, number: 42, trigger: .levelHigh) && plain[0].2 == gic)
        check(routes("moved/kid").first?.1 == InterruptRoute(domain: .secondary, number: 6, trigger: .edgeRising, controller: h))
        check(routes("sub/own").first?.1 == InterruptRoute(domain: .secondary, number: 5, trigger: .edgeFalling, controller: h))
        let mixed = routes("mixed")
        check(mixed.count == 2 && mixed[0].1.number == 33)
        check(mixed[1].1.number == 7 && mixed[1].1.trigger == .levelLow && mixed[1].3 == 8 && mixed[1].2 == t.path("wide"))
        check(routes("lost").isEmpty && routes("none").isEmpty && routes("bare").isEmpty)

        var seen: [String] = []
        let u = t.path("user")
        t.forEachSpecifier(t.property(u, "clocks")!, cells: "#interrupt-cells") { k, o, a in
            seen.append("\(k):\(string(t.name(o))):\(a.count / 4)")
        }
        check(seen == ["0:wide:3", "2:bare:0", "3:sub:2"])
    }

    static func inheritance() {
        let t = index("""
        interrupt-parent = <&gic>;
        gic: gic { compatible = "arm,gic-v3"; interrupt-controller; #interrupt-cells = <3>; };
        sub: sub { interrupt-controller; #interrupt-cells = <2>; interrupts = <0 10 4>;
          own { interrupts = <5 2>; deeper { interrupts = <6 1>; }; };
          away { interrupt-parent = <&gic>; interrupts = <0 11 4>; kid { interrupts = <0 12 4 0 13 1>; }; };
          inner { interrupt-controller; #interrupt-cells = <4>; interrupts = <7 8>;
            four { interrupts = <1 0x13 7 3>; }; }; };
        after { interrupts = <0 14 4>; };
        """)
        var seen: [String: InterruptRoute] = [:]
        var second = InterruptRoute()
        t.tree.forEachNode { n in
            seen[string(n.name)] = n.interrupt
            if string(n.name) == "kid" { second = n.interrupt(at: 1) }
        }
        let h = t[t.path("sub")].phandle
        func system(_ n: UInt32) -> InterruptRoute { InterruptRoute(domain: .system, number: n + 32, trigger: .levelHigh) }
        check(seen["sub"] == system(10) && seen["away"] == system(11) && seen["kid"] == system(12) && seen["after"] == system(14))
        check(second.number == 45 && second.trigger == .edgeRising)
        check(seen["own"] == InterruptRoute(domain: .secondary, number: 5, trigger: .edgeFalling, controller: h))
        check(seen["deeper"]?.number == 6 && seen["deeper"]?.controller == h)
        check(seen["inner"] == InterruptRoute(domain: .secondary, number: 7, trigger: .levelLow, controller: h))
        check(seen["four"] == InterruptRoute(domain: .secondary, number: 1, trigger: .edgeBoth, controller: 0))
        // Both readers agree.
        for n in 1..<t.count {
            var r = InterruptRoute()
            t.forEachResolvedInterrupt(n) { k, i in if k == 0 { r = i.route } }
            check(seen[string(t.name(n))] == r, string(t.name(n)))
        }
    }

    static func interruptMaps() {
        let t = index("""
        \(rootCells) interrupt-parent = <&gic>;
        gic: gic { compatible = "arm,gic-v3"; interrupt-controller; #interrupt-cells = <3>; #address-cells = <2>; };
        sub: sub { interrupt-controller; #interrupt-cells = <4>; };
        dead: dead { interrupt-controller; #interrupt-cells = <2>; status = "disabled"; };
        host: host { device_type = "pci"; #address-cells = <3>; #size-cells = <2>; #interrupt-cells = <1>;
          interrupt-map-mask = <0x1800 0 0 7>;
          interrupt-map = <0 0 0 1 &dead 1 4>, <0 0 0 1 &gic 0 0 0 100 4>, <0x800 0 0 2 &gic 0 0 0 101 4>,
                          <0x800 0 0 1 &relay 9>, <0x1000 0 0 1 &sub 2 0x88 0 8>;
          bridge { device_type = "pci"; reg = <0 0 0 0 0>; #address-cells = <3>; #size-cells = <2>;
            card { compatible = "arm,pl011"; reg = <0x100800 0 0 0 0>; interrupts = <2 1>; }; }; };
        relay: relay { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <9 &self 3>; };
        self: self { interrupt-controller; #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <3 &self 3>; };
        loop: loop { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <1 &loop2 1>;
          spin { interrupts = <1>; }; };
        loop2: loop2 { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <1 &loop 1>; };
        cut: cut { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <1 &gic 0 0 0>; a { interrupts = <1>; }; };
        lost: lost { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <1 0x9999 0>; b { interrupts = <1>; }; };
        mask: mask { #address-cells = <1>; #interrupt-cells = <1>; interrupt-map-mask = <1>;
          interrupt-map = <1 1 &sub 1 2 3 4>; c { reg = <1 0>; interrupts = <1>; }; };
        huge: huge { #address-cells = <0>; #interrupt-cells = <1>; interrupt-map = <1 &wide 0 0>; d { interrupts = <1>; }; };
        wide: wide { #address-cells = <0xffffffff>; #interrupt-cells = <0xffffffff>; };
        far { interrupts-extended = <&relay 9 &relay 8 &gic 0 1 4>; };
        """)
        func all(_ n: String) -> [DeviceTreeIndex.Interrupt] {
            var r: [DeviceTreeIndex.Interrupt] = []
            t.forEachResolvedInterrupt(t.path(n)) { _, i in r.append(i) }
            return r
        }
        let host = t.path("host"), gic = t.path("gic")
        let card = all("host/bridge/card")
        check(card.count == 2 && card[0].route.number == 133 && card[0].owner == gic && card[0].route.domain == .system)
        check(card[1].owner == t.path("self") && card[1].route.number == 3)
        check(t.pciInterrupt(host, requester: 0, pin: 1)?.route.number == 132)
        check(t.pciInterrupt(t.path("host/bridge"), requester: 0x010b, pin: 2)?.route.number == 133)
        let viaSub = t.pciInterrupt(host, requester: 0x10, pin: 1)
        check(viaSub?.route.number == 2 && viaSub?.second == 0x88 && viaSub?.route.trigger == .levelLow)
        check(t.pciInterrupt(host, requester: 0, pin: 3) == nil && t.pciInterrupt(host, requester: 0, pin: 0) == nil)
        check(t.pciInterrupt(host, requester: 0, pin: 5) == nil && t.pciInterrupt(gic, requester: 0, pin: 1) == nil)
        check(t.pciInterrupt(-1, requester: 0, pin: 1) == nil && t.pciInterrupt(t.count, requester: 0, pin: 1) == nil)
        check(t.mapInterrupt(host, address: keep(be32(0x800) + be32(0) + be32(0)), specifier: keep(be32(2)))?.route.number == 133)
        check(t.mapInterrupt(host, address: keep([UInt8]()), specifier: keep([UInt8]())) == nil)
        check(all("loop/spin").isEmpty && all("cut/a").isEmpty && all("lost/b").isEmpty)
        check(all("mask/c").isEmpty && all("huge/d").isEmpty)
        check(all("far").map { $0.route.number } == [3, 33])

        var a = arena()
        var g = DeviceGraph(arena: &a)
        DeviceTreeGraph.build(t, into: &g)
        let d = Int(t[t.path("host/bridge/card")].device)
        check(d >= 0 && g.interrupt(d)?.number == 133 && g.interrupt(d, 1)?.number == 3)
    }

    static func spmi() {
        func bus(_ base: Int, _ irq: Int, _ inner: String) -> String {
            """
            spmi@\(base) { reg = <0 \(base) 0 0x4000 0 \(base + 0x400000) 0 0x10000 0 \(base + 0x4000) 0 0x8000>;
              reg-names = "cnfg", "intr", "chnl_owner"; interrupts-extended = <&pdc \(irq) 4>; interrupt-names = "periph_irq";
              interrupt-controller; #interrupt-cells = <4>; #address-cells = <2>; #size-cells = <0>; \(inner) };
            """
        }
        func pmic(_ sid: Int, _ inner: String) -> String {
            "pmic@\(sid) { compatible = \"qcom,pmk8850\", \"qcom,spmi-pmic\"; reg = <\(sid) 0>; #address-cells = <1>; #size-cells = <0>; \(inner) };"
        }
        let t = index("""
        \(rootCells) interrupt-parent = <&gic>;
        gic: gic { compatible = "arm,gic-v3"; interrupt-controller; #interrupt-cells = <3>; };
        pdc: pdc { compatible = "qcom,pdc"; interrupt-controller; #interrupt-cells = <2>; };
        arbiter { compatible = "qcom,glymur-spmi-pmic-arb";
          reg = <0 0xc400000 0 0x3000 0 0xc900000 0 0x400000 0 0xc4c0000 0 0x400000 0 0xc403000 0 0x8000>;
          reg-names = "core", "chnls", "obsrvr", "chnl_map"; \(rootCells) ranges; qcom,ee = <0>;
          \(bus(0xc426000, 1, pmic(0, """
            pon@1300 { compatible = "qcom,pmk8350-pon"; reg = <0x800 0x1300>; reg-names = "pbs", "hlos";
              pwrkey { compatible = "qcom,pmk8350-pwrkey"; interrupts = <0 0x13 7 3>; linux,code = <116>; };
              resin { compatible = "qcom,pmk8350-resin"; interrupts = <0 0x13 6 3>; status = "disabled"; }; };
            rtc@6100 { compatible = "qcom,pmk8350-rtc"; reg = <0x6100 0x6200>; reg-names = "rtc", "alarm";
              interrupts = <0 0x62 1 1>; qcom,no-alarm; nvmem-cells = <&off>; nvmem-cell-names = "offset"; };
            nvram@7100 { compatible = "qcom,spmi-sdam"; reg = <0x7100>; #address-cells = <1>; #size-cells = <1>;
              reason@48 { reg = <0x48 1>; bits = <1 7>; }; off: offset@bc { reg = <0xbc 4>; };
              bad@50 { reg = <0x50 1>; bits = <9 1>; }; };
            """)))
          \(bus(0xc437000, 3, pmic(5, """
            alarm@a00 { compatible = "qcom,spmi-temp-alarm"; reg = <0xa00>; interrupts = <5 0xa 0 3>; };
            pins: gpio@8800 { compatible = "qcom,pmh0110-gpio", "qcom,spmi-gpio"; reg = <0x8800>; #gpio-cells = <2>;
              interrupt-controller; #interrupt-cells = <2>;
              st: en-state { pins = "gpio6"; function = "normal"; bias-disable; input-disable; output-enable;
                drive-push-pull; power-source = <1>; qcom,drive-strength = <3>; };
              group { one { pins = "gpio1", "gpio2"; bias-pull-down; }; two { pins = "gpio3"; output-high; }; };
              broken { pins = "gpio1"; function = "warp"; }; };
            """))) };
        rail { compatible = "regulator-fixed"; gpio = <&pins 6 0>; pinctrl-0 = <&st>; };
        user { compatible = "arm,pl011"; interrupts-extended = <&pins 14 2>; };
        """)
        var a = arena()
        var g = DeviceGraph(arena: &a)
        DeviceTreeGraph.build(t, into: &g)

        var buses: [SPMIDiscovery.Bus] = []
        SPMIDiscovery.forEachBus(t) { buses.append($0) }
        check(buses.map { $0.index } == [0, 1] && buses[0].ee == 0)
        let b0 = buses[0], b1 = buses[1]
        check(b0.core == mmio(0xc400000, 0x3000) && b0.channels == mmio(0xc900000, 0x400000))
        check(b0.observer == mmio(0xc4c0000, 0x400000) && b0.channelMap == mmio(0xc403000, 0x8000))
        check(b1.config == mmio(0xc437000, 0x4000) && b1.owners == mmio(0xc43b000, 0x8000))
        check(b1.interrupts == mmio(0xc837000, 0x10000) && b1.interrupt.number == 3 && b1.interrupt.domain == .secondary)
        let w = b0.windows { MockRegs($0.length) }
        check(w?.channelMap?.apertureByteCount == 0x8000 && w?.owners != nil && b0.windows { _ -> MockRegs? in nil } == nil)

        var found: [SPMIDiscovery.Peripheral] = []
        for b in buses { SPMIDiscovery.forEachPeripheral(t, b) { found.append($0) } }
        check(found.map { $0.kind } == [.other, .key, .clock, .scratch, .thermal, .pins])
        let key = found[1], rtc = found[2], alarm = found[4], gpio = found[5]
        check(key.base == 0x1300 && key.second == 0x800 && key.interrupt?.line == 0x1307 && key.trigger == .edgeBoth)
        check(alarm.bus == b1.node && alarm.slave == 5 && alarm.base == 0xa00)

        // The graph keeps all four cells and tells the buses apart.
        func resource(_ p: SPMIDiscovery.Peripheral) -> GraphResource { g.resource(Int(t[p.node].device), .interrupt)! }
        let r = resource(key)
        check(r.interruptCell(0) == 0 && r.interruptCell(1) == 0x13 && r.interruptCell(2) == 7)
        check(r.route.trigger == .edgeBoth && r.controllerSource == UInt32(b0.node))
        check(SPMIDiscovery.interrupt(t, r)?.source.line == 0x1307 && SPMIDiscovery.interrupt(t, r)?.bus == b0.node)
        check(SPMIDiscovery.interrupt(t, resource(alarm))?.bus == b1.node)
        let viaPin = SPMIDiscovery.interrupt(t, g.resource(Int(t[t.path("user")].device), .interrupt)!)
        check(viaPin?.bus == b1.node && viaPin?.source.line == 0x059500)
        check(SPMIDiscovery.interrupt(t, GraphResource(.interrupt, value: 40)) == nil)

        let host = SPMIPolledHost(SilentBus())
        check(SPMIDiscovery.key(t, key, host)?.interrupt == key.interrupt && SPMIDiscovery.key(t, rtc, host) == nil)
        check(SPMIDiscovery.clock(t, rtc, host)?.mode == .readOnly)
        check(SPMIDiscovery.clock(t, rtc, host, writable: true, offset: 9)?.mode == .offset)
        check(SPMIDiscovery.pins(t, gpio, host)?.lineCount == 14)

        let rail = Int(t[t.path("rail")].device)
        let line = g.resource(rail, .gpio)!, state = g.resource(rail, .pinState)!
        check(SPMIDiscovery.peripheral(t, t.node(phandle: line.supplierHandle)!)?.node == gpio.node && line.value == 6)
        var configs: [(UInt32, PMICPinConfig)] = []
        check(SPMIDiscovery.forEachPinConfig(t, t.node(phandle: state.supplierHandle)!) { configs.append(($0, $1)) })
        check(configs.count == 1 && configs[0].0 == 6 && configs[0].1.output == true && configs[0].1.input == false)
        check(configs[0].1.source == 1 && configs[0].1.strength == 1 && configs[0].1.pull == 5)
        configs = []
        check(SPMIDiscovery.forEachPinConfig(t, t.child(gpio.node, "group")!) { configs.append(($0, $1)) })
        check(configs.map { $0.0 } == [1, 2, 3] && configs[2].1.high == true)
        check(!SPMIDiscovery.forEachPinConfig(t, t.child(gpio.node, "broken")!) { _, _ in })

        let nv = found[3].node
        check(SPMIDiscovery.cell(t, t.child(nv, "reason@48")!) == PMICCell(offset: 0x48, length: 1, bitOffset: 1, bitCount: 7))
        check(SPMIDiscovery.cell(t, t.child(nv, "bad@50")!) == nil)
        let off = SPMIDiscovery.cell(t, of: rtc.node, named: "offset")!
        check(SPMIDiscovery.cell(t, off) == PMICCell(offset: 0xbc, length: 4) && SPMIDiscovery.peripheral(t, off)?.base == 0x7100)
        check(SPMIDiscovery.peripheral(t, 0) == nil && SPMIDiscovery.peripheral(t, t.path("user")) == nil)

        let old = index("""
        \(rootCells)
        spmi@c440000 { compatible = "qcom,spmi-pmic-arb"; reg = <0 0xc440000 0 0x1100 0 0xc40a000 0 0x26000>;
          reg-names = "core", "cnfg"; qcom,ee = <1>; interrupt-controller; #interrupt-cells = <4>;
          #address-cells = <2>; #size-cells = <0>;
          \(pmic(0, """
            rtc@6000 { compatible = "qcom,pm8941-rtc"; reg = <0x6000>; interrupts = <0 0x61 1 1>; allow-set-time; };
            gpio@c000 { compatible = "qcom,pmnew-gpio", "qcom,spmi-gpio"; reg = <0xc000>; gpio-ranges = <0 0 0 11>; };
            """)) };
        """)
        buses = []; found = []
        SPMIDiscovery.forEachBus(old) { buses.append($0) }
        check(buses.count == 1 && buses[0].node == buses[0].arbiter && buses[0].ee == 1 && buses[0].config.base == 0xc40a000)
        SPMIDiscovery.forEachPeripheral(old, buses[0]) { found.append($0) }
        check(found.count == 2 && found[0].interrupt?.line == 0x6101)
        check(SPMIDiscovery.clock(old, found[0], host, writable: true)?.mode == .counter)
        check(SPMIDiscovery.pinCount(old, found[1].node) == 11)
    }

    // MARK: Graph

    static func graph() {
        let t = index("""
        \(rootCells) interrupt-parent = <&gic>;
        gic: gic { compatible = "arm,gic-v3"; #interrupt-cells = <3>; };
        user { compatible = "vendor,new-uart", "arm,pl011"; reg = <0 0x1000 0 0x100 0 0x2000 0 0x100 0 0x3000 0 0x80>;
          reg-names = "a", "b", "c"; interrupts = <0 4 4>; interrupt-names = "rx"; dma-coherent;
          clocks = <&clk 5>; clock-names = "core"; power-domains = <&clk 6>; firmware-name = "fw.bin";
          vdd-supply = <&rail>; reset-gpios = <&pins 12 1>; dmas = <&clk 1 2 3>; dma-names = "tx";
          nvmem-cells = <&fuse>; nvmem-cell-names = "speed"; memory-region = <&mem>; odd-supply = [01 02 03];
          kid { gpios = <&pins 13 0>; interrupts = <0 5 1>;
            nested { compatible = "arm,pl031"; reg = <0 0x4000 0 0x100>; iommus = <&clk 0x77>; }; };
          gone { status = "disabled"; gpios = <&pins 14 0>; }; };
        clk: clk { compatible = "qcom,test-gcc"; #clock-cells = <1>; #power-domain-cells = <1>; #dma-cells = <3>; #iommu-cells = <1>; };
        pins: pins { compatible = "qcom,test-tlmm"; #gpio-cells = <2>; };
        pmic { compatible = "qcom,test-rpmh-regulators"; rail: ldo1 { }; };
        fuses { compatible = "qcom,qfprom"; fuse: cell@0 { }; };
        reserved-memory { \(rootCells) ranges; mem: mem@8000 { reg = <0 0x8000 0 0x1000>; }; };
        off { compatible = "arm,pl011"; status = "disabled"; };
        """)
        var a = arena()
        var g = DeviceGraph(arena: &a)
        DeviceTreeGraph.build(t, into: &g)
        check(g.count == 7 && t[t.path("off")].device == -1 && t[t.path("reserved-memory")].device == -1)
        let u = Int(t[t.path("user")].device), clk = Int(t[t.path("clk")].device), pins = Int(t[t.path("pins")].device)
        let nested = Int(t[t.path("user/kid/nested")].device)
        check(Int(t[t.path("user/kid")].device) == u && Int(g[nested].parent) == u && g[u].parent == -1)
        let d = g[u].descriptor
        check(d.deviceClass == .serial && d.identity.name.matches("arm,pl011") && g[u].isCompatible("vendor,new-uart"))
        check(d.registers == mmio(0x1000, 0x100) && d.auxiliaryRegisters == mmio(0x2000, 0x100))
        check(g.registers(u, named: "c") == mmio(0x3000, 0x80) && g.resourceCount(u, .registers) == 3)
        check(d.dma.coherent && d.dma.translation == .identity && d.interrupt.number == 36)
        check(g.interrupt(u, named: "rx")?.trigger == .levelHigh && g.interrupt(u, named: "kid")?.number == 37)
        check(d.requirements.contains(.clocks) && d.requirements.contains(.powerDomain))
        check(d.requirements.contains(.firmware) && d.requirements.contains(.regulators))
        let n = g[nested].descriptor
        check(n.dma.translation == .iommu && n.dma.streamID == 0x77 && g.resourceCount(u, .dmaStream) == 0)
        let clock = g.resource(u, .clock, named: "core")!
        check(Int(clock.supplier) == clk && clock.value == 5 && clock.supplierHandle == t[t.path("clk")].phandle)
        let dma = g.resource(u, .dmaChannel, named: "tx")!
        check(dma.value == 1 && dma.extra == 2 && dma.third == 3)
        check(g.resource(u, .powerDomain, named: "power-domains")?.value == 6)
        let rail = g.resource(u, .regulator, named: "vdd-supply")!
        check(rail.supplier == t[t.path("pmic")].device && rail.supplierHandle == t[t.path("pmic/ldo1")].phandle)
        check(g.resourceCount(u, .regulator) == 1 && g.resourceCount(u, .gpio) == 2)
        let reset = g.resource(u, .gpio, named: "reset-gpios")!
        check(Int(reset.supplier) == pins && reset.value == 12 && reset.extra == 1)
        check(g.resource(u, .gpio, named: "kid")?.value == 13)
        check(g.resource(u, .nonvolatileCell, named: "speed")?.supplier == t[t.path("fuses")].device)
        check(g.resource(u, .memoryRegion)?.range == mmio(0x8000, 0x1000))
        let order = items(g.order).map { Int($0) }
        check(order.count == 7 && order.firstIndex(of: clk)! < order.firstIndex(of: u)! && order.firstIndex(of: u)! < order.firstIndex(of: nested)!)

        var small = DeviceGraph(arena: &a, devices: 2, resources: 3, edges: 2)
        DeviceTreeGraph.build(t, into: &small)
        check(small.count == 2 && small.overflowed && small.order.count == 2)
    }

    // MARK: Laptop

    static func processors(_ m: Machine, _ t: DeviceTreeIndex) {
        check(text(m.model) == "Test Laptop" && m.soc.family == .snapdragonX2Glymur)
        check(m.cpus.count == 3 && m.clusterCount == 2)
        check(m.cpus[1] == CPUCore(affinity: 0x100, cluster: 0, capacity: 512, performanceDomain: 4))
        check(m.cpus[2] == CPUCore(affinity: 0x10000, cluster: 1, capacity: 1024, performanceDomain: 5))
        check(items(m.idleStates) == [CPUIdleState(parameter: 4, entryMicroseconds: 180, exitMicroseconds: 320, residencyMicroseconds: 1000),
            CPUIdleState(parameter: 0x100_0054, entryMicroseconds: 2000, exitMicroseconds: 2100, residencyMicroseconds: 9000)])
        var a = arena()
        check(DeviceTreeMachine.operatingPoints(t, t.path("soc@0/gpu@3d00000"), arena: &a).count == 2)
        check(DeviceTreeMachine.operatingPoints(t, 0, arena: &a).count == 0)
    }

    static func fabric(_ m: Machine) {
        let f = m.fabric
        check(Int(f.pins) == m.device(at: 0xf10_0000) && f.pinCount == 249)
        check(array(f.reservedPins.bytes) == [4, 4, 44, 2].flatMap { be32($0) })
        check(f.sharedMemory == mmio(0xffe0_0000, 0x20_0000) && f.sharedLock.base == 0x1f4_0000 && f.sharedLockIndex == 3)
        check(f.resourceTable == mmio(0x81c6_0000, 0x2_0000) && f.doorbells.base == 0x3e0_4000)
        check(f.resourceController == mmio(0x1892_0000, 0x10000) && f.resourceOffset == 0xd00)
        check(m.registers(f.wakeController).base == 0xb22_0000 && f.performanceMemory == mmio(0x81e0_8780, 0x180))
        check(f.performanceBell == mmio(0x1998_0000, 0x8000) && f.performanceChannel == 3)
    }

    static func compute(_ m: Machine) {
        let gpu = m.engine(.gpu)!
        check(m.registers(gpu.device).base == 0x3d0_0000 && gpu.model == 0x4407_0001 && gpu.remote == -1)
        check(m.registers(gpu.manager).base == 0x3d6_c000)
        check(items(gpu.points.points) == [OperatingPoint(hertz: 310_000_000, level: 56, power: 900_000, latencyMicroseconds: 200),
            OperatingPoint(hertz: 1_850_000_000, level: 456, latencyMicroseconds: 50, peakKBps: 18_597_657)])
        let icc = (0..<4).map { text(m.graph.resource(Int(gpu.device), .interconnect, $0)!.name) }
        check(icc == ["gfx-mem", "gfx-mem", "cpu-cfg", "cpu-cfg"])

        check(items(m.remotes).map { $0.role } == [.systemControl, .audio, .compute] && m.remote(.modem) == nil)
        let cdsp = m.remote(.compute)!
        check(text(cdsp.firmware) == "qcom/test/cdsp.mbn" && text(cdsp.treeFirmware) == "qcom/test/cdsp_dtb.mbn")
        check(cdsp.memory == mmio(0x8d00_0000, 0x100_0000) && cdsp.treeMemory == mmio(0x8e00_0000, 0x8_0000))
        check(cdsp.peer == 5 && cdsp.stateIn == 500 && cdsp.stateOut == 501)
        check(cdsp.stateBell == 0x6_0002 && cdsp.messageBell == 0x6_0000)
        check(cdsp.watchdog == InterruptRoute(domain: .system, number: 137, trigger: .edgeRising))
        let s = cdsp.signals
        check([s.fatal, s.ready, s.handover, s.stopAcknowledged, s.stop] == [4, 5, 6, 7, 9])
        check(Int(cdsp.calls) == m.device("fastrpc") && text(cdsp.callChannel) == "fastrpcglink-apps-dsp" && cdsp.sessions == 3)
        check(!cdsp.prestarted && m.graph[Int(cdsp.calls)].descriptor.dma.streamID == 0x2401)
        let soccp = m.remote(.systemControl)!
        check(soccp.prestarted && soccp.firmware.isEmpty && soccp.peer == 19 && soccp.calls == -1 && soccp.sessions == 0)
        check(m.remote(.audio)!.messageBell == 0x3_0000 && m.remote(.audio)!.stateBell == 0x3_0002)
        check(m.compute.count == 3 && m.engine(.npu)!.remote == 2 && m.engine(.dsp)!.remote == 1)
        check(m.engine(.npu)!.device == cdsp.device && m.engine(.npu)!.points.count == 0)
    }

    static func pin(_ m: Machine, _ line: UInt32, low: Bool = false) -> MachinePin {
        MachinePin(controller: Int(m.fabric.pins), line: line, activeLow: low)
    }

    static func radios(_ m: Machine) {
        let w = m.wireless, b = m.bluetooth
        check(w.isPresent && w.pciID == 0x17cb_1107 && m.registers(w.bus).base == 0x1bf_0000)
        check(w.enable == pin(m, 117) && w.address == 0x0222_3344_5566)
        check(m.graph[Int(w.device)].descriptor.dma.coherent && !m.registers(w.device).isValid)
        check(b.isPresent && b.baud == 3_200_000 && m.registers(b.bus).base == 0xa9_8000)
        check(b.enable == pin(m, 116) && b.address == 0x0222_3344_5566 && b.pciID == 0)
        check(m.graph.resource(Int(b.bus), .pinState)?.supplier == m.fabric.pins)
    }

    static func inputs(_ m: Machine) {
        check(items(m.inputs).map { $0.kind } == [.touchscreen, .touchpad, .keyboard] && m.input(.pen) == nil)
        let touch = m.input(.touchscreen)!, pad = m.input(.touchpad)!, keys = m.input(.keyboard)!
        check(touch.i2c == MachineI2C(bus: m.device(at: 0xa8_0000), address: 0x14, hertz: 400_000))
        check(touch.descriptor == 1 && touch.powerOnMilliseconds == 200 && !touch.wakes)
        check(touch.interrupt.domain == .secondary && touch.interrupt.number == 51 && touch.interrupt.trigger == .levelLow)
        check(pad.i2c.address == 0x2c && pad.descriptor == 0x20 && pad.i2c.bus == keys.i2c.bus)
        check(keys.wakes && keys.interrupt.number == 67 && Int(keys.device) == m.device("keyboard@3a"))

        check(items(m.switches).map { $0.kind } == [.lid, .cameraPrivacy, .button] && m.sensorSwitch(.radio) == nil)
        let lid = m.sensorSwitch(.lid)!
        check(lid.pin == pin(m, 92, low: true) && lid.wakes && lid.code == 0)
        check(m.sensorSwitch(.cameraPrivacy)!.pin == pin(m, 99, low: true) && !m.sensorSwitch(.cameraPrivacy)!.wakes)
        check(m.sensorSwitch(.button)!.code == 115 && m.sensorSwitch(.button)!.pin == pin(m, 97))
        check(Int(m.powerButton) == m.device("pwrkey"))
        // The SPMI bus below the arbiter owns the interrupts of its children.
        let irq = m.graph.resource(Int(m.powerButton), .interrupt)!
        check(irq.route.domain == .secondary && irq.third == 0x13 && Int(irq.supplier) == m.device(at: 0xc40_0000))
        check(SPMIInterrupt(irq)?.line == 0x001307)
    }

    static func ports(_ m: Machine) {
        check(m.ports.count == 2 && m.port(.leftFront) == nil)
        let p = m.port(.leftRear)!
        check(p.index == 0 && Int(p.connector) == m.device("connector@0"))
        check(m.registers(p.usb).base == 0xa60_0000 && m.registers(p.display).base == 0xaf5_4000)
        check(p.canHost && p.canDevice && p.canCharge && p.canSupply)
        let q = m.port(.right)!
        check(q.index == 2 && m.registers(q.usb).base == 0xa00_0000 && q.display == -1)
        check(q.canHost && !q.canDevice && !q.canCharge && q.canSupply)

        let d = m.display
        check(m.registers(d.controller).base == 0xae0_1000 && m.registers(d.output).base == 0xaf6_c000)
        check(Int(d.panel) == m.device("panel") && Int(d.backlight) == m.device("backlight"))
        check(d.enable == pin(m, 18) && d.externalOutputs == 1)

        check(Int(m.soundCard) == m.device("sound"))
        check(items(m.audio) == [AudioEndpoint(.speaker, capture: false, channels: 3),
            AudioEndpoint(.microphone, capture: true, channels: 2),
            AudioEndpoint(.display, capture: false, connected: false)])
    }

    static func platform(_ m: Machine) {
        check(Int(m.secureWorld) == m.device("scm") && Int(m.clock) == m.device("rtc@6100"))
        check(Int(m.battery) == m.device("pmic-glink"))

        check(items(m.zones).map { text($0.name) } == ["cpu-thermal", "gpu-thermal", "pmic-thermal"])
        let c = m.zones[0], g = m.zones[1], p = m.zones[2]
        check(m.registers(c.sensor).base == 0xc22_c000 && c.index == 5)
        check([c.active, c.passive, c.critical, c.hysteresis] == [60000, 90000, 110000, 2000] && c.cooledCore == 2 && c.cooled == -1)
        check(g.passive == 100000 && g.active == 0 && g.cooled == m.engine(.gpu)!.device && g.cooledCore == -1)
        check(Int(p.sensor) == m.device("temp-alarm@a00") && p.index == 0 && p.critical == 125000 && p.cooled == -1)

        check(items(m.supplies).map { text($0.name) } == ["vreg_l1b", "vreg_l2b", "VREG_EDP", "VREG_LOW", "vreg_pmu_aon"])
        let s = items(m.supplies)
        check(s[0].limits == RegulatorLimits(minimum: 1_800_000, maximum: 1_800_000, alwaysOn: true) && s[0].handle == 0)
        check(text(s[1].node) == "ldo2" && text(s[1].group) == "b" && Int(s[1].device) == m.device("regulators-0"))
        check(s[1].limits == RegulatorLimits(minimum: 1_200_000, maximum: 1_800_000) && !s[1].bootOn && !s[1].enable.isPresent)
        check(s[2].bootOn && s[2].enable == pin(m, 70) && s[2].group.isEmpty)
        check(s[3].enable == pin(m, 71, low: true) && s[4].limits == RegulatorLimits(minimum: 0, maximum: .max))
        check(text(m.supply(handle: s[1].handle)!.name) == "vreg_l2b" && m.supply(handle: 0) == nil && m.supply(handle: 1) == nil)
        check(text(m.supply(of: Int(m.input(.touchscreen)!.device), "vdd-supply")!.name) == "vreg_l2b")
        check(text(m.supply(of: Int(m.display.panel), "power-supply")!.name) == "VREG_EDP")
        check(m.supply(of: Int(m.display.panel), "vdd-supply") == nil)
    }

    static func dependencies(_ m: Machine) {
        check(m.graph.order.count == m.graph.count && m.graph.brokenCycles == 0)
        check(items(m.graph.edges).allSatisfy { m.order(Int($0.supplier)) < m.order(Int($0.consumer)) })
        func before(_ chain: [Int]) {
            for (x, y) in zip(chain, chain.dropFirst()) { check(m.order(x) < m.order(y), "\(x) before \(y)") }
        }
        let gcc = m.device(at: 0x10_0000), gpu = m.device(at: 0x3d0_0000)
        check(gpu < gcc)
        before([gcc, m.device(at: 0x3d6_c000), gpu])
        before([m.device("power-controller"), Int(m.remote(.compute)!.device), m.device("fastrpc")])
        before([m.device(at: 0x3e0_4000), m.device("smp2p-cdsp"), Int(m.remote(.compute)!.device)])
        before([m.device("regulators-0"), m.device("wcn7850-pmu"), Int(m.wireless.device)])
        before([gcc, m.device(at: 0x1bf_0000), Int(m.graph[Int(m.wireless.device)].parent), Int(m.wireless.device)])
        before([gcc, m.device(at: 0xa8_0000), Int(m.input(.touchscreen)!.device)])
        before([Int(m.fabric.pins), m.device("gpio-keys")])
        before([m.device("regulator-edp"), Int(m.display.panel)])
    }

    static func summary(_ m: Machine) {
        let lines = m.summary.split(separator: "\n").map(String.init)
        for want in [
            "MACHINE cpu cores=3 clusters=2 idle=2 domains=2",
            "MACHINE security tpm=trusted-app secure-world=1 iommu=1",
            "MACHINE gpu at=0x3d00000 model=0x44070001 points=2 min-mhz=310 max-mhz=1850",
            "MACHINE npu at=0x32300000 sessions=3",
            "MACHINE remote role=soccp peer=19 memory=0x88000000 prestarted",
            "MACHINE radio wifi=0x17cb1107 wifi-bus=0x1bf0000 wifi-pin=117 bt-bus=0xa98000 baud=3200000 bt-pin=116",
            "MACHINE display controller=0xae01000 output=0xaf6c000 panel=samsung,atna40hq08 external=1",
            "MACHINE camera count=2 infrared=1 isp=1 light-pin=111",
            "MACHINE audio speaker=3 microphone=2 display=2",
            "MACHINE switch lid=92 camera-privacy=99 button=97",
            "MACHINE port index=0 at=left-rear usb=0xa600000 dp=0xaf54000 dual-role",
            "MACHINE storage pcie=0x1b40000 lanes=4",
            "MACHINE platform battery=1 rtc=1 ec=0x70 zones=3 supplies=5",
        ] { check(lines.contains(want), want + "\n" + m.summary) }
        check(lines.count == 20)
        check(rendered { m.write(to: &$0, prefix: "OS:") }.hasPrefix("OS:MACHINE cpu"))
    }

    static func boardProfile(_ m: Machine) {
        let p = m.profile
        check(p.board == .lenovoYogaSlim7xGen11 && p.hasBattery && text(p.firmwareDirectory) == "qcom/glymur/LENOVO/83QR/")
        check(m.tpm == .trustedApplication && m.tpmDevice == -1)
        check(p.location(usb: 0xa80_0000) == .leftFront && p.location(usb: 0x1234) == .unknown)
        check(m.storage.count == 1 && m.storage[0].behindPCI && m.storage[0].lanes == 4)
        check(m.registers(m.storage[0].device).base == 0x1b4_0000 && m.storage[0].reset == pin(m, 152, low: true))
        check(m.embeddedController == MachineI2C(bus: m.device(at: 0xa8_4000), address: 0x70, hertz: 400_000))
        check(m.embeddedControllerPin == pin(m, 66) && items(m.cameras).map { $0.infrared } == [false, true])
        check(items(m.cameras).allSatisfy { $0.sensor == -1 && m.registers($0.processor).base == 0xacb_7000 && $0.light == pin(m, 111) })

        let (other, _) = discover(laptop("vendor,unknown-board"))
        check(other.profile.board == .unknown && other.soc.family == .snapdragonX2Glymur && other.tpm == .unknown)
        check(other.storage.count == 0 && other.cameras.count == 0 && !other.embeddedController.isPresent)
        check(!other.embeddedControllerPin.isPresent && items(other.ports).allSatisfy { $0.location == .unknown })
        check(other.remotes.count == 3 && other.inputs.count == 3)

        let none = BoardProfile(.unknown), old = BoardProfile(.lenovoYogaSlim7xGen9)
        check(!none.hasBattery && none.storageHost == 0 && none.embeddedControllerPin == nil && none.location(usb: 0xa60_0000) == .unknown)
        check(old.hasBattery && old.cameras == 0 && BoardProfile(.asusZenbookA16).hasBattery)
    }

    // MARK: Other layouts

    static func fallbacks() {
        let (bare, _) = discover("")
        check(bare.graph.count == 0 && bare.cpus.count == 0 && bare.clusterCount == 0 && bare.soc.family == .unknown)
        check(!bare.wireless.isPresent && !bare.bluetooth.isPresent && bare.engine(.gpu) == nil)
        check(bare.summary == "MACHINE cpu cores=0 clusters=0 idle=0 domains=0\nMACHINE security tpm=none secure-world=0 iommu=0\n"
              + "MACHINE platform battery=0 rtc=0 zones=0 supplies=0\n")
        check(discover("compatible = \"qcom,board\", \"qcom,x1e80100\";").0.soc.family == .snapdragonX1)
        check(discover("compatible = \"nvidia,board\", \"nvidia,tegra234\";").0.soc.family == .nvidiaTegra234)

        let (m, _) = discover("""
        \(rootCells) compatible = "lenovo,yoga-slim7x-gen11", "qcom,glymur";
        panel { compatible = "edp-panel"; \(link("pin", "pout")) };
        cpus { #address-cells = <1>; #size-cells = <0>;
          cpu@0 { device_type = "cpu"; reg = <0>; clocks = <&clk 3>; cpu-idle-states = <&s0 &s1 &s2>; power-domains = <&pd>; };
          cpu@101 { device_type = "cpu"; reg = <0x101>; };
          idle-states { s0: s0 { arm,psci-suspend-param = <0x40000003>; local-timer-stop; };
            s1: s1 { compatible = "arm,idle-state"; }; s2: s2 { arm,psci-suspend-param = <9>; status = "disabled"; }; }; };
        psci { compatible = "arm,psci-1.0"; pd: pd { #power-domain-cells = <0>; power-domains = <&up>; };
          up: up { #power-domain-cells = <0>; domain-idle-states = <&s3>; }; };
        s3: s3 { arm,psci-suspend-param = <0x41000044>; };
        clk: clk { compatible = "qcom,test-gcc"; #clock-cells = <1>; #mbox-cells = <1>; };
        pins: pins { compatible = "qcom,test-tlmm"; gpio-controller; #gpio-cells = <2>; ngpios = <100>; };
        reserved-memory { \(rootCells) ranges; mem: mem { \(reg(0x8000_0000)) }; };
        smem { compatible = "qcom,smem"; memory-region = <&mem>; };
        scmi { compatible = "arm,scmi"; mboxes = <&box 2>; mbox-names = "tx"; };
        box: box { compatible = "brcm,bcm2835-mbox"; \(reg(0x5000)) #mbox-cells = <1>; };
        tpm { compatible = "tcg,tpm-tis-mmio"; \(reg(0x6000)) };
        mmc { compatible = "qcom,sdhci-msm-v5"; \(reg(0x7000)) bus-width = <8>; };
        usb { compatible = "generic-xhci"; \(reg(0xa80_0000)) usb-role-switch; };
        fb { compatible = "simple-framebuffer"; \(reg(0x9000_0000)) };
        displayport@a000 { compatible = "qcom,test-dp"; \(reg(0xa000)) \(link("pout", "pin")) };
        displayport@b000 { compatible = "qcom,test-dp"; \(reg(0xb000)) };
        gp { compatible = "qcom,test-gpdsp-pas"; \(reg(0xc000)) glink-edge { mboxes = <&box 6>; qcom,remote-pid = <30>; }; };
        bpmp { compatible = "nvidia,tegra186-bpmp"; };
        uart { compatible = "qcom,geni-uart"; \(reg(0xd000)) bt { compatible = "qcom,wcn6855-bt"; enable-gpios = <&pins 8 1>; }; };
        i2c { compatible = "qcom,geni-i2c"; \(reg(0xe000)) #address-cells = <1>; #size-cells = <0>;
          ec@76 { compatible = "lenovo,yoga-slim7x-gen11-ec"; reg = <0x76>; };
          sensor@36 { compatible = "raspberrypi,rp1-cfe"; reg = <0x36>; };
          hid@400 { compatible = "hid-over-i2c"; reg = <0x400>; }; };
        keys { compatible = "gpio-keys";
          \([1, 2, 3, 4].map { "k\($0) { gpios = <&pins \($0) 0>; linux,input-type = <5>; linux,code = <\($0)>; };" }.joined()) };
        card { compatible = "qcom,test-sndcard"; audio-routing = "Headphone Jack", "HPHL", "AMIC2", "MIC BIAS2",
          "MIC BIAS2", "Headset Mic", "VA SWR", "Int Mic", "dangling"; };
        """)
        check(m.cpus.count == 2 && m.cpus[0].performanceDomain == 3 && m.cpus[1].performanceDomain == 1)
        check(items(m.idleStates).map { $0.parameter } == [0x4000_0003, 0x4100_0044] && m.idleStates[0].stopsLocalTimer)
        check(m.fabric.pinCount == 100 && m.fabric.sharedMemory.base == 0x8000_0000)
        check(m.fabric.performanceBell.base == 0x5000 && m.fabric.performanceChannel == 2)
        check(m.tpm == .fifo && Int(m.tpmDevice) == m.device("tpm"))
        check(m.storage.count == 1 && !m.storage[0].behindPCI && m.storage[0].lanes == 8)
        check(m.ports.count == 1 && m.ports[0].canDevice && m.ports[0].connector == -1 && m.ports[0].location == .leftFront)
        check(Int(m.display.controller) == m.device("fb") && m.registers(m.display.output).base == 0xa000)
        check(m.display.externalOutputs == 1 && m.remotes.count == 1 && m.remotes[0].role == .generalPurpose && m.remotes[0].peer == 30)
        check(m.remotes[0].messageBell == 6 && m.remotes[0].signals.ready == 1 && m.remotes[0].watchdog.domain == .none)
        check(m.bluetooth.baud == 115_200 && m.bluetooth.enable == pin(m, 8, low: true))
        check(m.embeddedController == MachineI2C(bus: m.device("i2c"), address: 0x76, hertz: 100_000))
        check(m.cameras.count == 1 && m.cameras[0].i2c.address == 0x36 && m.cameras[0].processor == -1)
        check(m.inputs.count == 1 && m.inputs[0].kind == .unknown && !m.inputs[0].i2c.isPresent)
        check(items(m.switches).map { $0.kind } == [.tabletMode, .headphone, .radio, .microphone])
        check(items(m.audio) == [AudioEndpoint(.microphone, capture: true, channels: 2),
                                 AudioEndpoint(.headset, capture: false, connected: false),
                                 AudioEndpoint(.headset, capture: true, channels: 1, connected: false)])

        let (n, _) = discover("""
        \(rootCells)
        mdss { compatible = "qcom,test-mdss"; \(reg(0x1000)) displayport@2000 { compatible = "qcom,test-dp"; \(reg(0x2000)) };
          aux-bus { panel { compatible = "edp-panel"; }; }; };
        card { compatible = "qcom,test-sndcard"; audio-routing = "Headphones", "HPL"; };
        connector { compatible = "usb-c-connector"; power-role = "sink"; data-role = "device"; };
        """)
        check(Int(n.display.output) == n.device("mdss") && n.display.externalOutputs == 1)
        check(items(n.audio) == [AudioEndpoint(.headphone, capture: false, connected: false)])
        check(!n.ports[0].canHost && n.ports[0].canDevice && n.ports[0].canCharge && !n.ports[0].canSupply && n.ports[0].usb == -1)
    }

    static func overflow() {
        let (m, _) = discover((0..<10).map { "mmc\($0) { compatible = \"qcom,ufshc\"; };" }.joined())
        check(m.storage.count == 8 && m.overflowed && m.summary.hasSuffix(" overflow\n"))
        let (r, _) = discover((0..<9).map { "r\($0) { compatible = \"qcom,test-cdsp-pas\"; };" }.joined())
        check(r.remotes.count == 8 && r.compute.count == 8 && r.overflowed)
        let states = (0..<9).map { "s\($0): s\($0) { arm,psci-suspend-param = <\($0)>; };" }.joined()
        let refs = (0..<9).map { "&s\($0)" }.joined(separator: " ")
        let (i, _) = discover("cpus { #address-cells = <1>; #size-cells = <0>; cpu@0 { device_type = \"cpu\"; reg = <0>; cpu-idle-states = <\(refs)>; }; }; \(states)")
        check(i.idleStates.count == 8 && i.overflowed)
        let (c, _) = discover("cpus { #address-cells = <1>; #size-cells = <0>;"
            + (0..<70).map { "cpu@\($0) { device_type = \"cpu\"; reg = <\($0)>; };" }.joined() + "};")
        check(c.cpus.count == 64 && c.overflowed)

        var a = arena(0)
        var empty = Machine(graph: DeviceGraph(arena: &a), arena: &a)
        check(empty.overflowed && empty.registers(0) == MMIORange() && empty.registers(-1) == MMIORange())
        empty.overflowed = false
        empty.append(MachinePort(index: 0))
        check(empty.overflowed && empty.ports.count == 0)
        check(!MachinePin().isPresent && MachinePin(controller: 0, line: 1).isPresent && !MachineI2C().isPresent)
        check(MachineI2C(bus: 0, address: 1).hertz == 400_000 && MachinePort(index: 1).canHost)
        check(Set((0..<7).map { text(MachineSwitchKind(rawValue: $0)!.label) }).count == 7)
        check(Set((0..<9).map { text(PortLocation(rawValue: $0)!.label) }).count == 9 && text(PortLocation.rightRear.label) == "right-rear")
    }

    static func governor() {
        var z = MachineThermalZone(name: GraphText("z"), sensor: 0, index: 0)
        check(z.governor() == nil)
        z.critical = 250_000; check(z.governor() == nil)
        z.critical = 110_000
        var g = z.governor()!
        check(g.passiveMilliC == 95_000 && g.activeMilliC == 75_000 && g.levels == 8 && g.hysteresisMilliC == 0)
        check(g.update(50_000) == .cool(level: 0) && g.update(100_000) == .throttle(level: 8) && g.update(110_000) == .shutdown)
        z.passive = 90_000; z.active = 60_000; z.hysteresis = 90_000
        g = z.governor(levels: 4)!
        check(g.passiveMilliC == 90_000 && g.activeMilliC == 60_000 && g.hysteresisMilliC == 20_000 && g.levels == 4)
        z.passive = 120_000; z.active = 99_000; z.hysteresis = -5
        g = z.governor()!
        check(g.passiveMilliC == 95_000 && g.activeMilliC == 75_000 && g.hysteresisMilliC == 0 && z.governor(levels: 0) == nil)
    }

    // MARK: Policy

    static func policy() {
        var p = MachinePolicy(storage: storage(16))
        p.info.fullCapacity = 100
        func on(_ e: MachineEvent) -> [MachineAction] {
            p.handle(e)
            var out: [MachineAction] = []
            while true { let a = p.next(); if a == .none { return out }; out.append(a) }
        }
        func charge(_ percent: UInt32, plugged: Bool = false) -> MachineEvent {
            var r = BatteryReading()
            r.remaining = percent; r.external = plugged; r.charging = plugged; r.discharging = !plugged
            return .battery(r)
        }
        check(p.next() == .none && p.cameraAllowed && !p.cameraLight)

        check(on(.camera(streaming: true)) == [.cameraLight(on: true)] && p.streaming)
        check(on(.lid(closed: true)) == [.suspend, .cameraAllowed(false), .cameraLight(on: false)] && p.asleep && p.lidClosed)
        check(on(.lid(closed: true)) == [])
        check(on(.lid(closed: false)) == [.wake, .internalDisplay(on: true), .cameraAllowed(true), .cameraLight(on: true)])
        check(on(.cameraPrivacy(on: true)) == [.cameraAllowed(false), .cameraLight(on: false)] && p.privacy)
        check(on(.camera(streaming: false)) == [] && on(.cameraPrivacy(on: false)) == [.cameraAllowed(true)])
        check(on(.powerButton) == [.suspend, .cameraAllowed(false)] && on(.powerButton) == [.wake, .cameraAllowed(true)])

        check(on(.externalDisplay(attached: true)) == [] && p.docked)
        check(on(.lid(closed: true)) == [.internalDisplay(on: false), .cameraAllowed(false)] && !p.asleep)
        check(on(.externalDisplay(attached: false)) == [.suspend] && p.asleep)
        check(on(.lid(closed: false)) == [.wake, .internalDisplay(on: true), .cameraAllowed(true)])
        p.suspendOnLid = false
        check(on(.lid(closed: true)) == [.internalDisplay(on: false), .cameraAllowed(false)])
        check(on(.externalDisplay(attached: false)) == [] && !p.asleep)
        check(on(.lid(closed: false)) == [.internalDisplay(on: true), .cameraAllowed(true)])

        check(on(charge(80)) == [])
        check(on(charge(15)) == [.performance(.powerSave)])
        check(on(charge(9)) == [.lowBattery] && on(charge(8)) == [])
        check(on(charge(4)) == [.hibernate] && on(charge(1)) == [.powerOff])
        check(on(charge(1, plugged: true)) == [.performance(.onDemand)])
        check(on(charge(8)) == [.performance(.powerSave), .lowBattery])

        check(on(.thermal(.throttle(level: 3))) == [.throttle(level: 3)])
        check(on(.thermal(.cool(level: 1))) == [.throttle(level: 0)] && on(.thermal(.shutdown)) == [.powerOff])

        p = MachinePolicy(storage: storage(2))
        for l in 1...5 { p.handle(.thermal(.throttle(level: UInt32(l)))) }
        p.handle(.thermal(.shutdown))
        check(p.next() == .powerOff && p.next() == .none)
        p = MachinePolicy(storage: UnsafeMutableBufferPointer(start: nil, count: 0))
        p.handle(.thermal(.shutdown))
        check(p.next() == .none)
    }

    // MARK: Bad input

    static func attempt(_ blob: [UInt8], _ block: UnsafeMutableRawBufferPointer) -> Machine? {
        var a = StorageArena(block)
        guard let t = DeviceTreeInventory(keep(blob)), let (m, i) = DeviceTreeMachine.discover(t, arena: &a) else { return nil }
        for n in 0..<i.count { _ = i.range(n); _ = i.rawRange(n, 1); i.forEachInterrupt(n) { _, _, _, _ in } }
        _ = m.summary
        return m
    }

    static func malformed(_ source: TreeSource) {
        let block = bytes(DeviceTreeMachine.suggestedBytes)
        func raw(_ build: (inout TreeSource) -> Void) -> Machine? {
            var s = TreeSource()
            build(&s)
            return attempt(s.blob, block)
        }
        check(raw { _ in } == nil && raw { $0.end() } == nil && raw { $0.begin("") } == nil)
        check(raw { $0.begin(""); $0.begin("a"); $0.end() } == nil)
        check(raw { $0.begin(""); $0.token(7); $0.end() } == nil)
        check(raw { $0.begin(""); $0.token(3, 0xffff_ffff, 0); $0.end() } == nil)
        check(raw { $0.token(1, 0x4141_4141) } == nil)
        check(raw { for _ in 0..<40 { $0.begin("n") }; for _ in 0..<40 { $0.end() } } == nil)
        check(raw { $0.token(4); $0.begin(""); $0.token(4); $0.property("model", Array("x".utf8) + [0]); $0.token(4); $0.end() }
              .map { text($0.model) } == "x")
        check(raw { $0.begin(""); $0.token(3, 4, 0x1000, 0); $0.end() } != nil)
        check(raw { $0.begin(""); $0.property("", be32(1)); $0.begin("d"); $0.property("compatible", Array("arm,pl011".utf8));
                    $0.property("", be32(1)); $0.end(); $0.end() }?.graph.count == 1)

        // Every prefix of the structure block is refused.
        let small = TreeSource("\(rootCells) a: a { compatible = \"arm,pl011\"; \(reg(0x1000)) b { clocks = <&a>; }; };")
        for n in stride(from: 0, to: small.structure.count, by: 4) {
            var cut = small
            cut.structure = Array(small.structure[0..<n])
            check(attempt(cut.blob, block) == nil, "cut at \(n)")
        }

        // Hostile values in every property the discovery reads.
        let hostile = """
        #address-cells = <0xffffffff>; #size-cells = <0xffffffff>;
        cpus { cpu@0 { device_type = "cpu"; reg = <0xffffffff 0xffffffff>; phandle = <1>; power-domains = <2>;
          power-domain-names = "psci"; clocks = <2 0xffffffff>; cpu-idle-states = <1 2 0 77>; }; cpu@1 { device_type = "cpu"; reg = [01]; }; };
        psci { compatible = "arm,psci-1.0"; pd { phandle = <2>; #power-domain-cells = <0xffffffff>; power-domains = <3>;
          domain-idle-states = <4>; }; up { phandle = <3>; power-domains = <2>; }; };
        s { phandle = <4>; arm,psci-suspend-param = <1>; };
        bus { ranges = <1 2 3>; #address-cells = <0>; #size-cells = <0>;
          gpu { compatible = "qcom,adreno", "qcom,adreno"; reg = <1 2 3 4>; operating-points-v2 = <5>; qcom,gmu = <5>;
            interrupts-extended = <5 5 5>; phandle = <5>; #interrupt-cells = <0xffffffff>; clocks = <0 0 5>;
            port { endpoint { phandle = <6>; remote-endpoint = <6>; }; }; t { opp-hz = [01 02]; }; }; };
        w { compatible = "pci17cb,1107"; vdd-supply = [01]; x-supply = <0>; local-mac-address = [01]; wlan-enable-gpios = <5>; };
        r { compatible = "qcom,test-adsp-pas"; memory-region = <77>; qcom,smem-states = <5 99>; qcom,smem-state-names = "stop";
          #qcom,smem-state-cells = <1>; glink-edge { mboxes = <5>; fastrpc { c { }; }; }; };
        rsc { compatible = "qcom,rpmh-rsc"; qcom,drv-id = <0xffffffff>; reg = <1>; };
        c { compatible = "usb-c-connector"; reg = <0xffffffff>; endpoint { remote-endpoint = <6>; }; };
        snd { compatible = "qcom,test-sndcard"; audio-routing = [00 00 41]; };
        thermal-zones { z { thermal-sensors = <5>; trips { t { temperature = <0x80000000>; hysteresis = <0x7fffffff>; type = "critical"; };
          u { type = "hot"; }; }; cooling-maps { m { cooling-device = <1>; }; n { }; }; }; y { thermal-sensors = [01]; }; };
        """
        let h = attempt(TreeSource(hostile).blob, block)!
        check(h.idleStates.count <= 8 && h.engine(.gpu)?.points.count == 0 && h.ports.count == 1)
        check(items(h.zones).allSatisfy { $0.governor() == nil })

        // Corrupt property values of the laptop tree. Discovery must survive.
        let good = source.blob, st = source.structure
        var values: [Int] = [], o = 0
        while o < st.count {
            switch getBE(st, o) {
            case 1: o += 4; while st[o] != 0 { o += 1 }; o = (o + 4) & ~3
            case 3: let n = getBE(st, o + 4); values += stride(from: 0, to: n - 3, by: 4).map { 68 + o + $0 }; o += 12 + ((n + 3) & ~3)
            default: o += 4
            }
        }
        var seed: UInt32 = 12345
        func next(_ n: Int) -> Int { seed = seed &* 1_664_525 &+ 1_013_904_223; return Int(seed >> 8) % n }
        let words = [0, 1, 2, 4, 0x400, 0x3fd, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff]
        for round in 0..<40 {
            var bad = good
            for _ in 0...round { let v = values[next(values.count)]; bad.replaceSubrange(v..<v + 4, with: be32(words[next(words.count)])) }
            let m = attempt(bad, block)
            check(m != nil && m!.graph.order.count == m!.graph.count, "round \(round)")
        }
    }

    static func arenas(_ source: TreeSource, used: Int) {
        let block = bytes(used + 64)
        func sized(_ n: Int) -> UnsafeMutableRawBufferPointer { UnsafeMutableRawBufferPointer(rebasing: block[0..<n]) }
        let blob = source.blob
        var a = arena(16)
        check(DeviceTreeIndex(tree(blob), arena: &a) == nil && a.exhausted)
        for n in [0, 1, 64, 4096, used / 4, used / 2, used - 4096, used - 2048, used - 1024, used - 16, used - 1] {
            check(attempt(blob, sized(n)) == nil, "arena of \(n)")
        }
        check(attempt(blob, sized(used))?.cpus.count == 3)
    }
}
