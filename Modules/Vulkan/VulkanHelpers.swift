import SwiftOSDriverCore

/// A buffer with its own mapped allocation.
public struct VkMappedBuffer {
    public var buffer: VkBuffer
    public var memory: VkDeviceMemory
    public var bytes: UnsafeMutableRawBufferPointer
}

/// An image with its own allocation and view.
public struct VkOwnedImage {
    public var image: VkImage
    public var view: VkImageView
    public var memory: VkDeviceMemory
    public var extent: VkExtent2D
    public var rowPitch: UInt32
}

extension VulkanDevice {
    public mutating func makeBuffer(size: Int, usage: VkBufferUsage = .all) -> VkMappedBuffer? {
        guard size > 0, let b = createBuffer(size: UInt64(size), usage: usage).value else { return nil }
        guard let need = bufferMemoryRequirements(b), let m = allocateMemory(size: need.size).value else { destroyBuffer(b); return nil }
        guard bindBufferMemory(b, m) == .success, let p = mapMemory(m, size: UInt64(size)).value else {
            destroyBuffer(b); freeMemory(m); return nil
        }
        return VkMappedBuffer(buffer: b, memory: m, bytes: p)
    }

    public mutating func destroy(_ b: VkMappedBuffer) { destroyBuffer(b.buffer); freeMemory(b.memory) }

    public mutating func makeImage(_ format: VkFormat, _ e: VkExtent2D, usage: VkImageUsage = .all) -> VkOwnedImage? {
        guard let i = createImage(format, e, usage: usage).value, let need = imageMemoryRequirements(i) else { return nil }
        guard let m = allocateMemory(size: need.size, type: 1).value else { destroyImage(i); return nil }
        guard bindImageMemory(i, m) == .success, let v = createImageView(i).value else { destroyImage(i); freeMemory(m); return nil }
        return VkOwnedImage(image: i, view: v, memory: m, extent: e, rowPitch: UInt32(imageSubresourceLayout(i)!.rowPitch))
    }

    public mutating func destroy(_ i: VkOwnedImage) { destroyImageView(i.view); destroyImage(i.image); freeMemory(i.memory) }

    public mutating func createDescriptorSetLayout<let N: Int>(_ b: InlineArray<N, VkDescriptorSetLayoutBinding>) -> VkOutcome<VkDescriptorSetLayout> {
        withUnsafeBytes(of: b) { createDescriptorSetLayout($0.bindMemory(to: VkDescriptorSetLayoutBinding.self)) }
    }

    public mutating func createPipelineLayout(_ set: VkDescriptorSetLayout, pushConstantBytes: Int = 0) -> VkOutcome<VkPipelineLayout> {
        withUnsafePointer(to: set) { createPipelineLayout(UnsafeBufferPointer(start: $0, count: 1), pushConstantBytes: pushConstantBytes) }
    }

    /// Records, submits and waits for one batch of commands.
    public mutating func run(_ cb: VkCommandBuffer, _ body: (inout Self) -> Void) -> VkResult {
        var r = beginCommandBuffer(cb)
        guard r == .success else { return r }
        body(&self)
        r = endCommandBuffer(cb)
        guard r == .success else { return r }
        r = queueSubmit(cb)
        return r == .success ? queueWaitIdle() : r
    }
}
