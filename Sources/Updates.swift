import Foundation

/// как часто приложение само спрашивает GitHub о новой версии
enum UpdateInterval: String, CaseIterable, Identifiable {
    case never
    case daily
    case weekly
    case monthly

    var id: String { rawValue }

    /// nil означает, что сама по себе проверка не запускается
    var period: TimeInterval? {
        switch self {
        case .never: return nil
        case .daily: return 24 * 3600
        case .weekly: return 7 * 24 * 3600
        case .monthly: return 30 * 24 * 3600
        }
    }

    var title: String {
        switch self {
        case .never: return String(localized: "Never")
        case .daily: return String(localized: "Every day")
        case .weekly: return String(localized: "Every week")
        case .monthly: return String(localized: "Every month")
        }
    }
}

struct AppRelease: Equatable, Sendable {
    let version: String
    let url: URL
}

/// неудача ручной проверки в том виде, в каком её показывают человеку
struct UpdateFailure {
    let message: String
    let isMissingRelease: Bool
}

enum UpdateError: LocalizedError {
    case httpStatus(Int)
    case malformedPayload

    /// релизов в репозитории ещё нет, либо он закрыт: и то и другое GitHub отдаёт как 404.
    /// это состояние, а не поломка, и краснеть в интерфейсе ему незачем
    var isMissingRelease: Bool {
        guard case let .httpStatus(code) = self else { return false }
        return code == 404
    }

    var errorDescription: String? {
        switch self {
        case let .httpStatus(code) where code == 404:
            // отвечать нечему, и это не поломка, а состояние: текст не должен
            // звучать как жалоба на GitHub
            return String(localized: "Nothing to check against yet: this app has no public releases.")
        case let .httpStatus(code) where code == 403 || code == 429:
            // лимит GitHub считается по адресу, а не по приложению: из-под общего
            // выхода в интернет его исчерпывает кто-то другой, и «status 403»
            // читается как поломка, хотя ждать надо меньше часа
            return String(localized: "GitHub is rate limiting this network right now. The check works again within the hour.")
        case let .httpStatus(code):
            return String(format: String(localized: "GitHub answered with status %lld"), code)
        case .malformedPayload:
            return String(localized: "GitHub answered with something that is not a release")
        }
    }
}

private let latestReleaseURL = URL(
    string: "https://api.github.com/repos/boundlessend/subvenio-screen/releases/latest"
)!

func currentAppVersion() -> String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
}

/// числа версии по порядку. ведущая "v" тега и хвосты вроде "-beta" отбрасываются
func versionNumbers(_ version: String) -> [Int] {
    version
        .drop(while: { !$0.isNumber })
        .split(separator: ".")
        .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
}

/// сравнение по компонентам, а не строкой: иначе "1.10.0" оказалось бы старше "1.9.0"
func isVersion(_ candidate: String, newerThan current: String) -> Bool {
    let left = versionNumbers(candidate)
    let right = versionNumbers(current)
    for index in 0..<max(left.count, right.count) {
        let a = index < left.count ? left[index] : 0
        let b = index < right.count ? right[index] : 0
        if a != b { return a > b }
    }
    return false
}

private struct ReleasePayload: Decodable {
    let tagName: String
    let htmlURL: String

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
    }
}

/// ответ GitHub на вопрос о последнем релизе
enum ReleaseCheck: Sendable {
    case release(AppRelease, etag: String?)
    /// с прошлой проверки ничего не изменилось: ответ 304 по If-None-Match
    case unchanged
}

/// последний релиз репозитория. репозиторий без релизов отдаёт 404, и проверка
/// честно сообщает, что сверяться не с чем, вместо того чтобы ругаться на сеть
func fetchLatestRelease(etag: String?) async throws -> ReleaseCheck {
    var request = URLRequest(url: latestReleaseURL)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    // GitHub требует User-Agent и отвечает 403 запросу без него. заодно это
    // единственная строка, по которой в его логах видно, кто спрашивает
    request.setValue(
        "SubvenioScreen/\(currentAppVersion())",
        forHTTPHeaderField: "User-Agent"
    )
    // условный запрос: ответ 304 не расходует лимит в 60 запросов в час на адрес
    if let etag {
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
    }
    request.timeoutInterval = 15

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
        throw UpdateError.malformedPayload
    }
    if http.statusCode == 304 {
        return .unchanged
    }
    guard http.statusCode == 200 else {
        throw UpdateError.httpStatus(http.statusCode)
    }
    let payload: ReleasePayload
    do {
        payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
    } catch {
        // текст для человека остаётся общим, а разбираться в чужом JSON придётся
        // по логу: без него не видно ни поля, ни типа, на которых всё встало
        Log.updates.error("release payload did not decode: \(error.localizedDescription, privacy: .private)")
        throw UpdateError.malformedPayload
    }
    // схема ссылки проверяется отдельно: адрес приходит с чужой стороны,
    // а открывает его NSWorkspace, которому всё равно, что за схема
    guard let url = URL(string: payload.htmlURL), url.scheme == "https" else {
        Log.updates.error("release url is not https: \(payload.htmlURL, privacy: .private)")
        throw UpdateError.malformedPayload
    }
    // тег в интерфейсе показывать незачем: "v1.2.0" читается как опечатка рядом с "1.1.0"
    let version = payload.tagName.drop(while: { !$0.isNumber })
    return .release(
        AppRelease(version: String(version), url: url),
        etag: http.value(forHTTPHeaderField: "ETag")
    )
}

/// проверка обновлений через страницу релизов GitHub: ни загрузки, ни установки,
/// приложение только сообщает о версии и открывает страницу в браузере
@MainActor
final class UpdateController: ObservableObject {
    private static let intervalKey = "updates.interval"
    private static let lastCheckKey = "updates.lastCheck"
    private static let lastAttemptKey = "updates.lastAttempt"
    private static let etagKey = "updates.etag"
    private static let latestVersionKey = "updates.latestVersion"
    private static let latestURLKey = "updates.latestURL"

    @Published private(set) var available: AppRelease?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var isChecking = false
    /// последняя неудача, показывается только там, где проверку просили руками
    @Published private(set) var lastFailure: UpdateFailure?

    @Published var interval: UpdateInterval {
        didSet {
            guard interval != oldValue else { return }
            UserDefaults.standard.set(interval.rawValue, forKey: Self.intervalKey)
        }
    }

    init() {
        let defaults = UserDefaults.standard
        let stored = defaults.string(forKey: Self.intervalKey)
        interval = stored.flatMap(UpdateInterval.init(rawValue:)) ?? .weekly
        let storedCheck = defaults.double(forKey: Self.lastCheckKey)
        lastCheck = storedCheck > 0 ? Date(timeIntervalSince1970: storedCheck) : nil
        // последний известный релиз переживает перезапуск: иначе после условного
        // запроса, на который GitHub ответил 304, приложение не знало бы о версии,
        // про которую узнало неделю назад
        available = Self.storedRelease(defaults).flatMap {
            isVersion($0.version, newerThan: currentAppVersion()) ? $0 : nil
        }
    }

    private static func storedRelease(_ defaults: UserDefaults) -> AppRelease? {
        guard let version = defaults.string(forKey: latestVersionKey),
              let text = defaults.string(forKey: latestURLKey),
              let url = URL(string: text) else { return nil }
        return AppRelease(version: version, url: url)
    }

    /// плановая проверка: молчит в интерфейсе и пишет неудачи только в лог,
    /// потому что о сетевой ошибке фонового опроса пользователя будить незачем
    func checkIfDue() async {
        guard let period = interval.period else { return }
        let now = Date()
        if let lastCheck, now.timeIntervalSince(lastCheck) < period { return }
        // отсчёт идёт и от попытки тоже: без этого недоступный GitHub, репозиторий
        // без релизов или отсутствие сети гнали бы запрос на каждом часовом тике
        let attempted = UserDefaults.standard.double(forKey: Self.lastAttemptKey)
        if attempted > 0, now.timeIntervalSince1970 - attempted < period { return }
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastAttemptKey)

        do {
            try await check()
        } catch {
            Log.updates.error("scheduled check failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// ручная проверка: ошибку видно, потому что её попросили
    func checkNow() async {
        do {
            try await check()
        } catch {
            lastFailure = UpdateFailure(
                message: error.localizedDescription,
                isMissingRelease: (error as? UpdateError)?.isMissingRelease ?? false
            )
        }
    }

    private func check() async throws {
        guard !isChecking else { return }
        isChecking = true
        lastFailure = nil
        defer { isChecking = false }

        let defaults = UserDefaults.standard
        let current = currentAppVersion()
        let answer = try await fetchLatestRelease(etag: defaults.string(forKey: Self.etagKey))

        switch answer {
        case .unchanged:
            Log.updates.info("checked: unchanged since the last call")
        case let .release(release, etag):
            defaults.set(etag, forKey: Self.etagKey)
            defaults.set(release.version, forKey: Self.latestVersionKey)
            defaults.set(release.url.absoluteString, forKey: Self.latestURLKey)
            available = isVersion(release.version, newerThan: current) ? release : nil
            Log.updates.info(
                "checked: latest \(release.version, privacy: .public), running \(current, privacy: .public)"
            )
        }

        lastCheck = Date()
        defaults.set(lastCheck?.timeIntervalSince1970, forKey: Self.lastCheckKey)
    }
}
