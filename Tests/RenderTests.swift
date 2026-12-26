import Metal
import XCTest

final class RenderTests: XCTestCase {
    private let shaders = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Shaders")

    private func preset(_ id: String) throws -> ShaderPlugin {
        try loadPlugin(from: shaders.appendingPathComponent(id)).get()
    }

    private func metal() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("на этой машине нет устройства Metal")
        }
        return device
    }

    func testCadence() throws {
        for (id, count) in [("FilmGrain", 48), ("DustAndScratches", 32), ("VHS", 120)] {
            let plugin = try preset(id)
            var cadence = FrameCadence(plugin: plugin, bundled: shaders)
            XCTAssertEqual((0..<120).filter { cadence.shouldDraw(time: Double($0) / 60) }.count, count)
            XCTAssertTrue(cadence.shouldDraw(time: 119.0 / 60, force: true))
            let edited = ShaderPlugin(manifest: plugin.manifest, kind: .overlay(source: "edited"), identifier: id)
            var continuous = FrameCadence(plugin: edited, bundled: shaders)
            XCTAssertTrue(continuous.shouldDraw(time: 0))
            XCTAssertTrue(continuous.shouldDraw(time: 0.001))
        }
    }

    @MainActor
    func testCacheKeyIncludesMacroOrder() async throws {
        let device = try metal()
        let cache = PipelineCache()
        let plugin = try preset("FilmGrain")
        let manifest = plugin.manifest
        let reversed = ShaderManifest(
            name: manifest.name, description: manifest.description, level: manifest.level,
            animated: manifest.animated, icon: manifest.icon,
            parameters: Array(try XCTUnwrap(manifest.parameters).reversed()), gamma: nil
        )
        let edited = ShaderPlugin(manifest: reversed, kind: plugin.kind, identifier: plugin.identifier)
        async let left = cache.pipeline(for: plugin, device: device)
        async let right = cache.pipeline(for: plugin, device: device)
        let (first, shared) = try await (left, right)
        XCTAssertTrue(first === shared)
        let next = try await cache.pipeline(for: edited, device: device)
        XCTAssertFalse(first === next)
    }

    func testDitherEndpointsAndRamp() throws {
        let shader = try preset("OneBitDither")
        let white = try render(shader, fill: 255)
        let black = try render(shader, fill: 0)
        XCTAssertTrue(white.allSatisfy { $0 == 0xffffffff })
        XCTAssertTrue(black.allSatisfy { $0 == 0xff000000 })
        let ramp = try stride(from: 0, through: 255, by: 15).map { value in
            try render(shader, fill: UInt32(value)).filter { $0 == 0xffffffff }.count
        }
        XCTAssertEqual(ramp, ramp.sorted())
        XCTAssertGreaterThan(Set(ramp).count, 8)
    }

    func testAnimatedFramesAndUnchangedGameBoy() throws {
        for (id, rate) in [("FilmGrain", 24.0), ("DustAndScratches", 16.0)] {
            let shader = try preset(id)
            let first = try render(shader, time: 0)
            XCTAssertEqual(try render(shader, time: 0.5 / rate), first)
            XCTAssertNotEqual(try render(shader, time: 1.5 / rate), first)
        }
        let tones = try render(preset("GameBoy"), fill: 128)
        XCTAssertEqual(Set(tones).count, 2)
    }

    func testHalationZeroStrength() throws {
        let pixels = try render(preset("Halation"), fill: 190, parameters: [0.2, 0])
        XCTAssertTrue(pixels.allSatisfy { $0 == 0xffbebebe })
    }

    private func render(
        _ plugin: ShaderPlugin, fill: UInt32 = 0, time: Double = 0, parameters: [Float]? = nil
    ) throws -> [UInt32] {
        let device = try metal()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let size = 128
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget, .shaderRead]
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].storeAction = .store
        let pipeline = try makePipeline(device: device, plugin: plugin)
        let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        var values = uniforms(
            resolution: CGSize(width: size, height: size), scale: 1, time: time,
            sourceRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            parameters: parameters ?? plugin.defaultParameters
        )
        encoder.setFragmentBytes(&values, length: MemoryLayout<Uniforms>.stride, index: 0)
        let region = MTLRegionMake2D(0, 0, size, size)
        var pixels = [UInt32](repeating: 0xff000000 | fill * 0x010101, count: size * size)
        if plugin.manifest.level == .capture {
            let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            try pixels.withUnsafeBytes {
                input.replace(region: region, mipmapLevel: 0, withBytes: try XCTUnwrap($0.baseAddress), bytesPerRow: size * 4)
            }
            encoder.setFragmentTexture(input, index: 0)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw error }
        XCTAssertEqual(buffer.status, .completed)
        try pixels.withUnsafeMutableBytes {
            output.getBytes(try XCTUnwrap($0.baseAddress), bytesPerRow: size * 4, from: region, mipmapLevel: 0)
        }
        return pixels
    }
}
