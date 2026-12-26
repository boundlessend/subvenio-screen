import CoreGraphics

struct StreamOptions: Equatable {
    let profile: DisplayProfile
    let showsCursor: Bool
    let quality: CaptureQuality
    let lowPower: Bool

    // один кадр читает GPU, следующий может ждать. на высокой частоте оставляем запас
    var queueDepth: Int { framesPerSecond > 60 ? 5 : 4 }

    var framesPerSecond: Int {
        let cap = quality.frameRateCap > 0 ? quality.frameRateCap : profile.framesPerSecond
        let rate = min(cap, profile.framesPerSecond)
        return lowPower ? min(rate, 30) : rate
    }
}

@MainActor
protocol CaptureDriver: AnyObject {
    func start(_ options: StreamOptions) async throws
    func update(_ options: StreamOptions, refreshFilter: Bool) async throws
    func stop()
}

/// окно и дисплей постоянны в пределах сессии. после сна меняется только поток
@MainActor
final class CaptureSession {
    typealias Failure = @MainActor @Sendable (Error) -> Void
    private let makeDriver: (@escaping Failure) throws -> CaptureDriver
    private let onReady: () -> Void
    private let onStop: Failure
    private var driver: CaptureDriver?
    private var operation: Task<Void, Never>?
    private var generation = 0
    private var applied: StreamOptions?
    private(set) var options: StreamOptions
    private var paused = true

    init(
        options: StreamOptions,
        makeDriver: @escaping (@escaping Failure) throws -> CaptureDriver,
        onReady: @escaping () -> Void,
        onStop: @escaping Failure
    ) {
        self.options = options
        self.makeDriver = makeDriver
        self.onReady = onReady
        self.onStop = onStop
    }

    func resume() {
        paused = false
        schedule()
    }

    func pause() {
        paused = true
        generation += 1
        operation?.cancel()
        operation = nil
        driver?.stop()
        driver = nil
        applied = nil
    }

    func configure(_ desired: StreamOptions) {
        options = desired
        schedule()
    }

    // изменения во время await объединяются, одновременно отправляем только одну конфигурацию
    private func schedule() {
        guard !paused, operation == nil, applied != options else { return }
        let ticket = generation
        operation = Task { [weak self] in
            guard let self, ticket == self.generation else { return }
            defer { if ticket == self.generation { self.operation = nil } }
            do {
                while self.options != self.applied {
                    let desired = self.options
                    if let driver = self.driver, let previous = self.applied {
                        try await driver.update(desired, refreshFilter: previous.profile != desired.profile)
                    } else {
                        let driver = try self.makeDriver { [weak self] error in
                            self?.fail(error, ticket: ticket)
                        }
                        self.driver = driver
                        try await driver.start(desired)
                    }
                    guard ticket == self.generation else { return }
                    let started = self.applied == nil
                    self.applied = desired
                    if started { self.onReady() }
                    guard ticket == self.generation else { return }
                }
            } catch {
                self.fail(error, ticket: ticket)
            }
        }
    }

    private func fail(_ error: Error, ticket: Int) {
        guard ticket == generation else { return }
        pause()
        onStop(error)
    }
}

/// один кадр у GPU и максимум один ожидающий. последний принятый кадр не теряется в простое
struct LatestFrameQueue<Frame> {
    private var busy = false
    private var next: Frame?

    mutating func submit(_ frame: Frame) -> (start: Bool, replaced: Frame?) {
        if busy {
            let replaced = next
            next = frame
            return (false, replaced)
        }
        busy = true
        return (true, nil)
    }

    mutating func finish() -> Frame? {
        defer { next = nil }
        busy = next != nil
        return next
    }
}
