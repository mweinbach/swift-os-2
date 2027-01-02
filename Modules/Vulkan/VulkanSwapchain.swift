import SwiftOSDriverCore

/// A display that can scan out images the device renders.
public protocol VkPresenter {
    var extent: VkExtent2D { get }
    var format: VkFormat { get }
    /// Page-aligned memory the display can reach.
    mutating func allocate(bytes: Int) -> DMABuffer?
    mutating func free(_ b: DMABuffer)
    /// Shows `b` and returns once the previous image is off screen.
    mutating func present(_ b: DMABuffer, extent: VkExtent2D, rowPitch: UInt32) -> Bool
    /// Takes the display back from the swapchain.
    mutating func restore() -> Bool
}

struct SwapchainObject {
    var extent: VkExtent2D
    var pitch: UInt32
    var count = 0
    var next = 0
    var acquired = -1
    var shown = false
    var memory = InlineArray<3, VkDeviceMemory>(repeating: .null)
    var images = InlineArray<3, VkImage>(repeating: .null)
    var views = InlineArray<3, VkImageView>(repeating: .null)
}

extension VulkanDevice {
    /// Creates a first-in first-out swapchain of two or three images.
    public mutating func createSwapchain<P: VkPresenter>(_ p: inout P, images n: Int = 2) -> VkOutcome<VkSwapchain> {
        guard n >= 2, n <= 3 else { return .init(fail: .unknown) }
        guard swapchains.live < swapchains.slots.count else { return .init(fail: .tooManyObjects) }
        guard let f = p.format.adreno, p.format.supportsImages else { return .init(fail: .formatNotSupported) }
        let e = p.extent
        var s = SwapchainObject(extent: e, pitch: AdrenoImage.pitch(width: e.width, f))
        guard let h = swapchains.insert(s) else { return .init(fail: .tooManyObjects) }
        while s.count < n {
            let i = s.count
            let made = createImage(p.format, e)
            guard let img = made.value, let need = imageMemoryRequirements(img) else { destroySwapchain(h, &p); return .init(fail: made.result) }
            s.images[i] = img
            s.count += 1
            var r = VkResult.outOfDeviceMemory
            if let b = p.allocate(bytes: Int(need.size)) {
                if let m = importMemory(b).value {
                    s.memory[i] = m
                    r = bindImageMemory(img, m)
                    if r == .success { if let v = createImageView(img).value { s.views[i] = v } else { r = .outOfHostMemory } }
                } else { p.free(b) }
            }
            swapchains.pointer(h)!.pointee = s
            if r != .success { destroySwapchain(h, &p); return .init(fail: r) }
        }
        return .init(h)
    }

    public mutating func destroySwapchain<P: VkPresenter>(_ h: VkSwapchain, _ p: inout P) {
        guard let s = swapchains.remove(h) else { return }
        _ = deviceWaitIdle()
        let keep = s.shown && !p.restore()
        var i = 0
        while i < s.count {
            destroyImageView(s.views[i]); destroyImage(s.images[i])
            if let m = memories.get(s.memory[i]) {
                freeMemory(s.memory[i])
                if !keep { p.free(DMABuffer(cpu: m.buffer.cpu, physical: m.buffer.physical)) }
            }
            i += 1
        }
    }

    public func swapchainImageCount(_ h: VkSwapchain) -> Int { swapchains.get(h)?.count ?? 0 }
    public func swapchainImage(_ h: VkSwapchain, _ i: Int) -> VkImage {
        guard let s = swapchains.get(h), i >= 0, i < s.count else { return .null }
        return s.images[i]
    }
    public func swapchainView(_ h: VkSwapchain, _ i: Int) -> VkImageView {
        guard let s = swapchains.get(h), i >= 0, i < s.count else { return .null }
        return s.views[i]
    }

    public mutating func acquireNextImage(_ h: VkSwapchain, semaphore: VkSemaphore = .null, fence: VkFence = .null) -> VkOutcome<Int> {
        if lost { return .init(fail: .deviceLost) }
        guard let s = swapchains.pointer(h), s.pointee.acquired < 0 else { return .init(fail: .unknown) }
        if !semaphore.isNull {
            guard let m = semaphores.pointer(semaphore), !m.pointee.signaled else { return .init(fail: .unknown) }
            m.pointee.signaled = true
        }
        if !fence.isNull {
            guard let f = fences.pointer(fence) else { return .init(fail: .unknown) }
            f.pointee.signaled = true
        }
        s.pointee.acquired = s.pointee.next
        return .init(s.pointee.next)
    }

    /// Waits for rendering to finish, then flips to image `i`.
    @discardableResult
    public mutating func queuePresent<P: VkPresenter>(_ h: VkSwapchain, _ i: Int, _ p: inout P, wait w: VkSemaphore = .null) -> VkResult {
        guard let s = swapchains.pointer(h), i >= 0, s.pointee.acquired == i, let m = memories.get(s.pointee.memory[i]) else { return .unknown }
        if !w.isNull {
            guard let k = semaphores.pointer(w), k.pointee.signaled else { return .unknown }
            k.pointee.signaled = false
        }
        let r = deviceWaitIdle()
        guard r == .success else { return r }
        s.pointee.shown = true
        s.pointee.acquired = -1
        s.pointee.next = (i + 1) % s.pointee.count
        return p.present(m.buffer, extent: s.pointee.extent, rowPitch: s.pointee.pitch) ? .success : .surfaceLost
    }
}
