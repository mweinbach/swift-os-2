import SwiftOSDriverCore

// Public vocabulary of the SwiftOS Vulkan driver. Enumerations and flag
// bits carry the values the Vulkan specification assigns them.

public enum VkResult: Int32 {
    case success = 0, notReady = 1, timeout = 2, incomplete = 5, suboptimal = 1_000_001_003
    case outOfHostMemory = -1, outOfDeviceMemory = -2, initializationFailed = -3, deviceLost = -4
    case memoryMapFailed = -5, featureNotPresent = -8, tooManyObjects = -10, formatNotSupported = -11
    case outOfPoolMemory = -1_000_069_000, invalidShader = -1_000_011_000
    case surfaceLost = -1_000_000_000, outOfDate = -1_000_001_004
    case unknown = -13

    public var isSuccess: Bool { self == .success }

    public var label: StaticString {
        switch self {
        case .success: "success"
        case .notReady: "not-ready"
        case .timeout: "timeout"
        case .incomplete: "incomplete"
        case .suboptimal: "suboptimal"
        case .outOfHostMemory: "out-of-host-memory"
        case .outOfDeviceMemory: "out-of-device-memory"
        case .initializationFailed: "initialization-failed"
        case .deviceLost: "device-lost"
        case .memoryMapFailed: "memory-map-failed"
        case .featureNotPresent: "feature-not-present"
        case .tooManyObjects: "too-many-objects"
        case .formatNotSupported: "format-not-supported"
        case .outOfPoolMemory: "out-of-pool-memory"
        case .invalidShader: "invalid-shader"
        case .surfaceLost: "surface-lost"
        case .outOfDate: "out-of-date"
        case .unknown: "invalid-usage"
        }
    }
}

/// A handle to a driver object. Stale handles are refused.
public struct VkHandle<Tag>: Equatable {
    public var raw: UInt32
    public init(raw: UInt32 = 0) { self.raw = raw }
    public static var null: VkHandle { VkHandle() }
    public var isNull: Bool { raw == 0 }
}

public enum VkTag {
    public enum Memory {}
    public enum Buffer {}
    public enum Image {}
    public enum ImageView {}
    public enum Sampler {}
    public enum ShaderModule {}
    public enum Pipeline {}
    public enum DescriptorSetLayout {}
    public enum PipelineLayout {}
    public enum DescriptorSet {}
    public enum CommandBuffer {}
    public enum Fence {}
    public enum Semaphore {}
    public enum QueryPool {}
    public enum Swapchain {}
}
public typealias VkDeviceMemory = VkHandle<VkTag.Memory>
public typealias VkBuffer = VkHandle<VkTag.Buffer>
public typealias VkImage = VkHandle<VkTag.Image>
public typealias VkImageView = VkHandle<VkTag.ImageView>
public typealias VkSampler = VkHandle<VkTag.Sampler>
public typealias VkShaderModule = VkHandle<VkTag.ShaderModule>
public typealias VkPipeline = VkHandle<VkTag.Pipeline>
public typealias VkDescriptorSetLayout = VkHandle<VkTag.DescriptorSetLayout>
public typealias VkPipelineLayout = VkHandle<VkTag.PipelineLayout>
public typealias VkDescriptorSet = VkHandle<VkTag.DescriptorSet>
public typealias VkCommandBuffer = VkHandle<VkTag.CommandBuffer>
public typealias VkFence = VkHandle<VkTag.Fence>
public typealias VkSemaphore = VkHandle<VkTag.Semaphore>
public typealias VkQueryPool = VkHandle<VkTag.QueryPool>
public typealias VkSwapchain = VkHandle<VkTag.Swapchain>

public var vkWholeSize: UInt64 { UInt64.max }

// MARK: Formats

public enum VkFormat: UInt32 {
    case undefined = 0
    case r8Unorm = 9, r8g8Unorm = 16
    case r8g8b8a8Unorm = 37, r8g8b8a8Uint = 41, r8g8b8a8Srgb = 43
    case b8g8r8a8Unorm = 44, b8g8r8a8Srgb = 50
    case r16g16b16a16Sfloat = 97
    case r32Uint = 98, r32Sint = 99, r32Sfloat = 100
    case r32g32Uint = 101, r32g32Sint = 102, r32g32Sfloat = 103
    case r32g32b32Uint = 104, r32g32b32Sint = 105, r32g32b32Sfloat = 106
    case r32g32b32a32Uint = 107, r32g32b32a32Sint = 108, r32g32b32a32Sfloat = 109

    var adreno: AdrenoFormat? {
        switch self {
        case .undefined: return nil
        case .r8Unorm: return .r8
        case .r8g8Unorm: return .rg8
        case .r8g8b8a8Unorm: return .rgba8
        case .r8g8b8a8Uint: return .rgba8ui
        case .r8g8b8a8Srgb: var f = AdrenoFormat.rgba8; f.srgb = true; return f
        case .b8g8r8a8Unorm: return .bgra8
        case .b8g8r8a8Srgb: var f = AdrenoFormat.bgra8; f.srgb = true; return f
        case .r16g16b16a16Sfloat: return .rgba16f
        default:
            let k = rawValue - 98
            return .words(k / 3 + 1, k % 3 == 0 ? .u32 : k % 3 == 1 ? .s32 : .f32)
        }
    }
    public var bytesPerTexel: UInt32 { adreno?.bytes ?? 0 }
    public var isInteger: Bool { (adreno?.type ?? .f32) != .f32 }
    /// Whether images of this format can be rendered to and sampled.
    public var supportsImages: Bool { self != .undefined && bytesPerTexel != 12 }
}

// MARK: Flags

public protocol VkFlags: Equatable {
    var rawValue: UInt32 { get }
    init(rawValue: UInt32)
}
public extension VkFlags {
    static func | (l: Self, r: Self) -> Self { Self(rawValue: l.rawValue | r.rawValue) }
    func contains(_ f: Self) -> Bool { rawValue & f.rawValue == f.rawValue }
}

public struct VkBufferUsage: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var transferSource: Self { Self(rawValue: 1) }
    public static var transferDestination: Self { Self(rawValue: 2) }
    public static var uniform: Self { Self(rawValue: 0x10) }
    public static var storage: Self { Self(rawValue: 0x20) }
    public static var index: Self { Self(rawValue: 0x40) }
    public static var vertex: Self { Self(rawValue: 0x80) }
    public static var all: Self { Self(rawValue: 0xf3) }
}

public struct VkImageUsage: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var transferSource: Self { Self(rawValue: 1) }
    public static var transferDestination: Self { Self(rawValue: 2) }
    public static var sampled: Self { Self(rawValue: 4) }
    public static var colorAttachment: Self { Self(rawValue: 0x10) }
    public static var all: Self { Self(rawValue: 0x17) }
}

public struct VkMemoryProperty: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var deviceLocal: Self { Self(rawValue: 1) }
    public static var hostVisible: Self { Self(rawValue: 2) }
    public static var hostCoherent: Self { Self(rawValue: 4) }
    public static var hostCached: Self { Self(rawValue: 8) }
}

public struct VkShaderStage: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var vertex: Self { Self(rawValue: 1) }
    public static var fragment: Self { Self(rawValue: 0x10) }
    public static var compute: Self { Self(rawValue: 0x20) }
    public static var allGraphics: Self { Self(rawValue: 0x1f) }
    public static var all: Self { Self(rawValue: 0x7fff_ffff) }
}

public struct VkCullMode: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var none: Self { Self(rawValue: 0) }
    public static var front: Self { Self(rawValue: 1) }
    public static var back: Self { Self(rawValue: 2) }
}

public struct VkPipelineStage: VkFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var topOfPipe: Self { Self(rawValue: 1) }
    public static var vertexInput: Self { Self(rawValue: 4) }
    public static var vertexShader: Self { Self(rawValue: 8) }
    public static var fragmentShader: Self { Self(rawValue: 0x80) }
    public static var colorAttachmentOutput: Self { Self(rawValue: 0x400) }
    public static var computeShader: Self { Self(rawValue: 0x800) }
    public static var transfer: Self { Self(rawValue: 0x1000) }
    public static var bottomOfPipe: Self { Self(rawValue: 0x2000) }
    public static var host: Self { Self(rawValue: 0x4000) }
    public static var allGraphics: Self { Self(rawValue: 0x8000) }
    public static var allCommands: Self { Self(rawValue: 0x10000) }
}

// MARK: Enumerations

public enum VkPrimitiveTopology: UInt32 {
    case pointList, lineList, lineStrip, triangleList, triangleStrip, triangleFan
    var adreno: AdrenoPrimitive {
        switch self {
        case .pointList: .points
        case .lineList: .lines
        case .lineStrip: .lineStrip
        case .triangleList: .triangles
        case .triangleStrip: .triangleStrip
        case .triangleFan: .triangleFan
        }
    }
}
public enum VkFrontFace: UInt32 { case counterClockwise, clockwise }
public enum VkVertexInputRate: UInt32 { case vertex, instance }
public enum VkIndexType: UInt32 { case uint16, uint32 }
public enum VkFilter: UInt32 { case nearest, linear }
public enum VkSamplerAddressMode: UInt32 {
    case `repeat`, mirroredRepeat, clampToEdge, clampToBorder
    var adreno: AdrenoWrap {
        switch self { case .repeat: .repeating; case .mirroredRepeat: .mirror; case .clampToEdge: .clamp; case .clampToBorder: .border }
    }
}
public enum VkBorderColor: UInt32 { case floatTransparentBlack, intTransparentBlack, floatOpaqueBlack, intOpaqueBlack, floatOpaqueWhite, intOpaqueWhite }
public enum VkAttachmentLoadOp: UInt32 { case load, clear, dontCare }
public enum VkPipelineBindPoint: UInt32 { case graphics, compute }
public enum VkImageLayout: UInt32 {
    case undefined, general, colorAttachmentOptimal, depthStencilAttachmentOptimal, depthStencilReadOnlyOptimal
    case shaderReadOnlyOptimal, transferSourceOptimal, transferDestinationOptimal, preinitialized
    case presentSource = 1_000_001_002
}
public enum VkDescriptorType: UInt32 {
    case sampler = 0, combinedImageSampler = 1, sampledImage = 2, uniformBuffer = 6, storageBuffer = 7
    case uniformBufferDynamic = 8, storageBufferDynamic = 9
    var isBuffer: Bool { rawValue >= 6 }
    var isDynamic: Bool { rawValue >= 8 }
}
public enum VkBlendFactor: UInt32 {
    case zero, one, srcColor, oneMinusSrcColor, dstColor, oneMinusDstColor, srcAlpha, oneMinusSrcAlpha
    case dstAlpha, oneMinusDstAlpha, constantColor, oneMinusConstantColor, constantAlpha, oneMinusConstantAlpha, srcAlphaSaturate
    var adreno: AdrenoBlendFactor {
        switch self {
        case .zero: .zero
        case .one: .one
        case .srcColor: .sourceColor
        case .oneMinusSrcColor: .oneMinusSourceColor
        case .dstColor: .destinationColor
        case .oneMinusDstColor: .oneMinusDestinationColor
        case .srcAlpha: .sourceAlpha
        case .oneMinusSrcAlpha: .oneMinusSourceAlpha
        case .dstAlpha: .destinationAlpha
        case .oneMinusDstAlpha: .oneMinusDestinationAlpha
        case .constantColor: .constantColor
        case .oneMinusConstantColor: .oneMinusConstantColor
        case .constantAlpha: .constantAlpha
        case .oneMinusConstantAlpha: .oneMinusConstantAlpha
        case .srcAlphaSaturate: .sourceAlphaSaturate
        }
    }
}
public enum VkBlendOp: UInt32 {
    case add, subtract, reverseSubtract, min, max
    var adreno: AdrenoBlendOp { AdrenoBlendOp(rawValue: rawValue) ?? .add }
}

// MARK: Structures

public struct VkExtent2D: Equatable {
    public var width: UInt32, height: UInt32
    public init(_ width: UInt32, _ height: UInt32) { self.width = width; self.height = height }
}
public struct VkOffset2D: Equatable {
    public var x: Int32, y: Int32
    public init(_ x: Int32 = 0, _ y: Int32 = 0) { self.x = x; self.y = y }
}
public struct VkRect2D: Equatable {
    public var offset: VkOffset2D, extent: VkExtent2D
    public init(_ x: Int32, _ y: Int32, _ width: UInt32, _ height: UInt32) { offset = VkOffset2D(x, y); extent = VkExtent2D(width, height) }
    public init(_ extent: VkExtent2D) { offset = VkOffset2D(); self.extent = extent }
    var adreno: AdrenoRect { AdrenoRect(offset.x, offset.y, Int32(min(extent.width, 1 << 20)), Int32(min(extent.height, 1 << 20))) }
}
public struct VkViewport: Equatable {
    public var x: Float, y: Float, width: Float, height: Float, minDepth: Float, maxDepth: Float
    public init(_ x: Float, _ y: Float, _ width: Float, _ height: Float, minDepth: Float = 0, maxDepth: Float = 1) {
        self.x = x; self.y = y; self.width = width; self.height = height; self.minDepth = minDepth; self.maxDepth = maxDepth
    }
    public init(_ e: VkExtent2D) { self.init(0, 0, Float(e.width), Float(e.height)) }
}

/// Four channels, held as raw words so integer formats pass unchanged.
public struct VkClearColorValue: Equatable {
    public var bits: (UInt32, UInt32, UInt32, UInt32)
    public init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) { bits = (r.bitPattern, g.bitPattern, b.bitPattern, a.bitPattern) }
    public init(uint r: UInt32, _ g: UInt32, _ b: UInt32, _ a: UInt32) { bits = (r, g, b, a) }
    public static func == (l: Self, r: Self) -> Bool { l.bits == r.bits }
}

public struct VkMemoryRequirements {
    public var size: UInt64
    public var alignment: UInt64
    public var memoryTypeBits: UInt32
}
public struct VkSubresourceLayout {
    public var offset: UInt64, size: UInt64, rowPitch: UInt64
}

public struct VkPhysicalDeviceProperties {
    public var apiVersion: UInt32 = 1 << 22 | 3 << 12
    public var vendorID: UInt32 = 0x5143
    public var deviceID: UInt32
    public var deviceName: StaticString = "Adreno X2-85"
    public var maxImageDimension2D: UInt32 = 16384
    public var maxBoundDescriptorSets: UInt32 = 4
    public var maxPushConstantsSize: UInt32 = 128
    public var maxVertexInputAttributes: UInt32 = 8
    public var maxVertexInputBindings: UInt32 = 8
    public var maxColorAttachments: UInt32 = 1
    public var maxComputeWorkGroupInvocations: UInt32 = 1024
    public var minUniformBufferOffsetAlignment: UInt64 = 16
    public var minStorageBufferOffsetAlignment: UInt64 = 16
    public var nonCoherentAtomSize: UInt64 = 64
    /// Nanoseconds per timestamp tick.
    public var timestampPeriod: Float = 1e9 / 19_200_000
    public var memoryBytes: UInt64
}

public struct VkSamplerCreateInfo {
    public var magFilter = VkFilter.nearest, minFilter = VkFilter.nearest
    public var addressModeU = VkSamplerAddressMode.clampToEdge, addressModeV = VkSamplerAddressMode.clampToEdge
    public var borderColor = VkBorderColor.floatTransparentBlack
    public init(filter: VkFilter = .nearest, address: VkSamplerAddressMode = .clampToEdge) {
        magFilter = filter; minFilter = filter; addressModeU = address; addressModeV = address
    }
}

public struct VkDescriptorSetLayoutBinding {
    public var binding: UInt32
    public var type: VkDescriptorType
    public var stages: VkShaderStage
    public init(_ binding: UInt32, _ type: VkDescriptorType, stages: VkShaderStage = .all) {
        self.binding = binding; self.type = type; self.stages = stages
    }
}

public struct VkWriteDescriptorSet {
    public var set: VkDescriptorSet
    public var binding: UInt32
    public var type: VkDescriptorType
    public var buffer = VkBuffer.null
    public var offset: UInt64 = 0
    public var range: UInt64 = vkWholeSize
    public var view = VkImageView.null
    public var sampler = VkSampler.null
    public init(_ set: VkDescriptorSet, _ binding: UInt32, _ type: VkDescriptorType, buffer: VkBuffer, offset: UInt64 = 0, range: UInt64 = vkWholeSize) {
        self.set = set; self.binding = binding; self.type = type; self.buffer = buffer; self.offset = offset; self.range = range
    }
    public init(_ set: VkDescriptorSet, _ binding: UInt32, _ type: VkDescriptorType = .combinedImageSampler, view: VkImageView = .null, sampler: VkSampler = .null) {
        self.set = set; self.binding = binding; self.type = type; self.view = view; self.sampler = sampler
    }
}

public struct VkVertexInputBindingDescription {
    public var binding: UInt32, stride: UInt32, inputRate: VkVertexInputRate
    public init(_ binding: UInt32, stride: UInt32, inputRate: VkVertexInputRate = .vertex) {
        self.binding = binding; self.stride = stride; self.inputRate = inputRate
    }
}
public struct VkVertexInputAttributeDescription {
    public var location: UInt32, binding: UInt32, format: VkFormat, offset: UInt32
    public init(_ location: UInt32, binding: UInt32 = 0, _ format: VkFormat, offset: UInt32 = 0) {
        self.location = location; self.binding = binding; self.format = format; self.offset = offset
    }
}

public struct VkPipelineColorBlendAttachmentState {
    public var blendEnable = false
    public var srcColorBlendFactor = VkBlendFactor.one, dstColorBlendFactor = VkBlendFactor.zero, colorBlendOp = VkBlendOp.add
    public var srcAlphaBlendFactor = VkBlendFactor.one, dstAlphaBlendFactor = VkBlendFactor.zero, alphaBlendOp = VkBlendOp.add
    public var colorWriteMask: UInt32 = 0xf
    public init() {}
    public init(_ src: VkBlendFactor, _ dst: VkBlendFactor, alpha: (VkBlendFactor, VkBlendFactor)? = nil) {
        blendEnable = true
        srcColorBlendFactor = src; dstColorBlendFactor = dst
        srcAlphaBlendFactor = alpha?.0 ?? src; dstAlphaBlendFactor = alpha?.1 ?? dst
    }
    public static var alpha: Self { Self(.srcAlpha, .oneMinusSrcAlpha, alpha: (.one, .oneMinusSrcAlpha)) }
    public static var premultiplied: Self { Self(.one, .oneMinusSrcAlpha) }
}

/// Fixed-capacity list carried by value inside create infos.
public struct VkList<let N: Int, T> {
    var items: InlineArray<N, T>
    public private(set) var count = 0
    public private(set) var overflowed = false
    init(_ fill: T) { items = InlineArray(repeating: fill) }
    public subscript(_ i: Int) -> T { items[i] }
    public mutating func append(_ v: T) {
        guard count < N else { overflowed = true; return }
        items[count] = v; count += 1
    }
}

public struct VkGraphicsPipelineCreateInfo {
    public var vertexShader: VkShaderModule
    public var fragmentShader: VkShaderModule
    public var layout: VkPipelineLayout
    public var colorAttachmentFormat: VkFormat
    public var vertexBindings = VkList<8, VkVertexInputBindingDescription>(VkVertexInputBindingDescription(0, stride: 0))
    public var vertexAttributes = VkList<8, VkVertexInputAttributeDescription>(VkVertexInputAttributeDescription(0, .undefined))
    public var topology = VkPrimitiveTopology.triangleList
    public var cullMode = VkCullMode.none
    public var frontFace = VkFrontFace.counterClockwise
    public var blend = VkPipelineColorBlendAttachmentState()
    public var blendConstants: (Float, Float, Float, Float) = (0, 0, 0, 0)
    /// Left nil, the viewport and scissor are dynamic state. Without
    /// either they cover the render area.
    public var viewport: VkViewport?
    public var scissor: VkRect2D?

    public init(vertex: VkShaderModule, fragment: VkShaderModule, layout: VkPipelineLayout, format: VkFormat) {
        vertexShader = vertex; fragmentShader = fragment; self.layout = layout; colorAttachmentFormat = format
    }
}

public struct VkRenderingInfo {
    public var renderArea: VkRect2D
    public var colorAttachment: VkImageView
    public var loadOp: VkAttachmentLoadOp
    public var clearValue: VkClearColorValue
    public init(_ view: VkImageView, area: VkRect2D, load: VkAttachmentLoadOp = .load, clear: VkClearColorValue = VkClearColorValue(0, 0, 0, 0)) {
        colorAttachment = view; renderArea = area; loadOp = load; clearValue = clear
    }
}

public struct VkBufferImageCopy {
    public var bufferOffset: UInt64
    /// Texels per buffer row; zero means tightly packed.
    public var bufferRowLength: UInt32
    public var imageOffset: VkOffset2D
    public var imageExtent: VkExtent2D
    public init(_ extent: VkExtent2D, at: VkOffset2D = VkOffset2D(), bufferOffset: UInt64 = 0, rowLength: UInt32 = 0) {
        self.bufferOffset = bufferOffset; bufferRowLength = rowLength; imageOffset = at; imageExtent = extent
    }
}
