// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// Xcode's JSON project format (`project.xcproj`), read like a project.pbxproj.
final class XCProjectTests: XCTestCase {
    var root: String!

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "simless-xcproj-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: "\(root!)/ios/App.xcodeproj", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root!)/ios/Packages/Kit", withIntermediateDirectories: true)
        try "".write(toFile: "\(root!)/ios/Packages/Kit/Package.swift", atomically: true, encoding: .utf8)
        // JSON5 the way Xcode 27 writes it: trailing commas, settings per configuration.
        try """
        {
          // a comment
          "packages": [
            { "kind": "local", "path": "Packages/Kit", },
            { "kind": "remote", "url": "https://example.com/remote", },
          ],
          "files": [
            { "kind": "folder", "path": "App", "target-membership": [ "App" ] },
            { "kind": "group", "path": "Tests", "children": [
              { "kind": "folder", "path": "UI", "target-membership": [ "AppUITests" ] },
              { "kind": "group", "name": "Virtual", "children": [
                { "kind": "folder", "path": "<PROJECT>/Shared", "target-membership": [ "App", "Watch" ] },
              ] },
            ] },
            { "kind": "group", "name": "Products", "children": [
              { "path": "<PRODUCTS>/App.app", "type": "wrapper.application" },
            ] },
          ],
          "targets": [
            { "name": "App", "product-type": "application" },
            { "name": "AppUITests", "product-type": "bundle.ui-testing" },
            { "name": "Watch", "product-type": "application", "build-settings": { "SDKROOT[config=Debug]": "watchos", "SDKROOT": "iphoneos" } },
            { "name": "Agg", "kind": "aggregate" },
          ],
          "build-settings": { "SDKROOT": "iphoneos", },
        }
        """.write(toFile: "\(root!)/ios/App.xcodeproj/project.xcproj", atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
    }

    func testReadsTargetsFoldersAndSDK() throws {
        let p = try XCTUnwrap(try XCProject.load("\(root!)/ios/App.xcodeproj"))
        XCTAssertEqual(Set(p.targets.keys), ["App", "AppUITests", "Watch"])
        XCTAssertEqual(p.targets["App"]?.folders, ["App", "Shared"])
        XCTAssertEqual(p.targets["AppUITests"]?.folders, ["Tests/UI"])
        XCTAssertEqual(p.targets["Watch"]?.folders, ["Shared"])
        XCTAssertEqual(p.targets.values.filter(\.isUITests).map(\.name), ["AppUITests"])
        XCTAssertEqual(p.targets["App"]?.sdkroot, "iphoneos")
        XCTAssertEqual(p.targets["Watch"]?.sdkroot, "watchos")
        XCTAssertEqual(p.packages, ["Packages/Kit"])
    }

    func testWorkspaceUsesTheJSONProject() throws {
        let ws = Workspace(root: root, config: Config(project: "ios/App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "",
                                                     kitDir: "ios/App/Simless", sourceDirs: ["ios/App"]))
        XCTAssertEqual(try Workspace.localPackages(root: root, project: ws.config.project), ["ios/Packages/Kit"])
        XCTAssertEqual(SimulatorLane.platform("Watch", ws: ws), "watchOS")
        XCTAssertEqual(SimulatorLane.platform("App", ws: ws), "iOS")
        XCTAssertEqual(UITestEngine.uiTestTargets(ws), ["AppUITests"])
    }

    func testNoJSONFileMeansAPBXProject() throws {
        XCTAssertNil(try XCProject.load("\(root!)/missing.xcodeproj"))
    }

    func testAnUnreadableFileThrowsInsteadOfFallingBack() throws {
        for (text, why) in [("{broken", "cannot read"), ("[1, 2]", "not a JSON object"), ("", "cannot read")] {
            try text.write(toFile: "\(root!)/ios/App.xcodeproj/project.xcproj", atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try XCProject.load("\(root!)/ios/App.xcodeproj")) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.hasPrefix("cannot read \(root!)/ios/App.xcodeproj/project.xcproj: "), message)
                XCTAssertTrue(message.contains(why) || why == "cannot read", message)
            }
        }
        // And so does a workspace over it, before any discovery can come back empty.
        try JSONEncoder().encode(Config(project: "ios/App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "",
                                        kitDir: "ios/App/Simless", sourceDirs: ["ios/App"]))
            .write(to: URL(fileURLWithPath: "\(root!)/.simless.json"))
        XCTAssertThrowsError(try Workspace.load(at: root))
    }

    func testTheFileIsParsedOnceUntilItChanges() throws {
        let bundle = "\(root!)/ios/App.xcodeproj"
        let path = "\(bundle)/project.xcproj"
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        let first = try XCTUnwrap(try XCProject.load(bundle))
        // Same mtime, different bytes: a re-parse would see them, the cache doesn't.
        try #"{ "targets": [] }"#.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        XCTAssertEqual(try XCProject.load(bundle)?.targets.count, first.targets.count)
        try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(5)], ofItemAtPath: path)
        XCTAssertEqual(try XCProject.load(bundle)?.targets.count, 0)
    }

    private func uiProject(_ extra: String = "") throws -> Workspace {
        try """
        { "targets": [ { "name": "App", "product-type": "application" }, { "name": "UI", "product-type": "bundle.ui-testing" } ],
          "files": [ { "kind": "folder", "path": "UITests", "target-membership": ["UI"], \(extra) },
                     { "kind": "file", "path": "Loose/Extra.swift", "target-membership": ["UI/compile-sources", "App/compile-sources"] } ] }
        """.write(toFile: "\(root!)/ios/App.xcodeproj/project.xcproj", atomically: true, encoding: .utf8)
        for f in ["UITests/Keep.swift", "UITests/Sub/Gone.swift", "UITests/Skip.swift", "Loose/Extra.swift"] {
            try FileManager.default.createDirectory(atPath: ("\(root!)/ios/\(f)" as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try "".write(toFile: "\(root!)/ios/\(f)", atomically: true, encoding: .utf8)
        }
        return Workspace(root: root, config: Config(project: "ios/App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "",
                                                   kitDir: "ios/App/Simless", sourceDirs: ["ios/App"]))
    }

    func testMembershipExceptionsKeepExcludedFilesOutOfUISources() throws {
        let ws = try uiProject(#""membership-exceptions": [ { "target": "UI", "exclusions": ["Skip.swift", "Sub"] } ]"#)
        let sources = try XCTUnwrap(ws.xcproject).swiftSources(of: "UI", projectDir: ws.projectDir)
        XCTAssertEqual(sources, ["\(ws.projectDir)/Loose/Extra.swift", "\(ws.projectDir)/UITests/Keep.swift"])
        XCTAssertEqual(try XCTUnwrap(ws.xcproject).notes, [])
    }

    func testInclusionsAddFilesForATargetOutsideTheFolderMembership() throws {
        let ws = try uiProject(#""membership-exceptions": [ { "target": "UI", "inclusions": ["Sub/Gone.swift"], "exclusions": ["Keep.swift"] } ]"#)
        XCTAssertTrue(try XCTUnwrap(ws.xcproject).swiftSources(of: "UI", projectDir: ws.projectDir).contains("\(ws.projectDir)/UITests/Sub/Gone.swift"))
    }

    func testUnsupportedMembershipFallsBackToTheWholeFolderWithANote() throws {
        for extra in [#""file-types": ["swift"]"#, #""opaque-folders": ["Sub"]"#,
                      #""membership-exceptions": [ { "target": "UI", "exclusions": ["Skip.swift"], "platforms": ["ios"] } ]"#] {
            let ws = try uiProject(extra)
            let project = try XCTUnwrap(ws.xcproject)
            XCTAssertEqual(project.notes.count, 1, extra)
            XCTAssertEqual(project.swiftSources(of: "UI", projectDir: ws.projectDir).count, 4, extra)   // whole folder + the loose file
        }
    }

    func testSimulatorAndMacSDKNames() {
        XCTAssertEqual(SimulatorLane.platform(sdk: "iphonesimulator"), "iOS")
        XCTAssertEqual(SimulatorLane.platform(sdk: "watchsimulator"), "watchOS")
        XCTAssertEqual(SimulatorLane.platform(sdk: "appletvsimulator"), "tvOS")
        XCTAssertEqual(SimulatorLane.platform(sdk: "xrsimulator"), "visionOS")
        XCTAssertEqual(SimulatorLane.platform(sdk: "xros"), "visionOS")
        XCTAssertEqual(SimulatorLane.platform(sdk: "macosx"), "macOS")
    }

    func testAnSDKRootThatCantBeResolvedAssumesIOSWithANote() {
        let p = XCProject(json: [
            "configurations": [["name": "Debug", "file": "Debug.xcconfig"]],
            "targets": [
                ["name": "Literal", "product-type": "bundle.unit-test", "build-settings": ["SDKROOT": "iphoneos"]],
                ["name": "Conditional", "product-type": "bundle.unit-test", "build-settings": ["SDKROOT[config=Debug][arch=arm64]": "watchos", "SDKROOT": "iphoneos"]],
                ["name": "Release", "product-type": "bundle.unit-test", "build-settings": ["SDKROOT": "watchos", "SDKROOT[config=Release]": "iphoneos"]],
                ["name": "FromXcconfig", "product-type": "bundle.unit-test"],
            ]])
        XCTAssertFalse(p.targets["Literal"]!.sdkAssumed)
        XCTAssertFalse(p.targets["Release"]!.sdkAssumed)
        XCTAssertEqual(p.targets["Release"]?.sdkroot, "watchos")
        XCTAssertTrue(p.targets["Conditional"]!.sdkAssumed)
        XCTAssertTrue(p.targets["FromXcconfig"]!.sdkAssumed)
        XCTAssertEqual(p.notes.count, 2)
    }

    func testAUITargetWithNoTestsIsKeptSoItCanBeReported() throws {
        try """
        { "targets": [ { "name": "UI", "product-type": "bundle.ui-testing" } ],
          "files": [ { "kind": "folder", "path": "UITests", "target-membership": ["UI"] } ] }
        """.write(toFile: "\(root!)/ios/App.xcodeproj/project.xcproj", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(root!)/ios/UITests", withIntermediateDirectories: true)
        try "struct Helper {}".write(toFile: "\(root!)/ios/UITests/Helper.swift", atomically: true, encoding: .utf8)
        let ws = Workspace(root: root, config: Config(project: "ios/App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "",
                                                     kitDir: "ios/App/Simless", sourceDirs: ["ios/App"]))
        let targets = UITestEngine.targets(ws, includingUnbuilt: true)
        XCTAssertEqual(targets.map(\.name), ["UI"])
        XCTAssertTrue(UITestEngine.tests(in: targets[0]).isEmpty)
        // Not asked for: a note. Asked for by name: an error.
        XCTAssertEqual(try UITestEngine.reportEmpty(targets, inScheme: ["UI"], filters: []), ["UI"])
        XCTAssertThrowsError(try UITestEngine.reportEmpty(targets, inScheme: ["UI"], filters: ["UI/Foo"])) { error in
            XCTAssertTrue(String(describing: error).contains("no UI tests found in UI"), "\(error)")
        }
    }
}
