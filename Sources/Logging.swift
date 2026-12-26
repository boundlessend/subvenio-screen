import os

/// unified logging вместо NSLog: категории видно в Console.app по подсистеме,
/// уровни отделяют штатное от аварийного
enum Log {
    private static let subsystem = "dev.boundlessend.SubvenioScreen"

    static let plugins = Logger(subsystem: subsystem, category: "plugins")
    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let gamma = Logger(subsystem: subsystem, category: "gamma")
    static let effects = Logger(subsystem: subsystem, category: "effects")
    static let overlay = Logger(subsystem: subsystem, category: "overlay")
    static let updates = Logger(subsystem: subsystem, category: "updates")
}

/// временные метки для Instruments, без имён пресетов и координат окон
enum RenderMetrics {
    static let log = OSLog(subsystem: "dev.boundlessend.SubvenioScreen", category: .pointsOfInterest)

    static func event(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
    }
}
