import SwiftOSDriverCore

/// Layout of the uniform block and descriptor table every compiled shader
/// reads.
public enum ShaderABI {
    public static let pushBytes = 128
    /// vec4 holding the workgroup count.
    static let groupsVector = 8
    /// First of the vec4s holding (address low, high, bytes, 0) per buffer.
    static let bufferVector = 9
    public static let buffers = 8
    public static let textures = 8
    public static let vectors = bufferVector + buffers
    public static let uniformBytes = vectors * 16
    /// Texture `k` sits at descriptor 2k and its sampler right after.
    public static let descriptorBytes = textures * 2 * AdrenoDescriptor.bytes
    public static let locations = 8
}

public enum ShaderStage: UInt8 { case vertex, fragment, compute }

public struct ShaderBinding: Equatable {
    public var set: UInt8 = 0
    public var binding: UInt8 = 0
    /// A sampled image and the sampler it is read through. `sampler` is
    /// the same binding for combined image samplers.
    public var samplerSet: UInt8 = 0
    public var samplerBinding: UInt8 = 0
    public var hasSampler = false
    public var writable = false
    public init() {}
    public init(set: Int, binding: Int) { self.set = UInt8(set); self.binding = UInt8(binding) }
}

/// Resources the stages of one pipeline share.
public struct ShaderResources {
    public var buffers = InlineArray<8, ShaderBinding>(repeating: ShaderBinding())
    public var bufferCount = 0
    public var textures = InlineArray<8, ShaderBinding>(repeating: ShaderBinding())
    public var textureCount = 0
    public var pushBytes = 0
    public init() {}

    mutating func buffer(set: Int, binding: Int) -> Int? {
        var i = 0
        while i < bufferCount { if Int(buffers[i].set) == set && Int(buffers[i].binding) == binding { return i }; i += 1 }
        guard i < ShaderABI.buffers else { return nil }
        buffers[i] = ShaderBinding(set: set, binding: binding)
        bufferCount += 1
        return i
    }

    mutating func texture(_ b: ShaderBinding) -> Int? {
        var i = 0
        while i < textureCount {
            let t = textures[i]
            if t.set == b.set && t.binding == b.binding {
                if !b.hasSampler || t == b { return i }
                if !t.hasSampler { textures[i] = b; return i }
            }
            i += 1
        }
        guard i < ShaderABI.textures else { return nil }
        textures[i] = b
        textureCount += 1
        return i
    }
}

/// One input or output location and where the compiled code keeps it.
public struct ShaderPort {
    public var register: UInt8 = 0xfc
    public var components: UInt8 = 0
    public var type = IR3Type.f32
    public var flat = false
    public init() {}
    public var isUsed: Bool { components > 0 }
}

/// What a compiled shader expects from the pipeline around it.
public struct ShaderInfo {
    public var stage = ShaderStage.compute
    public var localSize: (UInt32, UInt32, UInt32) = (1, 1, 1)
    public var inputs = InlineArray<8, ShaderPort>(repeating: ShaderPort())
    public var outputs = InlineArray<8, ShaderPort>(repeating: ShaderPort())
    /// Vertex: position, point size, vertex and instance index.
    /// Fragment: barycentrics and fragment coordinate.
    public var position: UInt8 = 0xfc, pointSize: UInt8 = 0xfc
    public var vertexIndex: UInt8 = 0xfc, instanceIndex: UInt8 = 0xfc
    public var perspective: UInt8 = 0xfc, linear: UInt8 = 0xfc, coordinate: UInt8 = 0xfc
    public var usesTextures = false
    public var usesQuads = false
    public var instructions = 0
    public init() {}
}

/// Which fragment inputs a vertex shader must produce, by location.
public struct ShaderLinkage {
    /// Slot of each location, or -1.
    var slots = InlineArray<8, Int8>(repeating: -1)
    public var count = 0
    public var flat: UInt32 = 0
    public init() {}
    public init(_ fragment: ShaderInfo) {
        var i = 0
        while i < 8 {
            if fragment.inputs[i].isUsed {
                slots[i] = Int8(count)
                if fragment.inputs[i].flat { flat |= 1 << UInt32(count) }
                count += 1
            }
            i += 1
        }
    }
    public func slot(_ location: Int) -> Int { Int(slots[location]) }
}

public enum ShaderError: UInt8 {
    case none, malformed, unsupported, noEntryPoint, tooLarge, outOfRegisters, tooManyBindings, interface

    public var label: StaticString {
        switch self {
        case .none: "ok"
        case .malformed: "malformed"
        case .unsupported: "unsupported"
        case .noEntryPoint: "no-entry"
        case .tooLarge: "too-large"
        case .outOfRegisters: "registers"
        case .tooManyBindings: "bindings"
        case .interface: "interface"
        }
    }
}

public struct ShaderDiagnostic {
    public var error = ShaderError.none
    /// SPIR-V opcode and word offset where compilation stopped.
    public var opcode: UInt32 = 0
    public var offset: UInt32 = 0
    public init() {}
}
