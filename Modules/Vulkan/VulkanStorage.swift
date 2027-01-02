import SwiftOSDriverCore

/// The result of a call that produces a value.
public struct VkOutcome<T> {
    public var result: VkResult
    public var value: T?
    init(_ v: T) { result = .success; value = v }
    init(fail r: VkResult) { result = r; value = nil }
}

struct Slot<T> {
    var value: T
    var generation: UInt16
    var live: Bool
}

/// Fixed table of objects addressed by generational handles.
struct Pool<Tag, T> {
    let slots: UnsafeMutableBufferPointer<Slot<T>>
    var live = 0

    init(_ arena: inout StorageArena, _ n: Int) { slots = arena.table(Slot<T>.self, n) }

    func index(_ h: VkHandle<Tag>) -> Int? {
        let i = Int(h.raw & 0xffff) - 1
        guard i >= 0, i < slots.count, slots[i].live, slots[i].generation == UInt16(h.raw >> 16) else { return nil }
        return i
    }
    func get(_ h: VkHandle<Tag>) -> T? { index(h).map { slots[$0].value } }
    func pointer(_ h: VkHandle<Tag>) -> UnsafeMutablePointer<T>? {
        guard let i = index(h) else { return nil }
        // The value leads each slot.
        return UnsafeMutableRawPointer(slots.baseAddress! + i).assumingMemoryBound(to: T.self)
    }
    mutating func insert(_ v: T) -> VkHandle<Tag>? {
        var i = 0
        while i < slots.count {
            if !slots[i].live {
                var g = slots[i].generation &+ 1
                if g == 0 { g = 1 }
                slots.baseAddress!.advanced(by: i).initialize(to: Slot(value: v, generation: g, live: true))
                live += 1
                return VkHandle(raw: UInt32(g) << 16 | UInt32(i + 1))
            }
            i += 1
        }
        return nil
    }
    @discardableResult
    mutating func remove(_ h: VkHandle<Tag>) -> T? {
        guard let i = index(h) else { return nil }
        slots[i].live = false
        live -= 1
        return slots[i].value
    }
    func handle(_ i: Int) -> VkHandle<Tag> { VkHandle(raw: UInt32(slots[i].generation) << 16 | UInt32(i + 1)) }
}

struct HeapBlock { var offset = 0, size = 0, used = false }

/// First-fit allocator over one range, coalescing on free.
struct Heap {
    var blocks: FixedList<HeapBlock>
    let size: Int

    init(_ arena: inout StorageArena, size: Int, entries: Int) {
        blocks = FixedList(arena.table(HeapBlock.self, entries))
        self.size = size
        blocks.append(HeapBlock(offset: 0, size: size))
    }

    mutating func allocate(_ n: Int, alignment: Int) -> Int? {
        guard n > 0 else { return nil }
        let n = Bytes.alignUp(n, alignment)
        var i = 0
        while i < blocks.count {
            let b = blocks[i]
            if !b.used && b.size >= n && b.offset % alignment == 0 {
                if b.size > n {
                    guard blocks.append(HeapBlock(offset: b.offset + n, size: b.size - n)) else { return nil }
                }
                blocks[i] = HeapBlock(offset: b.offset, size: n, used: true)
                return b.offset
            }
            i += 1
        }
        return nil
    }

    mutating func free(_ offset: Int) {
        var i = 0
        while i < blocks.count && !(blocks[i].used && blocks[i].offset == offset) { i += 1 }
        guard i < blocks.count else { return }
        blocks[i].used = false
        var b = blocks[i]
        blocks.swapRemove(i)
        i = 0
        while i < blocks.count {
            let o = blocks[i]
            if !o.used && (o.offset + o.size == b.offset || b.offset + b.size == o.offset) {
                b = HeapBlock(offset: min(o.offset, b.offset), size: o.size + b.size)
                blocks.swapRemove(i)
                i = 0
            } else { i += 1 }
        }
        blocks.append(b)
    }
}

// MARK: Objects

struct MemoryObject {
    var buffer: DMABuffer
    var size: UInt64
    var coherent: Bool
    var mapped = false
    var owned = true
}
struct BufferObject {
    var size: UInt64
    var usage: VkBufferUsage
    var memory = VkDeviceMemory.null
    var address: UInt64 = 0
}
struct ImageObject {
    var image: AdrenoImage
    var format: VkFormat
    var usage: VkImageUsage
    var memory = VkDeviceMemory.null
}
struct ViewObject { var image: VkImage }
struct ModuleObject { var offset: Int, size: Int }
struct LayoutObject {
    var bindings = InlineArray<16, VkDescriptorSetLayoutBinding>(repeating: VkDescriptorSetLayoutBinding(0, .sampler))
    var count = 0
    func find(_ b: UInt32) -> Int? {
        var i = 0
        while i < count { if bindings[i].binding == b { return i }; i += 1 }
        return nil
    }
}
struct PipelineLayoutObject {
    var sets = InlineArray<4, LayoutObject>(repeating: LayoutObject())
    var count = 0
    var pushBytes = 0
}
struct Descriptor {
    var buffer = VkBuffer.null
    var offset: UInt64 = 0
    var range: UInt64 = 0
    var view = VkImageView.null
    var sampler = VkSampler.null
}
struct SetObject {
    var layout: LayoutObject
    var entries = InlineArray<16, Descriptor>(repeating: Descriptor())
}
struct PipelineObject {
    var compute = false
    var graphics = AdrenoPipeline()
    var program = AdrenoProgram()
    var localSize: (UInt32, UInt32, UInt32) = (1, 1, 1)
    var resources = ShaderResources()
    var code = 0
    var vertexMask: UInt32 = 0
    var viewport: VkViewport?
    var scissor: VkRect2D?
    var format = VkFormat.undefined
}
struct FenceObject {
    var signaled = false
    var pending: UInt64 = 0
}
struct SemaphoreObject { var signaled = false }
struct QueryObject { var offset: Int, count: Int }
