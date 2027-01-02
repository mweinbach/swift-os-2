import SwiftOSDriverCore
import SwiftOSFirmware
import SwiftOSVulkan

/// Reaches the GPU driver where it lives, so the Vulkan device stays small.
struct CoreGPUHandle: ComputeBackend {
    let k: UnsafeMutablePointer<BringUpGPU>
    let info: ComputeEngineInfo
    init(_ k: UnsafeMutablePointer<BringUpGPU>) { self.k = k; info = k.pointee.gpu.info }

    func powerUp() -> DriverStatus { k.pointee.gpu.powerUp() }
    func powerDown() -> DriverStatus { k.pointee.gpu.powerDown() }
    func createContext() -> UInt32? { k.pointee.gpu.createContext() }
    func destroyContext(_ c: UInt32) { k.pointee.gpu.destroyContext(c) }
    func map(context: UInt32, address: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        k.pointee.gpu.map(context: context, address: address, physical: physical, length: length, access: access)
    }
    func unmap(context: UInt32, address: UInt64, length: UInt64) -> DriverStatus {
        k.pointee.gpu.unmap(context: context, address: address, length: length)
    }
    func submit(_ s: ComputeSubmission) -> DriverStatus { k.pointee.gpu.submit(s) }
    func completed(queue: UInt16) -> UInt64 { k.pointee.gpu.completed(queue: queue) }
    func takeFault() -> ComputeFault { k.pointee.gpu.takeFault() }
    func recover() -> DriverStatus {
        if let me = BringUpDrivers.current {
            let diag = k.pointee.gpu.diagnostics
            me.line { diag.describe(&$0) }
            if let f = k.pointee.gpu.iommu.lastFault { me.block { f.describe(&$0) } }
        }
        return k.pointee.gpu.recover()
    }
}

typealias CoreVulkan = VulkanDevice<CoreGPUHandle, BringUpDeviceDMA, BringUpDriverClock>

/// The GPU, kept for as long as the system runs. A Vulkan device is opened
/// for each piece of work and closed after it, which powers the GPU down.
struct BringUpVulkan {
    var gpu: UnsafeMutablePointer<BringUpGPU>
    var storage: UnsafeMutableRawBufferPointer
    var slot: UnsafeMutablePointer<CoreVulkan>
    var open = false
    var passed = 0
    var ran = 0
    /// The last frame rendered, kept for `screen gpu`.
    var frame: DMABuffer?
    var frameExtent = VkExtent2D(0, 0)
    var framePitch = 0
    var frameBGRA = true
}

/// Flips swapchain images onto the built-in panel.
struct BringUpPresenter: VkPresenter {
    let display: UnsafeMutablePointer<BringUpDisplay>
    let original: ScanoutSurface
    var last: DMABuffer?
    var pitch: UInt32 = 0

    var extent: VkExtent2D { VkExtent2D(original.width, original.height) }
    var format: VkFormat { original.format == .xrgb8888 ? .b8g8r8a8Unorm : .r8g8b8a8Unorm }

    func allocate(bytes: Int) -> DMABuffer? { display.pointee.screen.engine.dma.allocate(bytes: bytes) }
    func free(_ b: DMABuffer) { display.pointee.screen.engine.dma.free(b) }
    mutating func present(_ b: DMABuffer, extent: VkExtent2D, rowPitch: UInt32) -> Bool {
        guard let s = ScanoutSurface(DMABuffer(cpu: b.cpu, physical: b.physical), original.format, extent.width, extent.height,
                                     stride: rowPitch) else { return false }
        last = b; pitch = rowPitch
        return display.pointee.show(s) == .success
    }
    func restore() -> Bool {
        if display.pointee.show(original) == .success { return true }
        BringUpDrivers.current?.requireReset()
        return false
    }
}

extension BringUpDrivers {
    func startVulkan(_ k: UnsafeMutablePointer<BringUpGPU>) -> Bool {
        let dma = BringUpDeviceDMA(limit: 1 << 40)
        guard let base = table(CoreVulkan.self, 1).baseAddress, let mem = dma.allocate(bytes: VulkanConfiguration().storageBytes, alignment: 4096),
              let v = place(BringUpVulkan(gpu: k, storage: mem.cpu, slot: base)) else { return failed("VULKAN", "memory", .exhausted) }
        guard keep("vulkan", v, stop: { c in
            guard let me = BringUpDrivers.current else { return false }
            let v = c.assumingMemoryBound(to: BringUpVulkan.self)
            me.closeVulkan(v)
            me.d.pointee.shared.vulkan = nil
            return me.stopGPU(v.pointee.gpu)
        }) else { dma.free(mem); return false }
        d.pointee.shared.vulkan = v
        let ok = testVulkan(v)
        if wants("demo") { _ = showDemo(v, seconds: 6) }
        return ok
    }

    func openVulkan(_ v: UnsafeMutablePointer<BringUpVulkan>) -> UnsafeMutablePointer<CoreVulkan>? {
        closeVulkan(v)
        Bytes.zero(v.pointee.storage)
        guard let made = CoreVulkan(backend: CoreGPUHandle(v.pointee.gpu), dma: BringUpDeviceDMA(limit: 1 << 40), clock: clock,
                                    storage: v.pointee.storage) else {
            let diag = v.pointee.gpu.pointee.gpu.diagnostics
            line { diag.describe(&$0) }
            failed("VULKAN", "open")
            return nil
        }
        v.pointee.slot.initialize(to: made)
        v.pointee.open = true
        return v.pointee.slot
    }

    func closeVulkan(_ v: UnsafeMutablePointer<BringUpVulkan>) {
        guard v.pointee.open else { return }
        v.pointee.slot.pointee.destroy()
        v.pointee.open = false
    }

    func testVulkan(_ v: UnsafeMutablePointer<BringUpVulkan>) -> Bool {
        v.pointee.passed = 0; v.pointee.ran = 0
        guard var dev = openVulkan(v) else { return false }
        defer { closeVulkan(v) }
        let p = dev.pointee.properties, mhz = Int(v.pointee.gpu.pointee.gpu.kilohertz / 1000)
        report("VULKAN") { w in w.kv("chip", hex: UInt64(p.deviceID)); w.kv("mhz", mhz) }
        let n = VulkanSelfTest<CoreGPUHandle, BringUpDeviceDMA, BringUpDriverClock>.stages
        var i = 0
        while i < n {
            // A stage that hangs the GPU costs only that stage.
            if dev.pointee.lost { guard let again = openVulkan(v) else { break }; dev = again }
            v.pointee.ran += 1
            if VulkanSelfTest.run(dev, mask: 1 << i, report: { c in report("VULKAN") { c.describe(&$0) } }) { v.pointee.passed += 1 }
            pushTrace()
            i += 1
        }
        let passed = v.pointee.passed
        report("VULKAN") { w in w.kv("passed", passed); w.kv("of", n) }
        return passed == n
    }

    func keepFrame(_ v: UnsafeMutablePointer<BringUpVulkan>, _ b: DMABuffer, _ e: VkExtent2D, pitch: Int, bgra: Bool) {
        let dma = BringUpDeviceDMA(limit: 1 << 40), n = pitch * Int(e.height)
        if let f = v.pointee.frame, f.cpu.count < n { dma.free(f); v.pointee.frame = nil }
        if v.pointee.frame == nil { v.pointee.frame = dma.allocate(bytes: n, alignment: 4096) }
        guard let f = v.pointee.frame else { return }
        dma.syncForCPU(b)
        _ = Bytes.move(Bytes.part(Bytes.frozen(b.cpu), 0, n), into: f.cpu)
        v.pointee.frameExtent = e; v.pointee.framePitch = pitch; v.pointee.frameBGRA = bgra
    }

    /// Animates the demo scene on the panel, or renders it off screen when
    /// the display driver is not running.
    func showDemo(_ v: UnsafeMutablePointer<BringUpVulkan>, seconds: UInt64) -> Bool {
        guard let dev = openVulkan(v) else { return false }
        defer { closeVulkan(v) }
        guard let cb = dev.pointee.allocateCommandBuffer().value else { return failed("DEMO", "commands", .exhausted) }
        var presenter: BringUpPresenter?
        if let s = d.pointee.shared.display, let o = s.pointee.original { presenter = BringUpPresenter(display: s, original: o) }
        let format = presenter?.format ?? .b8g8r8a8Unorm
        let extent = presenter?.extent ?? VkExtent2D(1920, 1200)
        let log = core.host.log.written
        let began = now()
        guard var scene = DemoScene.make(&dev.pointee, cb, format: format, extent: extent,
                                         text: Bytes.rest(log, from: ShellLine.tail(log, lines: 200)),
                                         glyph: { BringUpScreen.glyph($0) }) else {
            let e = dev.pointee.shaderDiagnostic, fault = dev.pointee.lastFault
            return failed("DEMO", "scene") { w in
                w.kv("shader", e.error.label); w.kv("op", Int(e.opcode)); w.kv("word", Int(e.offset))
                VulkanCheck.describe(fault, &w)
            }
        }
        let setup = now() - began

        var chain = VkSwapchain.null
        var offscreen: VkOwnedImage?
        if var p = presenter {
            let made = dev.pointee.createSwapchain(&p)
            presenter = p
            guard let c = made.value else { return failed("DEMO", "swapchain") { $0.kv("result", made.result.label) } }
            chain = c
        } else {
            offscreen = dev.pointee.makeImage(format, extent)
            guard offscreen != nil else { return failed("DEMO", "image", .exhausted) }
        }

        let queries = dev.pointee.createQueryPool(count: 2).value ?? .null
        var frames = 0, cpu: UInt64 = 0, gpu: UInt64 = 0, worst: UInt64 = 0
        var r = VkResult.success
        let start = now(), length = seconds * 1_000_000
        while now() - start < length {
            let t0 = now()
            var index = 0
            var view = offscreen?.view ?? .null
            // Off screen, frames advance at a fixed rate.
            let time = chain.isNull ? Float(frames) / 60 : Float(t0 - start) / 1_000_000
            if !chain.isNull {
                let a = dev.pointee.acquireNextImage(chain)
                guard let i = a.value else { r = a.result; break }
                index = i; view = dev.pointee.swapchainView(chain, i)
            }
            dev.pointee.beginCommandBuffer(cb)
            dev.pointee.cmdWriteTimestamp(cb, queries, 0)
            scene.record(dev.pointee, cb, view, time: time)
            dev.pointee.cmdWriteTimestamp(cb, queries, 1)
            r = dev.pointee.endCommandBuffer(cb)
            let t1 = now()
            if r == .success { r = dev.pointee.queueSubmit(cb) }
            if r == .success { r = dev.pointee.queueWaitIdle() }
            guard r == .success else { break }
            cpu += t1 - t0
            if let a = dev.pointee.queryResult(queries, 0), let b = dev.pointee.queryResult(queries, 1), b >= a {
                let us = (b - a) * 10 / 192
                gpu += us; worst = max(worst, us)
            }
            frames += 1
            if var p = presenter {
                r = dev.pointee.queuePresent(chain, index, &p)
                presenter = p
                guard r == .success else { break }
            } else if frames >= 180 { break }
            feed()
        }
        let span = now() - start

        if frames > 0 && !dev.pointee.lost {
            if let p = presenter, let b = p.last {
                keepFrame(v, b, extent, pitch: Int(p.pitch), bgra: format == .b8g8r8a8Unorm)
            } else if let o = offscreen, let b = dev.pointee.backing(o.memory) {
                keepFrame(v, b, extent, pitch: Int(o.rowPitch), bgra: true)
            }
        }
        if var p = presenter { dev.pointee.destroySwapchain(chain, &p) }
        let n = UInt64(max(frames, 1)), fault = dev.pointee.lastFault, shown = !chain.isNull
        report("DEMO") { w in
            w.kv("result", r.label); w.kv("shown", shown ? 1 : 0); w.kv("frames", frames)
            w.kv("fps", UInt64(frames) * 1_000_000 / max(span, 1))
            w.kv("setup-us", setup); w.kv("record-us", cpu / n); w.kv("gpu-us", gpu / n); w.kv("worst-us", worst)
            VulkanCheck.describe(fault, &w)
        }
        return r == .success && frames > 0
    }

    /// `gpu`, `gpu test` and `gpu demo [SECONDS]`, answered in the log.
    func gpuCommand(_ l: ConsoleLines) -> Bool {
        guard Bytes.equal(l.word, "gpu") else { return false }
        guard let v = d.pointee.shared.vulkan else { report("VULKAN") { $0.text(" no GPU; boot with start=gpu") }; return true }
        let rest = l.rest
        if Bytes.equal(rest, "test") {
            _ = testVulkan(v)
        } else if Bytes.equal(rest, "demo") || Bytes.hasPrefix(rest, "demo ") {
            let s = rest.count == 4 ? 8 : InstallRecord.number(Bytes.rest(rest, from: 5)) ?? 0
            if s >= 1 && s <= 30 { _ = showDemo(v, seconds: s) } else { report("VULKAN") { $0.text(" usage: gpu demo [1-30]") } }
        } else if rest.count == 0 {
            let passed = v.pointee.passed, ran = v.pointee.ran
            report("VULKAN") { w in w.kv("passed", passed); w.kv("of", ran) }
        } else { report("VULKAN") { $0.text(" usage: gpu [test | demo [SECONDS]]") } }
        return true
    }

    func frameSnapshot(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let v = d.pointee.shared.vulkan, let f = v.pointee.frame else { return nil }
        return VulkanSnapshot.ppm(Bytes.frozen(f.cpu), v.pointee.frameExtent, rowPitch: v.pointee.framePitch, bgra: v.pointee.frameBGRA, into: out)
    }
}
