# Vulkan on the Adreno X2-85

`Modules/Vulkan/` is a GPU driver for the Adreno X2-85 in the Snapdragon X2.
Its interface follows Vulkan 1.3: the same objects, the same order of calls,
and SPIR-V shaders. It is a Swift module for code inside SwiftOS. There is no
C ABI or Vulkan loader, and the driver implements the subset that 2D
interfaces, text, and simple 3D scenes need. It has not been through the
Khronos conformance tests.

## Layers

| Files | Role |
| --- | --- |
| `IR3Assembler.swift` | Encodes Adreno shader instructions and inserts the delays and sync flags they need |
| `SPIRV*.swift`, `ShaderInterface.swift` | Compiles SPIR-V to Adreno machine code |
| `AdrenoStream.swift`, `AdrenoGraphics.swift` | Writes command streams for compute dispatches and render passes |
| `AdrenoInternal.swift` | Built-in programs for copies, fills, clears, and blits |
| `Vulkan*.swift` | The Vulkan-style device, commands, pipelines, and swapchain |
| `Canvas2D.swift` | Batched rectangles, rounded boxes, and text |
| `VulkanSelfTest.swift`, `DemoScene.swift` | Checks that read back GPU results, and an animated demo |
| `Kernel/BringUp/BringUpVulkan.swift` | Connects the device to `AdrenoGPU` and the display driver |

`VulkanDevice` runs on any `ComputeBackend`, which supplies the address
space, submission, and hang recovery. Each device owns one GPU context and
one queue that runs submissions in order.

## Interface

Methods drop the `vk` prefix, so `vkCmdDraw` is `device.cmdDraw`. Creators
return a `VkOutcome` whose `value` is nil on failure. `cmd*` methods record
the first error and `endCommandBuffer` reports it.

- **Memory.** Buffers and images bind to allocations. All memory is visible
  to the CPU. The driver keeps type 0 coherent around each submission, and
  type 1 relies on `flushMappedMemory` and `invalidateMappedMemory`.
  `importMemory` maps memory owned elsewhere, such as a scanout buffer.
- **Synchronization.** Fences, binary semaphores, and timestamp queries. The
  driver orders dispatches, passes, and transfers by itself.
  `cmdPipelineBarrier` forces a full flush, and images have no layouts.
- **Transfers.** Buffer copy, fill, and update; copies between buffers and
  images and between images; image clears; and blits that scale or mirror.
- **Descriptors.** Uniform and storage buffers, including dynamic offsets,
  samplers, sampled images, and combined image samplers. Up to four sets
  and 128 bytes of push constants.
- **Rendering.** Dynamic rendering with `cmdBeginRendering` into one color
  attachment. Vertex buffers with per-vertex or per-instance rates, 16- and
  32-bit indices, instancing, point, line, and triangle topologies, face
  culling, blending, color write masks, and dynamic viewport and scissor.
- **Compute.** `cmdDispatch` with up to 1024 invocations per workgroup.
- **Presentation.** `createSwapchain` makes two or three images on a
  `VkPresenter`. `queuePresent` waits for rendering and flips to the image.
- **Formats.** R8, RG8, RGBA8 and BGRA8 (linear and sRGB), RGBA16F, and
  32-bit integer and float formats with one to four channels. Three-channel
  formats work only as vertex attributes.

A fault, or a submission that makes no progress for two seconds, resets the
GPU and leaves the device lost. Object counts and the 512 MiB memory budget
are fixed when the device opens; `VulkanConfiguration` sets them.

`makeBuffer`, `makeImage`, and `run` in `VulkanHelpers.swift` shorten the
common cases.

## Shaders

Pipelines compile SPIR-V when they are created. `shaderDiagnostic` on the
device names the instruction that a failed compile stopped at.

The compiler handles vertex, fragment, and compute shaders with 32-bit
integers and floats, booleans, vectors, matrices, arrays, and structs. It
supports branches, loops, switches, phis, function calls (inlined), integer
division and bit operations, most of `GLSL.std.450`, 2D texture sampling and
fetching, derivatives, `discard`, and integer atomics on storage buffers. A
pipeline can use eight buffers, eight textures, and eight varying locations.

Every value lives in registers, 192 scalars per invocation at most. The
compiler does not spill, so large local arrays fail with an out-of-registers
error. It expects valid SPIR-V and is not a validator.

The shaders SwiftOS ships are GLSL in `Shaders/`. After editing one, run
`python3 tools/build_shaders.py`, which needs `glslc` and rewrites
`Modules/Vulkan/BuiltinShaders.swift`. Ordinary builds use that generated
file. Compile shaders with `glslc -O`, because unoptimized SPIR-V keeps more
values alive.

## Drawing with Canvas2D

`Canvas2D` collects quads in a storage buffer and draws each batch with one
instanced draw. Coordinates are pixels from the top left.

```swift
var canvas = Canvas2D.make(&d, cb, format: format, glyph: { glyph($0) })!

canvas.reset()
canvas.box(40, 40, 600, 400, radius: 16, Canvas2D.rgb(0x101418, alpha: 220))
canvas.flush(d, cb, extent)

d.cmdSetScissor(cb, VkRect2D(60, 80, 560, 340))
canvas.text("scrolled content", 0, 0, scale: 3, Canvas2D.rgb(0xffffff))
canvas.flush(d, cb, extent, dx: 60, dy: 80 - scroll)
```

`fill`, `box` (antialiased, optionally an outline), `glyph`, and `text` add
quads. The `dx` and `dy` offsets of `flush` move a whole batch on the GPU,
which together with a scissor is how content scrolls. `DemoScene.swift` is a
complete example. The canvas holds one buffer of quads, so wait for the
previous frame before calling `reset`. Text uses the kernel's 5x7 uppercase
bitmap font.

## Trying it

`start=gpu` boots the GPU, runs the five Vulkan checks, and keeps the GPU
available. It also starts the display driver when firmware left a screen. Add `demo` to play the demo
for six seconds, or `novulkan` to stop after the basic GPU self-test.

| Command | Effect |
| --- | --- |
| `gpu` | Shows the last check result |
| `gpu test` | Runs the checks again |
| `gpu demo [1-30]` | Plays the demo for that many seconds (default 8) |
| `screen gpu FILE.png` | From the host, saves the last demo frame in color at reduced size |

```sh
python3 tools/swiftos_link.py test --args 'start=link,gpu,demo' --cmd "screen gpu frame.png"
```

The device opens for each command and closes afterwards, which powers the
GPU down. The on-screen prompt itself is still drawn by the CPU.

## Evidence

On one Lenovo Yoga Slim 7x (chip `0x44070001`, GPU at 572 MHz) every check
passed:

```text
SWIFTOS:VULKAN chip=0x44070001 mhz=572
SWIFTOS:VULKAN stage=transfer result=pass checks=79983 us=4590 gpu-us=48
SWIFTOS:VULKAN stage=image result=pass checks=8286 us=915 gpu-us=78
SWIFTOS:VULKAN stage=mesh result=pass checks=10 us=4745 gpu-us=14
SWIFTOS:VULKAN stage=canvas result=pass checks=10 us=7600 gpu-us=16
SWIFTOS:VULKAN stage=compute result=pass checks=2288 us=17485 gpu-us=40
SWIFTOS:VULKAN passed=5 of=5
SWIFTOS:DEMO result=success shown=1 frames=356 fps=59 setup-us=14788 record-us=113 gpu-us=934 worst-us=951
```

- `transfer`: a fill, an update, and aligned and unaligned buffer copies.
- `image`: uploads, readbacks, clears, a partial copy, and a scaled,
  mirrored blit.
- `mesh`: indexed and plain draws, interpolated color, scissor, culling,
  blending, and a clear inside a pass.
- `canvas`: instanced fills, a textured glyph, a rounded box, an outline,
  `discard`, and an offset batch.
- `compute`: 128 invocations of `Shaders/check.comp`, using a dynamic
  uniform buffer offset and compared with expected results.

The demo rendered 1920x1200 frames in under a millisecond of GPU time and
presented them at the panel's 60 Hz. The frame read back from the swapchain
showed the expected scene.

Features outside those checks and the demo are unverified on hardware. They
include point and line topologies, per-instance vertex attributes, sRGB and
half-float formats, separate samplers, linear filtering, derivatives, and
recovery after a lost device. `make vulkan-host-test` covers
the compiler, command encoding, object lifetimes, and the self-test's
transfer stage against a simulated GPU.

## Limits

- Rendering goes straight to linear images in memory. Tiled rendering in
  on-chip memory, tiled or compressed images, and multisampling are absent.
- Images are 2D with one mip level and one layer. There are no storage
  images.
- There is one color attachment and no depth or stencil buffer.
- Compute has no workgroup shared memory. 16- and 64-bit types, indirect
  draws and dispatches, and overriding specialization constants are absent.
- Only code inside the bring-up kernel can use the driver. The main kernel
  and user processes have no access to it.
