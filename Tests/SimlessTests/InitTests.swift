// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// What `simless init` does about SimlessKit: nothing in a new app, keep and
/// update the kit an app has, and `--remove-kit` takes it out with its hook,
/// all of it or nothing.
final class InitTests: XCTestCase {
    var root: String!
    var config: Config!

    let app = """
        import SwiftUI

        @main
        struct DemoApp: App {
            init() {
                #if DEBUG && os(iOS)
                SimlessHost.startIfRequested()
                #endif
                Config.fetch()
            }

            var body: some Scene { WindowGroup { Text("hi") } }
        }
        """

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "simless-init-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: "\(root!)/App/Simless", withIntermediateDirectories: true)
        config = Config(project: "App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "", kitDir: "App/Simless", sourceDirs: ["App"])
        try FileManager.default.copyItem(atPath: "\(Paths.toolRoot)/Templates/SimlessKit.swift", toPath: "\(root!)/\(config.kitFile)")
        try app.write(toFile: "\(root!)/App/DemoApp.swift", atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
    }

    func read(_ rel: String) -> String? { try? String(contentsOfFile: "\(root!)/\(rel)", encoding: .utf8) }

    func testANewAppGetsOnlyTheConfigAndAnAppWithTheKitKeepsIt() throws {
        XCTAssertEqual(try initKitAction(kitInApp: false, kit: false, removeKit: false), .configOnly)
        XCTAssertEqual(try initKitAction(kitInApp: true, kit: false, removeKit: false), .write)
        XCTAssertEqual(try initKitAction(kitInApp: false, kit: true, removeKit: false), .write)
        XCTAssertEqual(try initKitAction(kitInApp: true, kit: false, removeKit: true), .remove)
        XCTAssertThrowsError(try initKitAction(kitInApp: true, kit: true, removeKit: true))
    }

    func testRemoveKitTakesOutTheKitAndTheHook() throws {
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(blocked, [])
        XCTAssertEqual(removed.count, 2, "\(removed)")  // no fixtures file here
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(root!)/\(config.kitFile)"))
        XCTAssertEqual(read("App/DemoApp.swift"), app.replacingOccurrences(of: """
                    #if DEBUG && os(iOS)
                    SimlessHost.startIfRequested()
                    #endif

            """, with: ""))
    }

    /// Another use of SimlessHost would stop compiling without the kit: nothing changes.
    func testRemoveKitRefusesWhenSimlessHostIsUsedElsewhere() throws {
        try "let skip = SimlessHost.isActive\n".write(toFile: "\(root!)/App/Analytics.swift", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(removed, [])
        XCTAssertEqual(blocked.count, 1)
        XCTAssertTrue(blocked[0].hasPrefix("App/Analytics.swift:1: use ProcessInfo"), blocked[0])
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(root!)/\(config.kitFile)"))
        XCTAssertEqual(read("App/DemoApp.swift"), app)
    }

    func testRemoveKitLeavesAKitSimlessDidNotWrite() throws {
        try "enum SimlessHost {}\n".write(toFile: "\(root!)/\(config.kitFile)", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(removed, [])
        XCTAssertTrue(blocked.contains { $0.contains("simless did not write it") }, "\(blocked)")
    }

    func testRemoveKitWithNothingToRemoveChangesNothing() throws {
        try FileManager.default.removeItem(atPath: "\(root!)/\(config.kitFile)")
        try "@main struct A: App { var body: some Scene { WindowGroup {} } }\n".write(toFile: "\(root!)/App/DemoApp.swift", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(removed, [])
        XCTAssertEqual(blocked, [])
    }

    /// The init() that an older init added for the hook goes with it.
    func testTheInitAddedForTheHookGoesToo() {
        let added = "@main\nstruct A: App {\n    init() {\n        #if DEBUG && os(iOS)\n        SimlessHost.startIfRequested()\n        #endif\n    }\n    var body: some Scene { WindowGroup {} }\n}\n"
        XCTAssertEqual(removeHook(from: added), "@main\nstruct A: App {    var body: some Scene { WindowGroup {} }\n}\n")
    }

    func testTheFixturesFileGoesUnderSimless() throws {
        let template = try String(contentsOfFile: "\(Paths.toolRoot)/Templates/SimlessFixtures.swift", encoding: .utf8)
        let guarded = try XCTUnwrap(try guardFixtures(template))
        XCTAssertEqual(guarded, template.replacingOccurrences(of: "#if DEBUG && os(iOS)", with: "#if SIMLESS"))
        XCTAssertNil(try guardFixtures(guarded))
        // A file in another form gets a guard of its own around the code.
        let plain = "// Mine.\nimport SwiftUI\n\nfunc simlessFixtures(_ r: SimlessRegistry) {}\n"
        XCTAssertEqual(try guardFixtures(plain), "// Mine.\n#if SIMLESS\nimport SwiftUI\n\nfunc simlessFixtures(_ r: SimlessRegistry) {}\n#endif\n")
        XCTAssertNil(try guardFixtures("// nothing yet\n"))
    }

    /// A kit the project lists by reference (no synchronized folder) stays:
    /// deleting it would leave the project pointing at a missing file.
    func testRemoveKitLeavesAKitTheTargetListsByReference() throws {
        let (removed, blocked) = try removeKit(root: root, config: config, listedInTarget: true)
        XCTAssertEqual(removed, [])
        XCTAssertTrue(blocked.first?.contains("Remove it from the target in Xcode") == true, "\(blocked)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(root!)/\(config.kitFile)"))
        XCTAssertEqual(read("App/DemoApp.swift"), app)
    }

    /// Once the kit is out of the target (and the folder), the hook goes on the next run.
    func testRemoveKitTakesOutTheHookAfterTheKitIsGone() throws {
        try FileManager.default.removeItem(atPath: "\(root!)/\(config.kitFile)")
        let (removed, blocked) = try removeKit(root: root, config: config, listedInTarget: true)
        XCTAssertEqual(blocked, [])
        XCTAssertEqual(removed, ["removed the App hook from App/DemoApp.swift"])
    }

    /// Code that registers fixtures outside the fixtures file would stop compiling.
    func testRemoveKitRefusesWhenTheRegistryIsUsedOutsideTheFixturesFile() throws {
        try "#if DEBUG\nfunc more(_ r: SimlessRegistry) {}\n#endif\n".write(toFile: "\(root!)/App/More.swift", atomically: true, encoding: .utf8)
        try "#if DEBUG && os(iOS)\nfunc simlessFixtures(_ r: SimlessRegistry) {}\n#endif\n".write(toFile: "\(root!)/\(config.fixturesFile)", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(removed, [])
        XCTAssertEqual(blocked.count, 1, "\(blocked)")
        XCTAssertTrue(blocked[0].hasPrefix("App/More.swift:2: move it into"), blocked[0])
    }

    /// A fixtures file with an #else keeps its guard: the app may use that branch.
    func testAFixturesFileWithAnElseIsLeftToTheUser() throws {
        let text = "#if DEBUG && os(iOS)\nfunc simlessFixtures(_ r: SimlessRegistry) {}\n#else\nlet mock = 1\n#endif\n"
        XCTAssertThrowsError(try guardFixtures(text))
        try text.write(toFile: "\(root!)/\(config.fixturesFile)", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(removed, [])
        XCTAssertTrue(blocked.first?.contains("#else") == true, "\(blocked)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(root!)/\(config.kitFile)"))
    }

    func testRemoveKitGuardsTheFixturesFile() throws {
        let template = try String(contentsOfFile: "\(Paths.toolRoot)/Templates/SimlessFixtures.swift", encoding: .utf8)
        try template.write(toFile: "\(root!)/\(config.fixturesFile)", atomically: true, encoding: .utf8)
        let (removed, blocked) = try removeKit(root: root, config: config)
        XCTAssertEqual(blocked, [])
        XCTAssertTrue(removed.last?.contains("no longer visible to the app's own builds") == true, "\(removed)")
        XCTAssertTrue(read(config.fixturesFile)?.contains("#if SIMLESS\n") == true)
    }

    /// A write that fails leaves the kit, so the app still builds.
    func testAFailedEditLeavesTheKit() throws {
        let file = "\(root!)/App/DemoApp.swift"
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file) }
        XCTAssertThrowsError(try removeKit(root: root, config: config))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(root!)/\(config.kitFile)"))
    }
}
