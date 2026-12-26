import Metal
import simd

// 8 параметров, потому что uniform-буфер фиксированной длины.
// упирается кто-то в потолок, значит пора переходить на MTLBuffer переменной длины
let maxShaderParameters = 8

/// раскладка uniform-буфера на стороне Swift. поля и порядок обязаны совпадать
/// со `struct Uniforms` в прологе ниже; совпадение проверяется рефлексией пайплайна
/// при компиляции каждого шейдера, поэтому расхождение всплывает сразу, а не мусором на экране
struct Uniforms {
    var resolution: SIMD2<Float>
    var scale: Float
    var time: Float
    /// какой кусок кадра дисплея показывает этот оверлей, в долях от кадра
    var sourceOrigin: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var params: SIMD8<Float>
}

/// пролог, который движок подставляет перед исходником плагина:
/// вершинная функция, uniform-структура и общие хелперы. плагин пишет только фрагментную функцию
private let shaderPrelude = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct Uniforms {
    float2 resolution;
    float scale;
    float time;
    // какой кусок кадра дисплея показывает этот оверлей: под окном он меньше экрана
    float2 sourceOrigin;
    float2 sourceSize;
    float params[\(maxShaderParameters)];
};

vertex VertexOut overlay_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VertexOut out;
    out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    // uv с началом в левом верхнем углу, как у текстуры захвата
    out.uv = float2(p.x, 1.0 - p.y);
    return out;
}

// сэмплер для уровня 3: плагин читает им кадр из source
constexpr sampler overlay_sampler(coord::normalized, address::clamp_to_edge, filter::linear);

// целочисленный хеш-шум для зерна и полос.
// классический fract(sin(dot(...))) здесь не годится: шейдеры подмешивают в аргумент
// время, sin в Metal теряет точность на больших числах, и через четыре минуты работы
// шум вырождался в ровную заливку - зерно пропадало прямо на экране.
// третья ось нужна под номер кадра: без неё анимировать двумерный шум можно только
// сдвигом аргумента, а сдвиг это не новый узор, а тот же самый, уехавший по диагонали
inline float overlay_hash3(float3 p) {
    uint3 q = uint3(int3(floor(p)));
    uint h = q.x * 73856093u ^ q.y * 19349663u ^ q.z * 83492791u;
    h ^= h >> 13;
    h *= 0x5bd1e995u;
    h ^= h >> 15;
    return float(h) * (1.0 / 4294967296.0);
}

inline float overlay_hash(float2 p) {
    return overlay_hash3(float3(p, 0.0));
}

// координата в кадре захвата: на весь экран это те же uv, под окном сдвиг и масштаб
inline float2 overlay_source_uv(float2 uv, constant Uniforms &u) {
    return u.sourceOrigin + uv * u.sourceSize;
}

// смещение в пикселях, переведённое в координаты кадра захвата. считать смещение
// прямо в uv нельзя: доли по осям неравны, и круг превращается в эллипс тем сильнее,
// чем шире экран, а на мониторе другой плотности тот же шаг покрывает другое число точек
inline float2 overlay_source_offset(float2 pixels, constant Uniforms &u) {
    return pixels / u.resolution * u.sourceSize;
}

// упорядоченная матрица Байера 4x4: порог зависит от места в ячейке, поэтому
// полутон выходит узором, а не полосами
inline float overlay_bayer4(uint2 cell) {
    constexpr float table[16] = {
        0.0625, 0.5625, 0.1875, 0.6875,
        0.8125, 0.3125, 0.9375, 0.4375,
        0.2500, 0.7500, 0.1250, 0.6250,
        1.0000, 0.5000, 0.8750, 0.3750
    };
    uint2 index = cell & 3u;
    return table[index.y * 4u + index.x];
}

"""

/// параметры манифеста становятся именованными макросами: в шейдере пишут `scanlineStrength`,
/// а не `u.params[0]`. соглашение: uniform-аргумент фрагментной функции обязан называться `u`
private func parameterDefines(_ parameters: [ShaderParameter]) -> String {
    parameters.enumerated()
        .map { "#define \($1.name) u.params[\($0)]\n" }
        .joined()
}

func shaderSource(for plugin: ShaderPlugin, source: String) -> String {
    shaderPrelude + parameterDefines(plugin.manifest.parameters ?? []) + "\n" + source
}

// компиляция занимает сотни миллисекунд и результат живёт в памяти до выхода.
// дисковый кеш через MTLBinaryArchive появится, когда пресетов станет много или старт станет заметным
func makePipeline(device: MTLDevice, plugin: ShaderPlugin) throws -> MTLRenderPipelineState {
    let source: String
    switch plugin.kind {
    case let .overlay(text), let .capture(text):
        source = text
    case .gamma:
        throw PluginError.unsupportedLevel(plugin: plugin.manifest.name, level: .gammaLUT)
    }

    let library: MTLLibrary
    do {
        library = try device.makeLibrary(
            source: shaderSource(for: plugin, source: source),
            options: nil
        )
    } catch {
        throw PluginError.compilationFailed(plugin: plugin.manifest.name, underlying: error)
    }

    guard let fragment = library.makeFunction(name: "overlay_fragment") else {
        throw PluginError.fragmentFunctionMissing(plugin: plugin.manifest.name)
    }

    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "overlay_vertex")
    descriptor.fragmentFunction = fragment
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

    do {
        var reflection: MTLRenderPipelineReflection?
        let pipeline = try device.makeRenderPipelineState(
            descriptor: descriptor,
            options: [.bindingInfo],
            reflection: &reflection
        )
        try checkUniformLayout(reflection)
        return pipeline
    } catch let error as PluginError {
        throw error
    } catch {
        throw PluginError.compilationFailed(plugin: plugin.manifest.name, underlying: error)
    }
}

/// одно задание на редакцию шейдера для превью и экрана
@MainActor
final class PipelineCache {
    static let shared = PipelineCache()

    private struct Entry {
        let device: ObjectIdentifier
        let source: String
        let names: [String]
        let task: Task<MTLRenderPipelineState, Error>
    }

    private var entries: [String: Entry] = [:]

    func pipeline(for plugin: ShaderPlugin, device: MTLDevice) async throws -> MTLRenderPipelineState {
        try Task.checkCancellation()
        let source: String
        switch plugin.kind {
        case let .overlay(text), let .capture(text):
            source = text
        case .gamma:
            throw PluginError.unsupportedLevel(plugin: plugin.manifest.name, level: .gammaLUT)
        }
        let names = plugin.manifest.parameters?.map(\.name) ?? []
        let id = plugin.identifier
        let deviceID = ObjectIdentifier(device)
        if let entry = entries[id], entry.device == deviceID, entry.names == names, entry.source == source {
            return try await entry.task.value
        }

        // отмена одного потребителя не прерывает компиляцию для второго
        let task = Task.detached(priority: .userInitiated) {
            try makePipeline(device: device, plugin: plugin)
        }
        entries[id] = Entry(device: deviceID, source: source, names: names, task: task)
        do {
            return try await task.value
        } catch {
            if entries[id]?.task == task { entries[id] = nil }
            throw error
        }
    }

    func forget(keeping identifiers: Set<String>) {
        entries = entries.filter { identifiers.contains($0.key) }
    }
}

/// пропускаем только повторы штатного шейдера с дискретным временем.
/// изменённая пользователем программа с тем же именем может меняться непрерывно
struct FrameCadence {
    private var rate: Float?
    private var lastStep: Float?

    init() {}

    init(plugin: ShaderPlugin, bundled: URL? = Bundle.main.url(forResource: "Shaders", withExtension: nil)) {
        guard let bundled, case let .overlay(source) = plugin.kind else { return }
        let fps: Float
        switch plugin.identifier {
        case "FilmGrain": fps = 24
        case "DustAndScratches": fps = 16
        default: return
        }
        let url = bundled.appendingPathComponent(plugin.identifier).appendingPathComponent("shader.metal")
        do {
            if try String(contentsOf: url, encoding: .utf8) == source { rate = fps }
        } catch {
            Log.overlay.error("could not verify bundled animation: \(error.localizedDescription, privacy: .private)")
        }
    }

    mutating func shouldDraw(time: Double, force: Bool = false) -> Bool {
        guard let rate else { return true }
        let step = floor(Float(time) * rate)
        defer { lastStep = step }
        return force || lastStep != step
    }
}

/// сверяет размер uniform-буфера, который ждёт шейдер, с тем, что шлёт Swift.
/// ошибка здесь означает расхождение пролога и `struct Uniforms`, а не вину плагина
private func checkUniformLayout(_ reflection: MTLRenderPipelineReflection?) throws {
    guard let binding = reflection?.fragmentBindings.first(where: {
        $0.index == 0 && $0.type == .buffer
    }) as? MTLBufferBinding else {
        return
    }
    let expected = MemoryLayout<Uniforms>.stride
    guard binding.bufferDataSize == expected else {
        throw UniformLayoutError.sizeMismatch(shader: binding.bufferDataSize, swift: expected)
    }
}

enum UniformLayoutError: LocalizedError {
    case sizeMismatch(shader: Int, swift: Int)

    var errorDescription: String? {
        switch self {
        case let .sizeMismatch(shader, swift):
            return String(
                format: String(localized: "uniform layout mismatch: the shader expects %lld bytes, the app sends %lld"),
                shader, swift
            )
        }
    }
}

func uniforms(
    resolution: CGSize,
    scale: CGFloat,
    time: Double,
    sourceRect: CGRect,
    parameters: [Float]
) -> Uniforms {
    var params = SIMD8<Float>(repeating: 0)
    for (index, value) in parameters.prefix(maxShaderParameters).enumerated() {
        params[index] = value
    }
    return Uniforms(
        resolution: SIMD2(Float(resolution.width), Float(resolution.height)),
        scale: Float(scale),
        time: Float(time),
        sourceOrigin: SIMD2(Float(sourceRect.origin.x), Float(sourceRect.origin.y)),
        sourceSize: SIMD2(Float(sourceRect.width), Float(sourceRect.height)),
        params: params
    )
}
