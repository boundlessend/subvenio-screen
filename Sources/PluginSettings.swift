import Foundation

/// настройки конкретных пресетов: значения ползунков и курсор уровня 3.
/// значения живут в памяти и уезжают на диск пачкой, потому что перетаскивание
/// ползунка иначе пишет UserDefaults шестьдесят раз в секунду
@MainActor
final class PluginSettings {
    private let defaults: UserDefaults
    private let bundled: URL?
    private var pending: [String: [String: Double]] = [:]
    private var flushTimer: Timer?

    init(defaults: UserDefaults = .standard, bundled: URL? = Bundle.main.url(forResource: "Shaders", withExtension: nil)) {
        self.defaults = defaults
        self.bundled = bundled
    }

    /// у старых массивов нет имён, поэтому переносим их только при известном порядке
    private func storedValues(for plugin: ShaderPlugin) -> [String: Double] {
        let key = parametersKey(plugin.identifier)
        if let values = defaults.dictionary(forKey: key) as? [String: Double] { return values }
        guard let old = defaults.array(forKey: key) as? [Double],
              let folder = bundled?.appendingPathComponent(plugin.identifier),
              case let .success(original) = loadPlugin(from: folder),
              let names = original.manifest.parameters?.map(\.name),
              names.count == old.count, names == plugin.manifest.parameters?.map(\.name) else { return [:] }
        let values = Dictionary(uniqueKeysWithValues: zip(names, old))
        defaults.set(values, forKey: key)
        return values
    }

    func parameters(for plugin: ShaderPlugin) -> [Float] {
        guard let parameters = plugin.manifest.parameters, !parameters.isEmpty else { return [] }
        let values = pending[plugin.identifier] ?? storedValues(for: plugin)
        return parameters.map { parameter in
            guard let value = values[parameter.name], value.isFinite else { return parameter.default }
            return min(max(Float(value), parameter.min), parameter.max)
        }
    }

    func setParameter(_ value: Float, at index: Int, for plugin: ShaderPlugin) -> [Float]? {
        guard value.isFinite, let parameters = plugin.manifest.parameters, parameters.indices.contains(index) else { return nil }
        var values = self.parameters(for: plugin)
        values[index] = min(max(value, parameters[index].min), parameters[index].max)
        pending[plugin.identifier] = Dictionary(uniqueKeysWithValues: zip(parameters.map(\.name), values.map(Double.init)))
        scheduleFlush()
        return values
    }

    func resetParameters(for plugin: ShaderPlugin) {
        pending[plugin.identifier] = nil
        defaults.removeObject(forKey: parametersKey(plugin.identifier))
    }

    /// курсор внутри кадра на уровне 3 отстаёт на всю задержку пайплайна,
    /// поэтому по умолчанию его рисует система поверх эффекта
    func showsCursor(for plugin: ShaderPlugin) -> Bool {
        defaults.bool(forKey: cursorKey(plugin.identifier))
    }

    func setShowsCursor(_ value: Bool, for plugin: ShaderPlugin) {
        defaults.set(value, forKey: cursorKey(plugin.identifier))
    }

    func flush() {
        flushTimer?.invalidate()
        flushTimer = nil
        for (identifier, values) in pending {
            defaults.set(values, forKey: parametersKey(identifier))
        }
        pending.removeAll()
    }

    /// пресет удалили с диска: его настройки больше некому читать.
    /// домен берётся свой, а не dictionaryRepresentation: тот отдаёт ещё и системные
    /// ключи вместе с чужими доменами, а искать среди них нечего
    func forget(outside live: Set<String>) {
        // сперва отложенная пачка: без этого ближайший флаш возвращал бы в UserDefaults
        // ключи пресета, папку которого только что удалили
        pending = pending.filter { live.contains($0.key) }

        let domain = Bundle.main.bundleIdentifier.flatMap {
            defaults.persistentDomain(forName: $0)
        } ?? [:]
        for key in domain.keys {
            guard let identifier = key.split(separator: ".", maxSplits: 1).last.map(String.init),
                  key.hasPrefix("params.") || key.hasPrefix("cursor."),
                  !live.contains(identifier) else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    private func scheduleFlush() {
        guard flushTimer == nil else { return }
        // таймер главного runloop зовёт замыкание на главном потоке, но типом это не выражено
        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flush()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        flushTimer = timer
    }

    private func parametersKey(_ identifier: String) -> String { "params.\(identifier)" }

    private func cursorKey(_ identifier: String) -> String { "cursor.\(identifier)" }
}
