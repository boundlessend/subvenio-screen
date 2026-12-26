import AppKit
import Combine

/// что предложить человеку кроме «понятно»: путь к папке в тексте ошибки читается
/// как часть поломки, а кнопка ведёт туда, где её можно исправить
enum EffectRecovery {
    case openShadersFolder
}

/// проблема, о которой надо сказать пользователю. фоновое приложение без окна не имеет
/// права перекрывать чужую работу модальным диалогом, поэтому статус живёт в меню-баре
struct EffectStatus {
    let title: String
    let message: String
    let recovery: EffectRecovery?
}

/// куда ложится эффект: рамка и экран, которому она принадлежит. на весь дисплей
/// это выбранный монитор, в оконном режиме тот, на котором сейчас лежит окно
struct EffectTarget {
    let frame: CGRect
    let screen: NSScreen

    var displayID: CGDirectDisplayID { screen.displayID }
}

/// состояние эффекта: какой пресет выбран, включён ли он и с какими параметрами.
/// бэкенды выбираются по уровню плагина, активным остаётся ровно один.
/// живёт на главном акторе: трогает окна, таймеры и публикует состояние в UI
@MainActor
final class EffectController: ObservableObject {
    private static let enabledKey = "effectEnabled"
    private static let selectedShaderKey = "selectedShader"
    private static let selectedDisplayKey = "selectedDisplay"
    private static let captureScaleKey = "capture.scale"
    private static let captureFrameRateKey = "capture.frameRateCap"
    private static let windowModeKey = "windowMode"
    private static let keepsOverFullScreenVideoKey = "keepsOverFullScreenVideo"

    @Published private(set) var plugins: [ShaderPlugin] = []
    @Published private(set) var loadErrors: [PluginError] = []
    @Published private(set) var isEnabled = false
    /// запуск уровня 3 асинхронный, и пока он идёт, isEnabled ещё false.
    /// публикуется, потому что по нему рисуется переключатель в настройках
    @Published private(set) var isStarting = false
    @Published private(set) var status: EffectStatus?

    /// эффект на экране или как раз туда едет. смена пресета в момент подъёма
    /// потока захвата иначе терялась бы: didSet смотрел бы на ещё выключенный эффект
    var isActive: Bool { isEnabled || isStarting }
    /// список экранов меняется редко, а читается на каждый перерасчёт настроек
    @Published private(set) var displays: [DisplayChoice] = availableDisplays()

    @Published var selectedIdentifier: String? {
        didSet {
            guard selectedIdentifier != oldValue else { return }
            UserDefaults.standard.set(selectedIdentifier, forKey: Self.selectedShaderKey)
            if isActive {
                enable()
            }
        }
    }

    /// на какой монитор кладём эффект. один активный эффект на один дисплей:
    /// независимые пресеты на нескольких мониторах сразу потребуют по контроллеру на дисплей
    @Published var selectedDisplayID: CGDirectDisplayID {
        didSet {
            guard selectedDisplayID != oldValue else { return }
            UserDefaults.standard.set(Int(selectedDisplayID), forKey: Self.selectedDisplayKey)
            if isActive {
                enable()
            } else if waitingForDisplay, screen(for: selectedDisplayID) != nil {
                // эффект сняли вместе с пропавшим монитором, и человек выбрал другой:
                // это и есть просьба вернуть его, ждать ещё одного события о дисплеях незачем
                waitingForDisplay = false
                clearStatus()
                enable()
            }
        }
    }

    /// эффект только в области выбранного окна вместо всего дисплея
    @Published var windowModeEnabled: Bool {
        didSet {
            guard windowModeEnabled != oldValue else { return }
            UserDefaults.standard.set(windowModeEnabled, forKey: Self.windowModeKey)
            if isActive {
                enable()
            } else {
                tracker = nil
            }
        }
    }

    /// эффект не уходит и с полноэкранного видео. по умолчанию уходит: фильм под
    /// зерном и сепией это чужая картинка, испорченная без спроса
    @Published var keepsOverFullScreenVideo: Bool {
        didSet {
            guard keepsOverFullScreenVideo != oldValue else { return }
            UserDefaults.standard.set(keepsOverFullScreenVideo, forKey: Self.keepsOverFullScreenVideoKey)
            if isActive {
                enable()
            }
        }
    }

    @Published var trackedWindowID: CGWindowID? {
        didSet {
            guard trackedWindowID != oldValue, isActive, windowModeEnabled else { return }
            enable()
        }
    }

    /// общий рычаг нагрузки уровня 3, а не свойство пресета: слабой машине нужен
    /// половинный буфер для любого шейдера захвата
    @Published var captureQuality: CaptureQuality {
        didSet {
            guard captureQuality != oldValue else { return }
            UserDefaults.standard.set(captureQuality.scale, forKey: Self.captureScaleKey)
            UserDefaults.standard.set(captureQuality.frameRateCap, forKey: Self.captureFrameRateKey)
            overlay.configureCapture(quality: captureQuality)
        }
    }

    private let overlay = OverlayController()
    private let gamma = GammaController()
    private let settings = PluginSettings()
    private var tracker: WindowTracker?
    private var watcher: PluginWatcher?
    /// номер поколения включения: пока асинхронный старт уровня 3 идёт, эффект могли
    /// выключить. состояние «включено» с чужим номером означало бы работу без окна
    private var enableGeneration = 0
    private var activation: Task<Void, Never>?
    /// неудача установки встроенных пресетов: она случается один раз за запуск,
    /// а список ошибок пересобирается на каждое чтение папки
    private var installError: PluginError?
    /// эффект сняли, потому что дисплей отключили: его вернут, когда монитор придёт назад
    private var waitingForDisplay = false
    /// экран, на котором эффект лежит сейчас. в оконном режиме он задаётся окном,
    /// а не выбором в настройках, и по нему видно, что окно уехало на другой монитор
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private let fullScreen = FullScreenVideoWatch()

    init() {
        let defaults = UserDefaults.standard
        let storedDisplay = defaults.integer(forKey: Self.selectedDisplayKey)
        selectedDisplayID = storedDisplay > 0 ? CGDirectDisplayID(storedDisplay) : CGMainDisplayID()
        selectedIdentifier = defaults.string(forKey: Self.selectedShaderKey)
        windowModeEnabled = defaults.bool(forKey: Self.windowModeKey)
        keepsOverFullScreenVideo = defaults.bool(forKey: Self.keepsOverFullScreenVideoKey)
        let storedScale = defaults.double(forKey: Self.captureScaleKey)
        captureQuality = CaptureQuality(
            scale: storedScale > 0 ? storedScale : 1,
            frameRateCap: defaults.integer(forKey: Self.captureFrameRateKey)
        )

        installBundled()
        reload()
        watcher = PluginWatcher(directory: shadersDirectory()) { [weak self] in
            self?.reload()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        fullScreen.onChange = { [weak self] in self?.enable() }
    }

    /// без отката на первый попавшийся пресет: выбор пользователя не подменяется молча
    var selectedPlugin: ShaderPlugin? {
        guard let selectedIdentifier else {
            // на свежей установке выбора ещё нет, и он достаётся алфавиту. пусть
            // достанется самому дешёвому уровню: иначе первое же нажатие хоткея
            // на новой машине упирается в запрос разрешения на запись экрана
            return plugins.first { $0.manifest.level == .gammaLUT } ?? plugins.first
        }
        return plugins.first { $0.identifier == selectedIdentifier }
    }

    func clearStatus() {
        status = nil
    }

    /// следующий по списку, по кругу. список тот же, что в меню и в настройках,
    /// поэтому порядок перебора совпадает с тем, что человек там видит
    func selectNextPlugin() {
        guard !plugins.isEmpty else {
            reportMissingPlugin()
            return
        }
        let current = selectedPlugin.flatMap { plugin in
            plugins.firstIndex { $0.identifier == plugin.identifier }
        }
        let next = current.map { ($0 + 1) % plugins.count } ?? 0
        selectedIdentifier = plugins[next].identifier
    }

    // MARK: - плагины и параметры

    /// встроенные пресеты ставятся один раз за запуск. делать это на каждое чтение папки
    /// значило бы писать в неё в ответ на чужую запись: наблюдатель разбудил бы себя сам
    private func installBundled() {
        do {
            try installBundledPlugins(into: shadersDirectory())
            installError = nil
        } catch {
            installError = .installFailed(underlying: error)
        }
    }

    func reload() {
        // редакция выбранного пресета до перечитывания папки: по ней видно, изменил ли
        // человек шейдер, который прямо сейчас лежит на экране
        let previous = selectedPlugin
        let loaded = loadPlugins(from: shadersDirectory())
        loadErrors = [installError].compactMap { $0 } + loaded.errors

        guard loaded.isComplete else { return }
        plugins = loaded.plugins
        let live = Set(plugins.map(\.identifier))
        overlay.forgetPipelines(keeping: live)
        // настройки чистятся только по целиком прочитанной папке: пустой список или
        // ошибка загрузки означают сбой чтения, а не удалённые пресеты, и уборка
        // по такому списку стёрла бы значения ползунков у всех
        if !plugins.isEmpty, loadErrors.isEmpty {
            settings.forget(outside: live)
        }

        if isActive, let previous {
            guard live.contains(previous.identifier) else {
                disable()
                selectedIdentifier = previous.identifier
                reportMissingPlugin()
                return
            }
            if selectedPlugin != previous { enable() }
        } else if status?.recovery == .openShadersFolder, selectedPlugin != nil {
            clearStatus()
        }
    }

    /// встроенные пресеты обратно в исходный вид: единственный путь починить тот,
    /// который правили руками и сломали.
    /// ошибка уходит наверх, а не в меню-бар: кнопку нажимают в окне настроек,
    /// и ответ на нажатие человек ждёт там же
    func restoreBundled() throws {
        try restoreBundledPlugins(into: shadersDirectory())
        installError = nil
        reload()
    }

    /// чужой пресет, брошенный на окно настроек
    func installDropped(_ folder: URL) throws {
        try installDroppedPlugin(folder, into: shadersDirectory())
        reload()
    }

    func parameters(for plugin: ShaderPlugin) -> [Float] {
        settings.parameters(for: plugin)
    }

    func setParameter(_ value: Float, at index: Int, for plugin: ShaderPlugin) {
        guard let values = settings.setParameter(value, at: index, for: plugin) else { return }
        if isActive, plugin == selectedPlugin {
            overlay.updateParameters(values)
        }
        objectWillChange.send()
    }

    func resetParameters(for plugin: ShaderPlugin) {
        settings.resetParameters(for: plugin)
        if isActive, plugin == selectedPlugin {
            overlay.updateParameters(plugin.defaultParameters)
        }
        objectWillChange.send()
    }

    /// вызывается при выходе: значения ползунков лежат в памяти до ближайшей пачки
    func flushParameters() {
        settings.flush()
    }

    func showsCursor(for plugin: ShaderPlugin) -> Bool {
        settings.showsCursor(for: plugin)
    }

    func setShowsCursor(_ value: Bool, for plugin: ShaderPlugin) {
        settings.setShowsCursor(value, for: plugin)
        objectWillChange.send()
        if isActive, plugin == selectedPlugin {
            overlay.configureCapture(showsCursor: value)
        }
    }

    // MARK: - включение

    /// при старте эффект восстанавливается молча: запуск по логину не место для
    /// диалога о разрешении, который перекроет вход в систему
    func restoreFromDefaults() {
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        guard let plugin = selectedPlugin else {
            reportMissingPlugin()
            return
        }
        guard plugin.manifest.level != .capture || hasScreenRecordingAccess() else {
            report(
                title: String(localized: "Effect not restored"),
                message: String(
                    format: String(localized: "\"%@\" needs Screen Recording permission. Turn the effect on to grant it."),
                    plugin.manifest.name
                )
            )
            return
        }
        // зонд полного экрана при запуске ещё не осел, и включение сразу мелькнуло бы
        // эффектом поверх уже открытого полноэкранного видео. ждать приходится время,
        // а не сигнал: на обычном рабочем столе первый ответ зонда уже окончательный
        let generation = enableGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + FullScreenProbe.settleTime) { [weak self] in
            MainActor.assumeIsolated {
                // за это время человек мог сам нажать хоткей: его решение главнее
                guard let self, generation == self.enableGeneration else { return }
                self.enable()
            }
        }
    }

    func toggle() {
        // нажатие во время асинхронного старта уровня 3 отменяет его, а не пропадает:
        // человек, нажавший второй раз, передумал или решил, что не сработало,
        // и молчание в ответ - худший из возможных ответов
        if isActive {
            // выключил человек, а не пропавший монитор: ждать возвращения нечего
            waitingForDisplay = false
            disable()
        } else {
            enable()
        }
    }

    func enable() {
        waitingForDisplay = false
        guard let plugin = selectedPlugin else {
            disable()
            reportMissingPlugin()
            return
        }

        cancelActivation()
        RenderMetrics.event("Effect requested")
        guard let target = target(for: plugin) else {
            disable()
            return
        }
        activeDisplayID = target.displayID

        // фильм в полном экране это чужая картинка: эффект остаётся включённым,
        // но уходит с экрана до выхода из полного экрана
        if keepsOverFullScreenVideo {
            fullScreen.stop()
        } else if fullScreen.yieldsToVideo(on: target.screen) {
            Log.effects.info("full screen video on the display, the effect waits for it to end")
            gamma.deactivate()
            setEnabled(true)
            return
        }

        do {
            switch plugin.kind {
            case let .gamma(settings):
                try gamma.activate(settings, displayID: target.displayID)
                setEnabled(true)
            case .overlay, .capture:
                gamma.deactivate()
                startOverlay(plugin, target: target)
            }
        } catch {
            disable()
            report(
                title: String(localized: "Effect failed to start"),
                message: error.localizedDescription
            )
        }
    }

    private func cancelActivation() {
        enableGeneration += 1
        activation?.cancel()
        activation = nil
        isStarting = false
        tracker = nil
        overlay.hide()
    }

    func disable() {
        cancelActivation()
        fullScreen.stop()
        gamma.deactivate()
        setEnabled(false)
    }

    /// область эффекта: рамка выбранного окна или весь дисплей.
    /// уровень 1 живёт в scanout целиком, областью его не ограничить
    private func target(for plugin: ShaderPlugin) -> EffectTarget? {
        guard windowModeEnabled, plugin.manifest.level != .gammaLUT else {
            guard let target = screen(for: selectedDisplayID) else {
                // выключились не по просьбе человека: монитор вернётся, вернём и эффект.
                // без флага эффект не поднимался после запуска с отстыкованным доком
                waitingForDisplay = true
                report(
                    title: String(localized: "Display unavailable"),
                    message: String(localized: "The display this effect was set to is no longer connected.")
                )
                return nil
            }
            return EffectTarget(frame: target.frame, screen: target)
        }
        guard let id = trackedWindowID else {
            report(
                title: String(localized: "No window selected"),
                message: String(localized: "Pick a window in settings, or turn off window-only mode.")
            )
            return nil
        }
        // выбираем дисплей по положению отслеживаемого окна
        guard let frame = windowFrame(id), let target = screen(containing: frame) else {
            report(
                title: String(localized: "Window unavailable"),
                message: String(localized: "The selected window is closed or minimised.")
            )
            return nil
        }
        return EffectTarget(frame: frame.intersection(target.frame), screen: target)
    }

    private func startTrackingIfNeeded() {
        guard windowModeEnabled, let id = trackedWindowID else { return }
        tracker = WindowTracker(windowID: id) { [weak self] frame in
            guard let self else { return }
            guard let frame else {
                // окно свернули или закрыли: эффект снимается, приложение остаётся работать
                self.disable()
                self.report(
                    title: String(localized: "Effect turned off"),
                    message: String(localized: "The window it followed is closed or minimised.")
                )
                return
            }
            // окно уехало на другой монитор: одним переносом рамки тут не обойтись,
            // потому что доли кадра и поток захвата привязаны к прежнему экрану
            guard let target = screen(containing: frame), target.displayID == self.activeDisplayID else {
                self.enable()
                return
            }
            self.overlay.updateFrame(frame.intersection(target.frame))
        }
        tracker?.resume()
    }

    /// вызывается при выходе: иначе после закрытия экран остался бы перекрашенным
    func restoreGamma() {
        gamma.deactivate()
    }

    private func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            status = nil
        }
    }

    /// пустая папка и исчезнувший пресет это разные беды: во втором случае
    /// шейдеры на месте, просто выбранного среди них больше нет
    private func reportMissingPlugin() {
        // обе беды чинятся в одной и той же папке, поэтому обе ведут туда кнопкой,
        // а не показывают путь строкой посреди текста ошибки
        guard let identifier = selectedIdentifier, !plugins.isEmpty else {
            setStatus(
                title: String(localized: "No shaders found"),
                message: String(localized: "The shaders folder holds no presets. Restore the bundled ones in settings, or put a preset in yourself."),
                recovery: .openShadersFolder
            )
            return
        }
        setStatus(
            title: String(localized: "Preset unavailable"),
            message: String(
                format: String(localized: "\"%@\" is no longer in the shaders folder. Pick another preset."),
                identifier
            ),
            recovery: .openShadersFolder
        )
    }

    private func report(title: String, message: String) {
        setStatus(title: title, message: message, recovery: nil)
    }

    private func setStatus(title: String, message: String, recovery: EffectRecovery?) {
        Log.effects.error("\(title, privacy: .private): \(message, privacy: .private)")
        status = EffectStatus(title: title, message: message, recovery: recovery)
    }

    @objc private func screensDidChange() {
        displays = availableDisplays()

        // пропал экран, на котором эффект лежит сейчас: в оконном режиме это не тот,
        // что выбран в настройках, а тот, на котором стоит отслеживаемое окно
        if isActive, screen(for: activeDisplayID) == nil {
            disable()
            // выключили не по просьбе человека, а потому что рисовать стало некуда
            waitingForDisplay = true
            report(
                title: String(localized: "Effect turned off"),
                message: String(localized: "The display this effect was set to is no longer connected.")
            )
            return
        }
        // монитор вернулся: отстыкованный ноутбук не повод заставлять человека
        // включать эффект заново каждый раз
        guard waitingForDisplay, screen(for: selectedDisplayID) != nil else { return }
        waitingForDisplay = false
        clearStatus()
        enable()
    }

    private func startOverlay(_ plugin: ShaderPlugin, target: EffectTarget) {
        let generation = enableGeneration
        isStarting = true
        if plugin.manifest.level == .capture {
            let granted = ensureScreenRecordingAccess(for: plugin.manifest.name)
            guard generation == enableGeneration else { return }
            guard granted else {
                disable()
                return
            }
        }
        activation = Task { [weak self] in
            guard let self, generation == self.enableGeneration else { return }
            do {
                let pipeline = try await self.overlay.pipeline(for: plugin)
                guard generation == self.enableGeneration else { return }
                guard let current = self.target(for: plugin) else {
                    self.disable()
                    return
                }
                guard current.displayID == target.displayID else {
                    self.enable()
                    return
                }
                try self.overlay.show(
                    plugin: plugin, pipeline: pipeline, parameters: self.parameters(for: plugin),
                    displayID: current.displayID, frame: current.frame, windowMode: self.windowModeEnabled
                )
                if plugin.manifest.level == .capture {
                    try self.connectCapture(plugin, generation: generation)
                } else {
                    self.didStart()
                }
            } catch {
                guard generation == self.enableGeneration else { return }
                self.didFail(error, starting: true)
            }
        }
    }

    private func connectCapture(_ plugin: ShaderPlugin, generation: Int) throws {
        try overlay.startCapture(
            showsCursor: showsCursor(for: plugin), quality: captureQuality,
            onReady: { [weak self] in
                guard let self, generation == self.enableGeneration, self.isStarting else { return }
                self.didStart()
            }, onStop: { [weak self] error in
                guard let self, generation == self.enableGeneration else { return }
                self.didFail(error, starting: self.isStarting)
            }
        )
    }

    private func didStart() {
        isStarting = false
        setEnabled(true)
        startTrackingIfNeeded()
    }

    private func didFail(_ error: Error, starting: Bool) {
        let capturing = selectedPlugin?.manifest.level == .capture
        disable()
        waitingForDisplay = screen(for: activeDisplayID) == nil
        let title = starting
            ? String(localized: "Screen capture failed to start")
            : String(localized: "Screen capture stopped")
        report(
            title: capturing ? title : String(localized: "Effect failed to start"),
            message: error.localizedDescription
        )
    }
}
