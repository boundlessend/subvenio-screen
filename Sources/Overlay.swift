import AppKit
import Metal
import QuartzCore

/// вью с CAMetalLayer в качестве backing layer: статичный шейдер перерисовывается
/// только при смене геометрии, анимированный гоняет контроллер
final class OverlayView: NSView {
    /// время шейдера идёт по кругу раз в сутки: дальше оно перестаёт помещаться
    /// во float32 без потери шага между кадрами, а скачок фазы раз в сутки не виден
    private static let timeWrap: CFTimeInterval = 86_400

    private let renderer: OverlayRenderer

    var pipeline: MTLRenderPipelineState?
    var parameters: [Float] = [] {
        didSet { needsFrame = true }
    }
    var cadence = FrameCadence()
    private var needsFrame = true
    /// анимация разрешена: время отсчитывается прямо при отрисовке. хранить момент
    /// времени в поле нельзя - кадры уровня 3 приходят со своей очереди и своего
    /// такта не имеют, и такой шейдер рисовался бы вечно на нуле
    var isAnimated = false
    var startTime = CACurrentMediaTime()
    /// какой кусок кадра дисплея показывает этот оверлей, в долях от кадра
    var sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// уровень 3 рисует только по кадру захвата: без него шейдер прочитал бы пустую
    /// текстуру и выдал чёрный кадр между настоящими
    var expectsSource = false

    init(renderer: OverlayRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("не используется")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        // два drawable, а не три: третий покупает пропускную способность ценой
        // лишнего кадра задержки, а слой поверх живого экрана должен совпадать
        // с тем, что под ним
        layer.maximumDrawableCount = 2
        // пространство задаётся явно, иначе числа шейдера читаются как координаты
        // дисплея: на Display P3 тот же тинт выходил насыщеннее задуманного,
        // и превью с экраном расходились по цвету. пресеты писались в sRGB
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return layer
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        render()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        render()
    }

    /// перерисовка без кадра захвата: геометрия, значения ползунков, тик анимации
    func render(tick: Bool = false) {
        render(source: nil, tick: tick, completion: {})
    }

    /// completion зовётся всегда, в том числе когда рисовать нечем: на нём висит
    /// и время жизни кадра захвата, и флаг занятости, который иначе залипнет
    func render(source: MTLTexture?, tick: Bool = false, completion: @escaping @Sendable () -> Void) {
        guard let layer = layer as? CAMetalLayer,
              let pipeline,
              let scale = window?.backingScaleFactor,
              source != nil || !expectsSource else {
            completion()
            return
        }

        let time = isAnimated
            ? (CACurrentMediaTime() - startTime).truncatingRemainder(dividingBy: Self.timeWrap)
            : 0
        guard cadence.shouldDraw(time: time, force: !tick || needsFrame) else {
            completion()
            return
        }
        needsFrame = false
        renderer.draw(
            in: layer,
            pipeline: pipeline,
            size: bounds.size,
            scale: scale,
            time: time,
            sourceRect: sourceRect,
            parameters: parameters,
            source: source,
            completion: completion
        )
    }
}

/// прозрачное окно поверх всего: клики и клавиши уходят в приложения под ним
final class OverlayWindow: NSWindow {
    /// contentView задаётся здесь и другим быть не может: приведение на каждом
    /// месте вызова оборачивалось веткой, в которую не попасть
    let view: OverlayView

    init(screen: NSScreen, renderer: OverlayRenderer) {
        view = OverlayView(renderer: renderer)
        super.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        // выше меню-бара и Dock
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // просьба не показывать оверлей в чужом захвате экрана. с macOS 15.4
        // ScreenCaptureKit её не смотрит, поэтому свою петлю уровня 3 закрывает
        // не она, а исключение окна из SCContentFilter
        sharingType = .none
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// показывает и убирает оверлей, компилирует шейдеры и гоняет анимацию.
/// живёт на главном акторе: трогает окно, вью и display link
@MainActor
final class OverlayController {
    private var cachedRenderer: OverlayRenderer?
    private var window: OverlayWindow?
    private let pipelines = PipelineCache.shared
    private var displayLink: CADisplayLink?
    private var currentPlugin: ShaderPlugin?
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    /// эффект накрывает весь дисплей, а не рамку чужого окна: только такой оверлей
    /// подстраивается сам, когда у дисплея меняется разрешение или масштаб
    private var coversWholeDisplay = false
    private var capture: CaptureSession?
    /// экран спит или система уходит в сон: рисовать некуда, а батарею жалко
    private var isPaused = false

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspace.addObserver(self, selector: #selector(pause), name: name, object: nil)
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            workspace.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }
        // системная настройка «уменьшать движение» касается нас напрямую: анимированные
        // пресеты это мигание и шум на весь экран
        workspace.addObserver(
            self,
            selector: #selector(reduceMotionDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: .NSProcessInfoPowerStateDidChange,
            object: nil
        )
    }

    func pipeline(for plugin: ShaderPlugin) async throws -> MTLRenderPipelineState {
        try await pipelines.pipeline(for: plugin, device: renderer().device)
    }

    func show(
        plugin: ShaderPlugin,
        pipeline: MTLRenderPipelineState,
        parameters: [Float],
        displayID: CGDirectDisplayID,
        frame: CGRect,
        windowMode: Bool
    ) throws {
        let renderer = try renderer()
        guard let target = screen(for: displayID) else { throw RenderError.noDisplay }
        currentPlugin = plugin
        currentDisplayID = displayID
        coversWholeDisplay = !windowMode
        let window = OverlayWindow(screen: target, renderer: renderer)
        window.setFrame(frame, display: true)
        let view = window.view
        view.pipeline = pipeline
        view.parameters = parameters
        view.cadence = FrameCadence(plugin: plugin)
        view.sourceRect = sourceRect(for: frame, in: target.frame)
        view.expectsSource = plugin.manifest.level == .capture
        view.startTime = CACurrentMediaTime()
        window.orderFrontRegardless()
        self.window = window
        setAnimating(plugin.isAnimated)
        view.render()
    }

    /// окно под эффектом переехало или изменило размер
    func updateFrame(_ frame: CGRect) {
        guard let window, let target = screen(for: currentDisplayID) else { return }
        let view = window.view
        window.setFrame(frame, display: true)
        view.sourceRect = sourceRect(for: frame, in: target.frame)
        if !isTicking, capture == nil {
            view.render()
        }
    }

    /// правка слайдера в настройках доезжает до работающего эффекта без перезапуска
    func updateParameters(_ values: [Float]) {
        guard let view = window?.view else { return }
        view.parameters = values
        // анимированный пресет и захват перерисуются сами со следующим кадром
        if !isTicking, capture == nil {
            view.render()
        }
    }

    func startCapture(
        showsCursor: Bool,
        quality: CaptureQuality,
        onReady: @escaping () -> Void,
        onStop: @escaping CaptureSession.Failure
    ) throws {
        let id = currentDisplayID
        guard let window, let profile = displayProfile(id) else { throw RenderError.noDisplay }
        let device = try renderer().device
        let windowID = CGWindowID(window.windowNumber)
        let view = window.view
        let options = StreamOptions(
            profile: profile, showsCursor: showsCursor, quality: quality,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        let session = CaptureSession(options: options, makeDriver: { failure in
            try CaptureController(
                device: device, view: view, displayID: id, overlayWindowID: windowID, onStop: failure
            )
        }, onReady: onReady, onStop: onStop)
        capture = session
        if !isPaused { session.resume() }
    }

    func configureCapture(quality: CaptureQuality? = nil, showsCursor: Bool? = nil) {
        guard let capture, let profile = displayProfile(currentDisplayID) else { return }
        capture.configure(StreamOptions(
            profile: profile, showsCursor: showsCursor ?? capture.options.showsCursor,
            quality: quality ?? capture.options.quality,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        ))
    }

    func hide() {
        stopTicking()
        capture?.pause()
        capture = nil
        window?.orderOut(nil)
        window = nil
        currentPlugin = nil
    }

    /// пресеты пропали с диска: их скомпилированные пайплайны больше не нужны
    func forgetPipelines(keeping identifiers: Set<String>) {
        pipelines.forget(keeping: identifiers)
    }

    private func displayProfile(_ displayID: CGDirectDisplayID) -> DisplayProfile? {
        guard let target = screen(for: displayID) else { return nil }
        return DisplayProfile(
            size: target.frame.size,
            scale: target.backingScaleFactor,
            // часть виртуальных дисплеев (DisplayLink, Sidecar) отдаёт нулевую частоту,
            // а из неё вышел бы нулевой timescale, то есть невалидный CMTime у захвата
            framesPerSecond: target.maximumFramesPerSecond > 0
                ? target.maximumFramesPerSecond
                : 60
        )
    }

    private func renderer() throws -> OverlayRenderer {
        if let cachedRenderer {
            return cachedRenderer
        }
        let renderer = try OverlayRenderer()
        cachedRenderer = renderer
        return renderer
    }

    // MARK: - тики анимации

    private var isTicking: Bool { displayLink != nil }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func setAnimating(_ animating: Bool) {
        stopTicking()
        guard let view = window?.view else { return }
        // системная настройка «уменьшать движение» и сон экрана останавливают само
        // время шейдера, а не только такт: иначе уровень 3 продолжал бы анимировать
        // по кадрам захвата, которые приходят независимо от нас
        view.isAnimated = animating && !isPaused && !reduceMotion

        // уровень 3 перерисовывается на каждом кадре захвата и второго такта не просит:
        // тик всё равно рисовать нечем, source у него пустой
        guard view.isAnimated, !view.expectsSource else { return }

        // режим энергосбережения означает, что человек считает проценты батареи,
        // а не кадры ретро-эффекта
        displayLink = startDisplayLink(
            on: view,
            target: self,
            selector: #selector(tick),
            framesPerSecond: ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 : 60
        )
    }

    private func stopTicking() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick() {
        window?.view.render(tick: true)
    }

    // MARK: - реакции на систему

    @objc private func screenParametersDidChange() {
        guard let window, let target = screen(for: currentDisplayID) else { return }
        Log.overlay.info(
            "screen parameters changed: window \(String(describing: window.frame), privacy: .private), screen \(String(describing: target.frame), privacy: .private)"
        )
        // рамку окна под чужим окном пересчитает трекер, здесь только полноэкранный случай.
        // сравнивать размеры бесполезно: они расходятся ровно тогда, когда подстроиться и надо
        if coversWholeDisplay, window.frame != target.frame {
            window.setFrame(target.frame, display: true)
            window.view.render()
        }
        configureCapture()
    }

    @objc private func pause() {
        guard !isPaused else { return }
        Log.overlay.info("pausing: screen asleep")
        isPaused = true
        stopTicking()
        capture?.pause()
    }

    @objc private func resume() {
        guard isPaused else { return }
        Log.overlay.info(
            "resuming: window \(String(describing: self.window?.frame), privacy: .private)"
        )
        isPaused = false
        setAnimating(currentPlugin?.isAnimated ?? false)
        configureCapture()
        capture?.resume()
    }

    @objc private func reduceMotionDidChange() {
        setAnimating(currentPlugin?.isAnimated ?? false)
    }

    /// вошли или вышли из энергосбережения: частота задаётся при запуске и анимации,
    /// и захвата, поэтому пересобираем оба
    @objc private func powerStateDidChange() {
        setAnimating(currentPlugin?.isAnimated ?? false)
        configureCapture()
    }
}
