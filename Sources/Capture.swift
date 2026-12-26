import AppKit
import CoreVideo
import Metal
import os
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case accessDenied
    case overlayMissing
    case noDisplay
    case displayGone(id: CGDirectDisplayID)
    case notRunning
    case textureCacheFailed(code: CVReturn)

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return String(localized: "no Screen Recording permission")
        case .notRunning:
            return String(localized: "the capture stream is not running")
        case .overlayMissing:
            return String(localized: "The overlay could not be excluded from capture. Try again.")
        case .noDisplay:
            return String(localized: "ScreenCaptureKit returned no displays")
        case let .displayGone(id):
            return String(
                format: String(localized: "display %lld is no longer connected"),
                Int(id)
            )
        case let .textureCacheFailed(code):
            return String(
                format: String(localized: "could not create CVMetalTextureCache, code %lld"),
                Int(code)
            )
        }
    }
}

/// рычаги нагрузки уровня 3, общие для всех пресетов: захват в полном разрешении
/// на 120 Гц стоит дорого, а разница на ретро-эффекте почти не видна
struct CaptureQuality: Equatable {
    /// доля нативного разрешения дисплея
    var scale: Double
    /// потолок кадров в секунду, 0 означает частоту дисплея
    var frameRateCap: Int
}

/// разрешение спрашиваем лениво, только когда включают шейдер уровня 3
func hasScreenRecordingAccess() -> Bool {
    CGPreflightScreenCaptureAccess()
}

/// системный диалог, показывается один раз за всё время жизни установки.
/// дальше пользователя надо вести в системные настройки руками
func requestScreenRecordingAccess() -> Bool {
    CGRequestScreenCaptureAccess()
}

func openScreenRecordingSettings() {
    let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    NSWorkspace.shared.open(url)
}

/// кадр захвата вместе с тем, что удерживает его пиксели живыми.
/// MTLTexture смотрит на IOSurface из пула захвата: отпустишь CVMetalTexture
/// или CVPixelBuffer раньше отрисовки, и пул отдаст поверхность следующему кадру,
/// а на экран попадёт мусор.
///
/// Sendable без проверки компилятора: кадр пересекает поток ровно один раз, от очереди
/// захвата к главному, и после создания не меняется. никто, кроме отрисовки, его не читает
struct CapturedFrame: @unchecked Sendable {
    let texture: MTLTexture
    private let cvTexture: CVMetalTexture
    private let pixelBuffer: CVPixelBuffer

    init(texture: MTLTexture, cvTexture: CVMetalTexture, pixelBuffer: CVPixelBuffer) {
        self.texture = texture
        self.cvTexture = cvTexture
        self.pixelBuffer = pixelBuffer
    }
}

/// то в дисплее, что задаётся при старте потока и не меняется на лету
struct DisplayProfile: Equatable {
    let size: CGSize
    let scale: CGFloat
    let framesPerSecond: Int
}

/// доставляет кадры с очереди захвата на главный поток.
/// отдельный тип, потому что колбэк ScreenCaptureKit приходит вне главного потока,
/// а вью изолировано главным актором
final class FrameSink: @unchecked Sendable {
    private weak var view: OverlayView?
    private let frames = OSAllocatedUnfairLock(initialState: LatestFrameQueue<CapturedFrame>())

    init(view: OverlayView) {
        self.view = view
    }

    @MainActor
    func invalidate() {
        view = nil
    }

    func deliver(_ frame: CapturedFrame) {
        let result = frames.withLock { $0.submit(frame) }
        if result.replaced != nil { RenderMetrics.event("Capture dropped") }
        if result.start { draw(frame) }
    }

    private func draw(_ frame: CapturedFrame) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = self.view else { return }
            view.render(source: frame.texture) {
                withExtendedLifetime(frame) {
                    if let next = self.frames.withLock({ $0.finish() }) {
                        self.draw(next)
                    }
                }
            }
        }
    }
}

/// бэкенд уровня 3: захват экрана в текстуру Metal без копирования на CPU.
///
/// поток и фильтр принадлежат главному актору. очередь кадров использует
/// неизменяемые ссылки на кеш и синхронизированный приёмник
final class CaptureController: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let textureCache: CVMetalTextureCache
    private let sink: FrameSink
    private let displayID: CGDirectDisplayID
    private let overlayWindowID: CGWindowID
    private let onStop: CaptureSession.Failure
    @MainActor private var stream: SCStream?
    @MainActor private var running = false
    @MainActor private var filter: SCContentFilter?
    private let sampleQueue = DispatchQueue(label: "dev.boundlessend.SubvenioScreen.capture")

    @MainActor
    init(
        device: MTLDevice,
        view: OverlayView,
        displayID: CGDirectDisplayID,
        overlayWindowID: CGWindowID,
        onStop: @escaping CaptureSession.Failure
    ) throws {
        self.sink = FrameSink(view: view)
        self.displayID = displayID
        self.overlayWindowID = overlayWindowID
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw CaptureError.textureCacheFailed(code: status)
        }
        self.textureCache = cache
        self.onStop = onStop
    }

    @MainActor
    func start(_ options: StreamOptions) async throws {
        let filter = try await makeFilter()
        try Task.checkCancellation()
        let config = configuration(for: filter, options: options)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        self.filter = filter
        self.stream = stream
        do {
            try await stream.startCapture()
        } catch {
            self.stream = nil
            throw error
        }
        // если отменили во время startCapture, остановить поток после подтверждения старта
        guard !Task.isCancelled, self.stream === stream else {
            try await stream.stopCapture()
            return
        }
        running = true
        RenderMetrics.event("Stream started")
        Log.capture.info("capture started: \(config.width)x\(config.height) at \(options.framesPerSecond) fps")
    }

    @MainActor
    func update(_ options: StreamOptions, refreshFilter: Bool) async throws {
        guard let stream, let current = filter else { throw CaptureError.notRunning }
        var filter = current
        if refreshFilter {
            filter = try await makeFilter()
            try Task.checkCancellation()
            try await stream.updateContentFilter(filter)
            try Task.checkCancellation()
            self.filter = filter
        }
        try await stream.updateConfiguration(configuration(for: filter, options: options))
        RenderMetrics.event("Stream updated")
    }

    @MainActor
    private func makeFilter() async throws -> SCContentFilter {
        guard hasScreenRecordingAccess() else { throw CaptureError.accessDenied }
        for attempt in 0..<4 {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else { throw CaptureError.noDisplay }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.displayGone(id: displayID)
            }
            // исключаем только оверлей, настройки должны оставаться видимыми
            if let overlay = content.windows.first(where: { $0.windowID == overlayWindowID }) {
                return SCContentFilter(display: display, excludingWindows: [overlay])
            }
            if attempt < 3 {
                Log.capture.warning("overlay not visible to ScreenCaptureKit yet, retrying")
                try await Task.sleep(for: .milliseconds(30 * (attempt + 1)))
            }
        }
        throw CaptureError.overlayMissing
    }

    @MainActor
    private func configuration(for filter: SCContentFilter, options: StreamOptions) -> SCStreamConfiguration {
        let quality = options.quality
        let configuration = SCStreamConfiguration()
        // размер берётся у самого фильтра, а не считается из NSScreen: contentRect
        // и pointPixelScale описывают то, что этот фильтр реально отдаст,
        // и на нестандартных масштабах не расходятся с ним
        configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale) * quality.scale)
        configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale) * quality.scale)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // кадр приходит в том же пространстве, в котором оверлей его потом покажет:
        // иначе на Display P3 шейдер получал одни числа, а рисовал по другим,
        // и «честное чёрно-белое» зависело от того, к какому монитору подключились
        configuration.colorSpaceName = CGColorSpace.sRGB
        // по умолчанию курсор рисует система поверх эффекта: попав внутрь кадра, он отстаёт
        // на всю задержку пайплайна и читается как лаг мыши
        configuration.showsCursor = options.showsCursor
        configuration.queueDepth = options.queueDepth
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.framesPerSecond))

        return configuration
    }

    @MainActor
    func stop() {
        sink.invalidate()
        filter = nil
        guard let stream else { return }
        self.stream = nil
        guard running else { return }
        running = false
        RenderMetrics.event("Stream stopping")
        Log.capture.info("capture stream stopping")
        stream.stopCapture { error in
            if let error {
                Log.capture.error("stream stopped with error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              isCompleteFrame(sampleBuffer) else { return }

        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            CVPixelBufferGetWidth(pixelBuffer),
            CVPixelBufferGetHeight(pixelBuffer),
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess,
              let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else {
            Log.capture.error("frame did not become an MTLTexture, code \(status)")
            return
        }

        sink.deliver(CapturedFrame(texture: texture, cvTexture: cvTexture, pixelBuffer: pixelBuffer))
    }

    /// кадры со статусом idle или blank приходят без свежей картинки, рисовать их нельзя
    private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int else {
            return true
        }
        return SCFrameStatus(rawValue: raw) == .complete
    }

    // MARK: - SCStreamDelegate

    /// сюда прилетает отзыв разрешения в системных настройках. делегат зовут не с главного
    /// потока, а состояние живёт на нём
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.stream === stream else { return }
                self.stream = nil
                self.running = false
                self.onStop(error)
            }
        }
    }
}

extension CaptureController: CaptureDriver {}
