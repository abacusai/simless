// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// Which code serves renders: SimlessKit when the installed build carries it,
/// else SimlessRuntime. The launch and the dylibs simless compiles follow the
/// slot's record of that build, so one server listens and the dylibs fill its registry.
final class RenderServerTests: XCTestCase {
    var root: String!
    var ws: Workspace!

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "simless-render-server-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: "\(root!)/Src/Simless", withIntermediateDirectories: true)
        try """
            {"project": "App.xcodeproj", "scheme": "App", "appTarget": "App", "testTarget": "", "kitDir": "Src/Simless", "sourceDirs": ["Src"], "device": "iphone"}
            """.write(toFile: "\(root!)/.simless.json", atomically: true, encoding: .utf8)
        ws = try Workspace.load(at: root)
        // A previews dylib, as `up` builds it: a kitless host has its fixtures.
        try FileManager.default.createDirectory(atPath: Previews.dir(ws), withIntermediateDirectories: true)
        let dylib = "\(Previews.dir(ws))/SimlessPreviews.dylib"
        FileManager.default.createFile(atPath: dylib, contents: Data())
        try JSONEncoder().encode(Previews.Manifest(dylib: dylib, entries: [])).write(to: URL(fileURLWithPath: Previews.manifestPath(ws)))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(atPath: ws.work)
    }

    func slot(builtWithKit: Bool?, kind: String? = nil) -> SlotRecord {
        var s = SlotRecord(bundleBase: "com.example.rendertest\(UUID().uuidString.prefix(8))", n: 1, worktree: root, port: 50000)
        s.kind = kind
        s.builtWithKit = builtWithKit
        return s
    }

    func writeKit() throws {
        try "// kit\n".write(toFile: "\(root!)/\(ws.config.kitFile)", atomically: true, encoding: .utf8)
    }

    func testTheModeIsTheKitFileInTheApp() throws {
        XCTAssertNil(ws.findKit())
        try writeKit()
        XCTAssertEqual(ws.findKit(), ws.config.kitFile)
    }

    func testOnlyHostsOfABuildWithoutTheKitGetTheRuntimesServer() {
        XCTAssertEqual(RuntimeHost.baseEnvironment(slot(builtWithKit: false))["SIMLESS_RENDER_SERVER"], "1")
        XCTAssertEqual(RuntimeHost.baseEnvironment(slot(builtWithKit: false, kind: "test"))["SIMLESS_RENDER_SERVER"], "1")
        XCTAssertNil(RuntimeHost.baseEnvironment(slot(builtWithKit: true))["SIMLESS_RENDER_SERVER"])
        // A record from before the mode was kept is from a build with the kit.
        XCTAssertNil(RuntimeHost.baseEnvironment(slot(builtWithKit: nil))["SIMLESS_RENDER_SERVER"])
    }

    /// The launch follows the installed build, not the file on disk: a kit
    /// added or deleted since then changes nothing until the next build.
    func testTheLaunchFollowsTheBuildNotTheSources() throws {
        XCTAssertNil(RuntimeHost.baseEnvironment(slot(builtWithKit: true))["SIMLESS_RENDER_SERVER"])
        try writeKit()
        XCTAssertEqual(RuntimeHost.baseEnvironment(slot(builtWithKit: false))["SIMLESS_RENDER_SERVER"], "1")
    }

    func testAddingDeletingOrEditingTheKitMakesReloadBuildTheApp() throws {
        let kitless = slot(builtWithKit: false)
        try FileManager.default.createDirectory(atPath: kitless.dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: kitless.dir) }
        try "/r/x".write(toFile: RuntimeHost.injectedRecord(kitless), atomically: true, encoding: .utf8)
        XCTAssertEqual(fullBuildReason(ws: ws, slot: slot(builtWithKit: true), files: []), "SimlessKit deleted")
        XCTAssertNil(fullBuildReason(ws: ws, slot: kitless, files: ["\(root!)/Src/A.swift"], currentRuntime: { "/r/x" }))
        try writeKit()
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/x" }), "SimlessKit added")
        XCTAssertNil(fullBuildReason(ws: ws, slot: slot(builtWithKit: true), files: ["\(root!)/Src/A.swift"]))
        XCTAssertEqual(fullBuildReason(ws: ws, slot: slot(builtWithKit: true), files: ["\(root!)/\(ws.config.kitFile)"]),
                       "SimlessKit changed")
    }

    /// Without the kit, the host's dylibs bind to the runtime it injects, so a
    /// reload across a runtime change builds the app again. With the kit it doesn't matter.
    func testWithoutTheKitAChangedRuntimeMakesReloadBuildTheApp() throws {
        let kitless = slot(builtWithKit: false)
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/x" }), "SimlessRuntime changed")
        try FileManager.default.createDirectory(atPath: kitless.dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: kitless.dir) }
        try "/r/x".write(toFile: RuntimeHost.injectedRecord(kitless), atomically: true, encoding: .utf8)
        XCTAssertNil(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/x" }))
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/y" }), "SimlessRuntime changed")
        try writeKit()
        XCTAssertNil(fullBuildReason(ws: ws, slot: slot(builtWithKit: true), files: [], currentRuntime: { "/r/y" }))
    }

    /// A relaunch of a render host without the kit keeps its runtime, so the
    /// dylibs it loads match it. Test hosts and kit builds take a newer one.
    func testALaunchWithoutTheKitKeepsTheRuntimeItWasInstalledWith() throws {
        let kitless = slot(builtWithKit: false)
        XCTAssertFalse(RuntimeHost.keepsInjectedRuntime(kitless), "no runtime in the slot yet")
        try FileManager.default.createDirectory(atPath: RuntimeHost.moduleDir(kitless), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: kitless.dir) }
        try "dylib".write(toFile: "\(kitless.dir)/SimlessRuntime.dylib", atomically: true, encoding: .utf8)
        XCTAssertFalse(RuntimeHost.keepsInjectedRuntime(kitless), "a runtime with no module is from an older simless")
        try "module".write(toFile: RuntimeHost.module(kitless), atomically: true, encoding: .utf8)
        XCTAssertTrue(RuntimeHost.keepsInjectedRuntime(kitless))
        var kit = kitless
        kit.builtWithKit = true
        XCTAssertFalse(RuntimeHost.keepsInjectedRuntime(kit))
        var test = kitless
        test.kind = "test"
        XCTAssertFalse(RuntimeHost.keepsInjectedRuntime(test))
    }

    func testPatchSourcesImportTheRuntimeOnlyWithoutTheKit() {
        XCTAssertEqual(Patch.sourceHeader(modules: ["App"], kitInBuild: true), "@testable import App\n")
        XCTAssertEqual(Patch.sourceHeader(modules: ["App"], kitInBuild: false), "import SimlessRuntime; @testable import App\n")
        // Compiler errors are mapped back by one line per module, in both modes.
        for kit in [true, false] {
            XCTAssertEqual(Patch.sourceHeader(modules: ["App", "Feature", "Models"], kitInBuild: kit).filter { $0 == "\n" }.count, 3)
        }
        XCTAssertFalse(Patch.entrySource(appModule: "App", kitInBuild: true, prelude: "", entry: "").contains("SimlessRuntime"))
        XCTAssertTrue(Patch.entrySource(appModule: "App", kitInBuild: false, prelude: "", entry: "").contains("import SimlessRuntime\n"))
    }

    func testADylibWithoutTheKitCompilesForTheRuntimesIOS() {
        XCTAssertEqual(Patch.target(deploymentTarget: "16.4", kitInBuild: true), "16.4")
        XCTAssertEqual(Patch.target(deploymentTarget: "16.4", kitInBuild: false), "17.0")
        XCTAssertEqual(Patch.target(deploymentTarget: "17.0", kitInBuild: false), "17.0")
        XCTAssertEqual(Patch.target(deploymentTarget: "18.2", kitInBuild: false), "18.2")
    }

    func setPreviews(_ on: Bool) throws {
        try """
            {"project": "App.xcodeproj", "scheme": "App", "appTarget": "App", "testTarget": "", "kitDir": "Src/Simless", "sourceDirs": ["Src"], "device": "iphone", "previews": \(on)}
            """.write(toFile: "\(root!)/.simless.json", atomically: true, encoding: .utf8)
        ws = try Workspace.load(at: root)
    }

    func writeFixtures() throws {
        try "// fixtures\n".write(toFile: "\(root!)/\(ws.config.fixturesFile)", atomically: true, encoding: .utf8)
    }

    /// No kit and no fixtures file: the fixtures are the #Preview blocks and the
    /// App. The dylib leaves out the fixtures file and the call to `simlessFixtures`.
    func testWithoutTheKitTheFixturesFileIsOptional() throws {
        XCTAssertNil(Patch.fixturesFile(ws: ws, kitInBuild: false))
        let entry = Patch.entrySource(appModule: "App", kitInBuild: false, callsFixtures: false, prelude: "", entry: "        simlessRegisterPreviews(r)")
        XCTAssertFalse(entry.contains("simlessFixtures"))
        XCTAssertTrue(entry.contains("simlessRegisterPreviews(r)"))
        try writeFixtures()
        XCTAssertEqual(Patch.fixturesFile(ws: ws, kitInBuild: false), "\(root!)/\(ws.config.fixturesFile)")
    }

    /// With the kit, every dylib compiles the fixtures file, as the kit calls it.
    func testWithTheKitTheFixturesFileIsAlwaysCompiled() {
        XCTAssertEqual(Patch.fixturesFile(ws: ws, kitInBuild: true), "\(root!)/\(ws.config.fixturesFile)")
        XCTAssertTrue(Patch.entrySource(appModule: "App", kitInBuild: true, prelude: "", entry: "").contains("        simlessFixtures(r)\n"))
    }

    func testUpRefusesAnAppWithNoKitNoFixturesFileAndNoPreviews() throws {
        try setPreviews(false)
        XCTAssertThrowsError(try ws.checkFixtureSources(kitInApp: ws.findKit() != nil)) { error in
            XCTAssertTrue("\(error)".contains("no fixtures"), "\(error)")
        }
        try setPreviews(true)
        XCTAssertNoThrow(try ws.checkFixtureSources(kitInApp: ws.findKit() != nil))
        try setPreviews(false)
        try writeFixtures()
        XCTAssertNoThrow(try ws.checkFixtureSources(kitInApp: ws.findKit() != nil))
        try FileManager.default.removeItem(atPath: "\(root!)/\(ws.config.fixturesFile)")
        try writeKit()
        XCTAssertNoThrow(try ws.checkFixtureSources(kitInApp: ws.findKit() != nil))
    }

    /// The builds simless runs define SIMLESS, so a kitless app's fixtures file
    /// (under `#if SIMLESS`) is left out of them by name.
    func testABuildWithoutTheKitLeavesOutTheFixturesFile() {
        XCTAssertEqual(Workspace.fixturesExclusion(kitInApp: true, fixturesFile: "Src/Simless/SimlessFixtures.swift"), [])
        XCTAssertEqual(Workspace.fixturesExclusion(kitInApp: false, fixturesFile: "Src/Simless/SimlessFixtures.swift"),
                       ["EXCLUDED_SOURCE_FILE_NAMES=$(inherited) SimlessFixtures.swift"])
    }

    /// Without the kit, the fixtures reach the host only in the previews dylib:
    /// it is built with no preview too, and when every preview is left out.
    func testWithoutTheKitThePreviewsDylibIsBuiltWithNoPreview() throws {
        var input = PatchScope.Input()
        input.sources = ["Notes.swift": "struct Notes {}\n"]
        var compiled = 0
        let none = try Previews.compileLeavingOut(input) { _, _ in compiled += 1; return "/tmp/previews.dylib" }
        XCTAssertNil(none.dylib)
        XCTAssertEqual(compiled, 0)
        let fixtures = try Previews.compileLeavingOut(input, alwaysBuild: true) { gen, _ in
            XCTAssertTrue(gen.calls.isEmpty)
            compiled += 1
            return "/tmp/previews.dylib"
        }
        XCTAssertEqual(fixtures.dylib, "/tmp/previews.dylib")
        XCTAssertEqual(compiled, 1)
    }

    /// A kitless host whose previews dylib is gone has no fixtures: reload builds.
    func testWithoutTheKitAMissingPreviewsDylibMakesReloadBuildTheApp() throws {
        let kitless = slot(builtWithKit: false)
        try FileManager.default.createDirectory(atPath: kitless.dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: kitless.dir) }
        try "/r/x".write(toFile: RuntimeHost.injectedRecord(kitless), atomically: true, encoding: .utf8)
        XCTAssertNil(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/x" }))
        try FileManager.default.removeItem(atPath: "\(Previews.dir(ws))/SimlessPreviews.dylib")
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kitless, files: [], currentRuntime: { "/r/x" }), "the fixtures weren't built")
    }

    /// An older simless rewrites the shared state without `builtWithKit`: the
    /// slot's folder still says the build has no kit.
    func testTheModeOutlivesARecordWithoutIt() throws {
        var kitless = slot(builtWithKit: nil)
        defer { try? FileManager.default.removeItem(atPath: kitless.dir) }
        try kitless.recordBuild(withKit: false)
        kitless.builtWithKit = nil
        // A record with no build doesn't take the marker a slot of the folder left before.
        XCTAssertTrue(kitless.kitInBuild)
        kitless.builtAt = 1
        XCTAssertFalse(kitless.kitInBuild)
        try kitless.recordBuild(withKit: true)
        kitless.builtWithKit = nil
        XCTAssertTrue(kitless.kitInBuild)
    }

    /// A kit moved out of kitDir is still the app's kit: one server, the app's.
    func testAKitElsewhereInTheSourcesIsFound() throws {
        try FileManager.default.createDirectory(atPath: "\(root!)/Src/Debug", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "\(Paths.toolRoot)/Templates/SimlessKit.swift", toPath: "\(root!)/Src/Debug/SimlessKit.swift")
        XCTAssertEqual(ws.findKit(), "Src/Debug/SimlessKit.swift")
        try FileManager.default.removeItem(atPath: "\(root!)/Src/Debug/SimlessKit.swift")
        try "@MainActor\nenum SimlessHost {\n}\n".write(toFile: "\(root!)/Src/Host.swift", atomically: true, encoding: .utf8)
        XCTAssertEqual(ws.findKit(), "Src/Host.swift")
        try "enum SimlessHostKind {}\n".write(toFile: "\(root!)/Src/Host.swift", atomically: true, encoding: .utf8)
        XCTAssertNil(ws.findKit())
    }

    /// reload follows the kit the build had, wherever it was, and a kit that
    /// appears among the edits, without reading every source.
    func testReloadFollowsAKitOutsideKitDir() throws {
        var kit = slot(builtWithKit: nil)
        defer { try? FileManager.default.removeItem(atPath: kit.dir) }
        let elsewhere = "\(root!)/Src/Host.swift"
        try "enum SimlessHost {}\n".write(toFile: elsewhere, atomically: true, encoding: .utf8)
        try kit.recordBuild(withKit: true, kitPath: "Src/Host.swift")
        XCTAssertNil(fullBuildReason(ws: ws, slot: kit, files: []))
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kit, files: [elsewhere]), "SimlessKit changed")
        try FileManager.default.removeItem(atPath: elsewhere)
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kit, files: []), "SimlessKit deleted")
        let kitless = slot(builtWithKit: false)
        try "enum SimlessHost {}\n".write(toFile: elsewhere, atomically: true, encoding: .utf8)
        XCTAssertEqual(fullBuildReason(ws: ws, slot: kitless, files: [elsewhere], currentRuntime: { "/r/x" }), "SimlessKit added")
    }
}
