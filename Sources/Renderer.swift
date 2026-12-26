import AppKit
import Metal
import os
import QuartzCore

enum RenderError: LocalizedError {
    case metalUnavailable
    case commandQueueUnavailable
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return String(localized: "this machine has no Metal device")
        case .commandQueueUnavailable:
            return String(localized: "could not create a Metal command queue")
        case .noDisplay:
            return String(localized: "the selected display is not connected")
        }
    }
}

/// рисует кадр эффекта в слой Metal: ничего не захватывает, только накладывает сверху.
/// один и тот же рендерер обслуживает оверлей на экране и превью в настройках,
/// поэтому композиция у них совпадает по построению
final class OverlayRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let submissions = DispatchQueue(label: "dev.boundlessend.SubvenioScreen.render", qos: .userInteractive)

    // команды владеют снимком параметров и ресурсами Metal. AppKit на очереди рендера не вызывается
    private struct Frame: @unchecked Sendable {
        let layer: CAMetalLayer
        let pipeline: MTLRenderPipelineState
        let uniforms: Uniforms
        let source: MTLTexture?
        let completion: @Sendable () -> Void
    }

    private let frames = OSAllocatedUnfairLock(initialState: LatestFrameQueue<Frame>())

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw RenderError.metalUnavailable
        }
        guard let queue = device.makeCommandQueue() else {
            throw RenderError.commandQueueUnavailable
        }
        self.device = device
        self.queue = queue
    }

    /// подгоняет слой под размер в точках и рисует кадр.
    /// completion зовётся, когда GPU закончил работу с кадром: раньше отпускать
    /// текстуру захвата нельзя, её поверхность вернётся в пул под следующий кадр
    @MainActor
    func draw(
        in layer: CAMetalLayer,
        pipeline: MTLRenderPipelineState,
        size: CGSize,
        scale: CGFloat,
        time: Double,
        sourceRect: CGRect,
        parameters: [Float],
        source: MTLTexture?,
        completion: @escaping @Sendable () -> Void
    ) {
        // переприсваивание размера пересобирает пул drawable, поэтому только при изменении
        let drawableSize = CGSize(width: size.width * scale, height: size.height * scale)
        if layer.drawableSize != drawableSize {
            layer.contentsScale = scale
            layer.drawableSize = drawableSize
        }
        let frame = Frame(
            layer: layer,
            pipeline: pipeline,
            uniforms: uniforms(
                resolution: layer.drawableSize,
                scale: scale,
                time: time,
                sourceRect: sourceRect,
                parameters: parameters
            ),
            source: source,
            completion: completion
        )
        let result = frames.withLock { $0.submit(frame) }
        result.replaced?.completion()
        if result.start { submit(frame) }
    }

    private func submit(_ frame: Frame) {
        submissions.async { [self] in
            encode(frame) {
                frame.completion()
                if let pending = self.frames.withLock({ $0.finish() }) {
                    self.submit(pending)
                }
            }
        }
    }

    private func encode(_ frame: Frame, completion: @escaping @Sendable () -> Void) {
        // autoreleasepool вокруг кадра: без него drawable живут до конца витка
        // runloop, и на нескольких слоях сразу пул упирается сам в себя
        autoreleasepool {
            let trace = RenderMetrics.log.signpostsEnabled
            let start = trace ? CACurrentMediaTime() : 0
            let next = frame.layer.nextDrawable()
            if trace {
                os_signpost(.event, log: RenderMetrics.log, name: "Drawable wait", "ms %.3f", (CACurrentMediaTime() - start) * 1000)
            }
            guard let drawable = next,
                  let buffer = queue.makeCommandBuffer() else {
                RenderMetrics.event("Drawable unavailable")
                completion()
                return
            }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
                completion()
                return
            }
            encoder.setRenderPipelineState(frame.pipeline)
            var uniforms = frame.uniforms
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            if let source = frame.source {
                encoder.setFragmentTexture(source, index: 0)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            if trace {
                drawable.addPresentedHandler { _ in RenderMetrics.event("Presented") }
            }
            buffer.addCompletedHandler { command in
                if trace {
                    let duration = (command.gpuEndTime - command.gpuStartTime) * 1000
                    os_signpost(.event, log: RenderMetrics.log, name: "GPU frame", "ms %.3f", duration)
                }
                completion()
            }
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

/// такт анимации приходит с частотой того дисплея, на котором лежит вью, а не главного
func startDisplayLink(
    on view: NSView,
    target: AnyObject,
    selector: Selector,
    framesPerSecond: Float
) -> CADisplayLink {
    let link = view.displayLink(target: target, selector: selector)
    link.preferredFrameRateRange = CAFrameRateRange(
        minimum: framesPerSecond / 2,
        maximum: framesPerSecond,
        preferred: framesPerSecond
    )
    // .common, иначе анимация встаёт на время открытого меню
    link.add(to: .main, forMode: .common)
    return link
}
