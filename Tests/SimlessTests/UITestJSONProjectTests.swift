// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// What UI test discovery and the package products of a UI test bundle read
/// from a project.xcproj, as they do from a project.pbxproj.
final class UITestJSONProjectTests: XCTestCase {
    var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "simless-json-ui-" + UUID().uuidString
        for (name, text) in ["App/App.swift": "", "Shared/Shared.swift": "", "UITests/A.swift": "", "UITests/Skip.swift": "",
                             "Elsewhere/B.swift": "", "AppUITests/C.swift": ""] {
            try FileManager.default.createDirectory(atPath: (("\(dir!)/\(name)") as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: "\(dir!)/\(name)", atomically: true, encoding: .utf8)
        }
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func project(_ extra: String = "") throws -> XCProject {
        let json = """
        { "files": [
            { "kind": "folder", "path": "App", "target-membership": [ "App" ] },
            { "kind": "folder", "path": "Shared", "target-membership": [ "App", "UI" ] },
            { "kind": "folder", "path": "UITests", "target-membership": [ "UI" ] \(extra) },
          ],
          "targets": [
            { "name": "App", "product-type": "application",
              "package-product-members": [ { "product-name": "Kit", "build-phase": { "build-phase": "frameworks" } } ] },
            { "name": "UI", "product-type": "bundle.ui-testing",
              "package-product-members": [ { "product-name": "Support", "build-phase": { "build-phase": "frameworks" } }, { "name": "no product name" } ] },
            { "name": "AppUITests", "product-type": "bundle.ui-testing" },
          ] }
        """
        return XCProject(json: try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8), options: .json5Allowed) as? [String: Any]))
    }

    func testSourcesComeFromFoldersAndExceptions() throws {
        let p = try project(#", "membership-exceptions": [ { "target": "UI", "exclusions": ["Skip.swift"] } ]"#)
        let sources = UITestEngine.sourceFiles(target: "UI", pbx: "", json: p, projectDir: dir, root: dir, uiSources: nil)
        XCTAssertEqual(sources, ["\(dir!)/Shared/Shared.swift", "\(dir!)/UITests/A.swift"])
    }

    func testTheFolderNamedLikeTheTargetOnlyWhenTheProjectListsNothing() throws {
        let p = try project()
        XCTAssertEqual(UITestEngine.sourceFiles(target: "AppUITests", pbx: "", json: p, projectDir: dir, root: dir, uiSources: nil), ["\(dir!)/AppUITests/C.swift"])
        XCTAssertEqual(UITestEngine.sourceFiles(target: "AppUITests", pbx: "", json: p, projectDir: dir, root: dir, uiSources: "Elsewhere"), ["\(dir!)/Elsewhere/B.swift"])
    }

    /// A file the app compiles too stays in the record of its build.
    func testOnlyFilesNoOtherTargetCompilesAreUIOnly() throws {
        let p = try project()
        let sources = UITestEngine.sourceFiles(target: "UI", pbx: "", json: p, projectDir: dir, root: dir, uiSources: nil)
        XCTAssertEqual(UITestEngine.uiOnly(sources, pbx: "", json: p, projectDir: dir),
                       ["\(dir!)/UITests/A.swift", "\(dir!)/UITests/Skip.swift"])
    }

    func testPackageProductsAreFoundLikeUnnamedOnes() throws {
        let p = try project()
        XCTAssertEqual(p.targets["UI"]?.packageProducts, ["Support"])
        let manifest = PackageManifest(name: "Core", products: ["Support"], macOS: nil, localDependencies: [], remoteDependencies: [])
        let linked = try UITestEngine.linkedProducts(target: "UI", pbx: "", json: p, projectDir: dir, localPackages: ["/repo/Core"], manifest: { _ in manifest })
        XCTAssertEqual(linked.map(\.name), ["Support"])
        XCTAssertEqual(linked.map(\.packageDir), ["/repo/Core"])
        // No local package declares it, say a remote one: an error that names the product, never a crash.
        XCTAssertThrowsError(try UITestEngine.linkedProducts(target: "UI", pbx: "", json: p, projectDir: dir, localPackages: [], manifest: { _ in manifest })) {
            XCTAssertTrue(String(describing: $0).contains("Support"), "\($0)")
        }
    }

    func testMissingSourcesReasonNamesTheJSONFolders() throws {
        let p = try project()
        let why = UITestEngine.missingSourcesReason(target: "UI", pbx: "", json: p, project: "App.xcodeproj", projectDir: dir, uiSources: nil)
        XCTAssertTrue(why.contains("synchronized folders (Shared, UITests)") || why.contains("synchronized folders (UITests, Shared)"), why)
    }
}
