import XCTest

final class PresetSafetyTests: XCTestCase {
    private let manager = FileManager.default
    private let suite = "PresetSafetyTests-\(UUID().uuidString)"
    private var defaults: UserDefaults!
    private var root: URL!
    private var installed: URL { root.appendingPathComponent("User") }
    private var bundled: URL { root.appendingPathComponent("Bundle/Shaders") }
    private var folder: URL { installed.appendingPathComponent("Sample") }
    private var manifest: URL { folder.appendingPathComponent("manifest.json") }

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = manager.temporaryDirectory.appendingPathComponent(suite)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"{"name":"Sample","level":2}"#.write(to: manifest, atomically: true, encoding: .utf8)
        try shader("user", in: installed)
        try manager.createDirectory(at: bundled, withIntermediateDirectories: true)
        try manager.copyItem(at: folder, to: bundled.appendingPathComponent("Sample"))
        try shader("bundled", in: bundled)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try manager.removeItem(at: root)
    }

    private func shader(_ text: String, in directory: URL) throws {
        try text.write(to: directory.appendingPathComponent("Sample/shader.metal"), atomically: true, encoding: .utf8)
    }

    private func install() throws {
        let bundle = try XCTUnwrap(Bundle(url: root.appendingPathComponent("Bundle")))
        try installBundledPlugins(into: installed, from: bundle, defaults: defaults)
    }

    func testUnknownCopySurvivesTwoStartsAndLegacyFingerprint() throws {
        let before = try XCTUnwrap(pluginDigest(folder))
        try install()
        try install()
        XCTAssertEqual(pluginDigest(folder), before)
        defaults.set(before, forKey: "bundled.Sample.digest")
        try install()
        XCTAssertEqual(pluginDigest(folder), before)
    }

    func testVerifiedCopyUpgradesWithoutRemovingSomeoneElsesStagingDirectory() throws {
        let marker = installed.appendingPathComponent(".Sample.incoming/file")
        try manager.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "keep".write(to: marker, atomically: true, encoding: .utf8)
        try shader("bundled", in: installed)
        try install()
        try shader("new", in: bundled)
        try install()
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("shader.metal"), encoding: .utf8), "new")
    }

    func testMissingCatalogIsNotAnEmptyCatalog() throws {
        let missing = root.appendingPathComponent("Missing")
        let result = loadPlugins(from: missing)
        XCTAssertFalse(result.isComplete)
        guard case .folderUnreadable? = result.errors.first else { return XCTFail("missing read error") }
        try manager.createDirectory(at: missing, withIntermediateDirectories: false)
        XCTAssertTrue(loadPlugins(from: missing).isComplete)
    }

    func testDropReportsActualValidationFailureWithoutInstalling() throws {
        let target = root.appendingPathComponent("Dropped")
        try manager.removeItem(at: folder.appendingPathComponent("shader.metal"))
        XCTAssertThrowsError(try installDroppedPlugin(folder, into: target)) { error in
            guard case PluginError.sourceMissing = error else { return XCTFail("expected missing shader") }
        }
        try "{".write(to: manifest, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try installDroppedPlugin(folder, into: target)) { error in
            guard case PluginError.manifestUnreadable = error else { return XCTFail("expected manifest error") }
        }
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    func testGammaDoesNotAcceptSliders() throws {
        try """
        {"name":"Gamma","level":1,"gamma":{"tint":[1,1,1],"gamma":1,"invert":false,"blackPoint":0,"whitePoint":1},
        "parameters":[{"name":"amount","min":1,"max":0,"default":0.5}]}
        """.write(to: manifest, atomically: true, encoding: .utf8)
        guard case .failure(.gammaParameters) = loadPlugin(from: folder) else {
            return XCTFail("gamma accepted parameters")
        }
    }

    private func sliders(_ first: String, _ second: String, max: Double = 1) throws {
        try """
        {"name":"Sample","level":2,"parameters":[{"name":"\(first)","min":0,"max":\(max),"default":0},
        {"name":"\(second)","min":0,"max":1,"default":0}]}
        """.write(to: manifest, atomically: true, encoding: .utf8)
    }

    func testDuplicateSliderIsRejected() throws {
        try sliders("gain", "gain")
        guard case .failure(.duplicateParameter) = loadPlugin(from: folder) else {
            return XCTFail("duplicate parameter accepted")
        }
    }

    @MainActor
    func testNamedValuesFollowReorderAndRangeBeforeAndAfterFlush() throws {
        try sliders("first", "second")
        let plugin = try loadPlugin(from: folder).get()
        let settings = PluginSettings(defaults: defaults, bundled: bundled)
        XCTAssertEqual(settings.setParameter(0.75, at: 1, for: plugin), [0, 0.75])
        try sliders("second", "first", max: 0.5)
        let changed = try loadPlugin(from: folder).get()
        XCTAssertEqual(settings.parameters(for: changed), [0.5, 0])
        settings.flush()
        XCTAssertEqual(settings.parameters(for: changed), [0.5, 0])
        try sliders("third", "first")
        let renamed = try loadPlugin(from: folder).get()
        XCTAssertEqual(settings.parameters(for: renamed), [0, 0])
    }

    @MainActor
    func testMigratePositionalValuesOnlyWhenOriginalOrderIsKnown() throws {
        try sliders("first", "second")
        let plugin = try loadPlugin(from: folder).get()
        defaults.set([0.25, 0.75], forKey: "params.Sample")
        let settings = PluginSettings(defaults: defaults, bundled: bundled)
        XCTAssertEqual(settings.parameters(for: plugin), [0, 0])
        XCTAssertNotNil(defaults.array(forKey: "params.Sample"))
        try Data(contentsOf: manifest).write(to: bundled.appendingPathComponent("Sample/manifest.json"))
        XCTAssertEqual(settings.parameters(for: plugin), [0.25, 0.75])
        try sliders("second", "first")
        let reordered = try loadPlugin(from: folder).get()
        XCTAssertEqual(settings.parameters(for: reordered), [0.75, 0.25])
        settings.resetParameters(for: reordered)
        XCTAssertEqual(settings.parameters(for: reordered), [0, 0])
    }
}
