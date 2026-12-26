import CryptoKit
import Foundation

/// отпечаток содержимого пресета: имена файлов и их байты по порядку.
/// по нему видно, трогал ли пользователь то, что мы положили
func pluginDigest(_ directory: URL) -> String? {
    guard let files = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil,
        options: []
    ) else { return nil }

    var hasher = SHA256()
    for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let data = try? Data(contentsOf: file) else { return nil }
        hasher.update(data: Data(file.lastPathComponent.utf8))
        hasher.update(data: data)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// отпечаток переживает удаление пресета намеренно: по нему отличают папку, которую
/// человек выбросил, от той, которая ещё ни разу не ставилась, и без него удалённый
/// встроенный пресет возвращался бы на каждом запуске
private func installedDigestKey(_ identifier: String) -> String {
    "bundled.\(identifier).digest"
}

// в 2.1.0 под ключом digest мог быть отпечаток пользовательской копии
private let previousBundledDigests = [
    "OneBitDither": "5fc4ec54fb185f4402e0c2dc927db6d369fc6258e7504106ccfd87440aaf9d5f",
    "Halation": "ed72617e2d0493a05e2d178ceba620dd46f4d02bed324ed85f5a8eb25c4ef5dd"
]

private func bundledDigest(_ folder: URL) throws -> String {
    guard let digest = pluginDigest(folder) else { throw CocoaError(.fileReadUnknown) }
    return digest
}

/// подменяет папку пресета целиком: копия готовится рядом и встаёт на место одним
/// движением. удаление перед копированием оставляло человека вовсе без пресета,
/// если копирование обрывалось на середине
private func replacePlugin(at destination: URL, with source: URL) throws {
    let manager = FileManager.default
    guard manager.fileExists(atPath: destination.path) else {
        try manager.copyItem(at: source, to: destination)
        return
    }
    let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).incoming")
    try manager.createDirectory(at: temp, withIntermediateDirectories: false)
    defer {
        do {
            try manager.removeItem(at: temp)
        } catch {
            Log.plugins.error("could not clean up preset staging directory: \(error.localizedDescription, privacy: .private)")
        }
    }
    let staging = temp.appendingPathComponent(destination.lastPathComponent)
    try manager.copyItem(at: source, to: staging)
    _ = try manager.replaceItemAt(destination, withItemAt: staging)
}

/// копирует недостающие встроенные пресеты и обновляет те, которых пользователь не касался.
/// без обновления исправленный шейдер новой версии не доезжал бы до тех, у кого папка уже
/// есть; правки узнаются по отпечатку, записанному в момент установки, и остаются на месте
func installBundledPlugins(
    into directory: URL,
    from bundle: Bundle = .main,
    defaults: UserDefaults = .standard
) throws {
    guard let bundled = bundle.url(forResource: "Shaders", withExtension: nil) else {
        throw CocoaError(.fileNoSuchFile)
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let entries = try FileManager.default.contentsOfDirectory(
        at: bundled,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
    )
    for entry in entries {
        let identifier = entry.lastPathComponent
        let destination = directory.appendingPathComponent(identifier)
        let key = installedDigestKey(identifier)

        let installed = defaults.string(forKey: key)
        let digest = try bundledDigest(entry)
        let verified = "bundled:" + digest

        if FileManager.default.fileExists(atPath: destination.path) {
            guard let onDisk = pluginDigest(destination) else { continue }
            if onDisk == digest {
                if installed != verified { defaults.set(verified, forKey: key) }
                continue
            }
            // чужой отпечаток, даже сохранённый прежней версией, не даёт права на замену
            guard installed == "bundled:" + onDisk || onDisk == previousBundledDigests[identifier] else { continue }
        } else if installed != nil {
            continue
        }
        try replacePlugin(at: destination, with: entry)
        defaults.set(verified, forKey: key)
        Log.plugins.info("bundled preset installed: \(identifier, privacy: .private)")
    }
}

/// возвращает встроенные пресеты к виду, в котором они приехали с приложением.
/// вызывается только по явной просьбе: правки пользователя здесь теряются
func restoreBundledPlugins(
    into directory: URL,
    from bundle: Bundle = .main,
    defaults: UserDefaults = .standard
) throws {
    guard let bundled = bundle.url(forResource: "Shaders", withExtension: nil) else {
        throw CocoaError(.fileNoSuchFile)
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let entries = try FileManager.default.contentsOfDirectory(
        at: bundled,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
    )
    for entry in entries {
        let destination = directory.appendingPathComponent(entry.lastPathComponent)
        let digest = try bundledDigest(entry)
        try replacePlugin(at: destination, with: entry)
        defaults.set("bundled:" + digest, forKey: installedDigestKey(entry.lastPathComponent))
    }
}
