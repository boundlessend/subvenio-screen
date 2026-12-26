import AppKit

struct TrackedWindow: Identifiable, Hashable {
    let id: CGWindowID
    let title: String
}

/// список чужих окон на экране. держится на CGWindowList, а не на Accessibility:
/// опрос одного окна по id стоит 0.08 мс, то есть 0.5% ядра на 60 Гц, и это дешевле,
/// чем просить у пользователя ещё одно разрешение
func availableWindows() -> [TrackedWindow] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    let ownPID = Int(getpid())

    return list.compactMap { entry in
        guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
              let pid = entry[kCGWindowOwnerPID as String] as? Int,
              pid != ownPID,
              let owner = entry[kCGWindowOwnerName as String] as? String,
              let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
              (bounds["Width"] ?? 0) > 120, (bounds["Height"] ?? 0) > 80 else {
            return nil
        }
        // имя окна без разрешения Screen Recording недоступно, имя приложения доступно всегда
        let name = entry[kCGWindowName as String] as? String
        let title = name.map { "\(owner): \($0)" } ?? owner
        return TrackedWindow(id: id, title: title)
    }
}

/// рамка окна в координатах Cocoa, nil если окно закрыли или свернули
func windowFrame(_ id: CGWindowID) -> CGRect? {
    guard let entry = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id)
        as? [[String: Any]])?.first,
        (entry[kCGWindowIsOnscreen as String] as? Bool) == true,
        let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
        let main = NSScreen.screens.first else {
        return nil
    }

    let x = bounds["X"] ?? 0
    let y = bounds["Y"] ?? 0
    let width = bounds["Width"] ?? 0
    let height = bounds["Height"] ?? 0
    // CGWindowList считает Y вниз от верха главного дисплея, Cocoa вверх от его низа
    return CGRect(x: x, y: main.frame.maxY - (y + height), width: width, height: height)
}

/// следит за рамкой окна опросом и дёргает колбэк только когда она изменилась
final class WindowTracker {
    private let readFrame: () -> CGRect?
    private let onChange: (CGRect?) -> Void
    private var timer: Timer?
    private var lastFrame: CGRect?
    private var didPoll = false

    // оверлей остаётся поверх области, даже если целевое окно перекрыли другим.
    // разбор z-order добавится, если это начнёт мешать
    init(
        windowID: CGWindowID,
        lookup: @escaping (CGWindowID) -> CGRect? = windowFrame,
        onChange: @escaping (CGRect?) -> Void
    ) {
        self.readFrame = { lookup(windowID) }
        self.onChange = onChange

        // оверлей на время сна экрана снимают, а трекер про сон не знал и продолжал
        // будить процессор шестьдесят раз в секунду ради рамки, которую никто не видит
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self,
            selector: #selector(pause),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(resume),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
    }

    deinit {
        timer?.invalidate()
    }

    @objc private func pause() {
        timer?.invalidate()
        timer = nil
    }

    @objc func resume() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        // рамку двигают руками, и восемь миллисекунд опоздания незаметны, зато
        // система получает право слить наши тики с чужими вместо шестидесяти
        // отдельных пробуждений процессора в секунду
        timer.tolerance = 1.0 / 120.0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    private func poll() {
        let frame = readFrame()
        guard !didPoll || frame != lastFrame else { return }
        didPoll = true
        lastFrame = frame
        onChange(frame)
    }
}
