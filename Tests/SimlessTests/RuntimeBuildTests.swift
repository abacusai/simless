// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// The cache of SimlessRuntime builds: a build is reused only by the compiler
/// that made it, since its module loads only there.
final class RuntimeBuildTests: XCTestCase {
    let sources = [(path: "/r/Runtime.swift", mtime: "1"), (path: "/r/interpose.c", mtime: "2")]

    func testTheStampFollowsTheSwiftCompiler() {
        let a = RuntimeBuild.stamp(version: "1.0", xcode: "Xcode 27.0", swiftc: "Apple Swift version 6.4", sources: sources)
        let b = RuntimeBuild.stamp(version: "1.0", xcode: "Xcode 27.0", swiftc: "Apple Swift version 6.4.1", sources: sources)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, RuntimeBuild.stamp(version: "1.0", xcode: "Xcode 27.0", swiftc: "Apple Swift version 6.4", sources: sources))
    }

    func testTheStampFollowsTheSources() {
        let a = RuntimeBuild.stamp(version: "1.0", xcode: "X", swiftc: "S", sources: sources)
        let b = RuntimeBuild.stamp(version: "1.0", xcode: "X", swiftc: "S", sources: sources + [(path: "/t/SimlessKit.swift", mtime: "3")])
        XCTAssertNotEqual(a, b)
    }

    /// The tools' versions are kept per Xcode: another Xcode or toolchain reads them again.
    func testTheToolVersionsAreKeptPerXcodeAndToolchain() {
        let a = RuntimeBuild.toolsKey(developerDir: "/Applications/Xcode.app/Contents/Developer", toolchains: nil)
        XCTAssertEqual(a, RuntimeBuild.toolsKey(developerDir: "/Applications/Xcode.app/Contents/Developer", toolchains: nil))
        XCTAssertNotEqual(a, RuntimeBuild.toolsKey(developerDir: "/Applications/Xcode-beta.app/Contents/Developer", toolchains: nil))
        XCTAssertNotEqual(a, RuntimeBuild.toolsKey(developerDir: "/Applications/Xcode.app/Contents/Developer", toolchains: "swift"))
    }

    /// A build folder with a library and no module is not a usable runtime.
    func testABuildNeedsItsModule() throws {
        let dir = NSTemporaryDirectory() + "simless-runtime-build-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        FileManager.default.createFile(atPath: "\(dir)/SimlessRuntime.dylib", contents: Data())
        XCTAssertFalse(RuntimeBuild.isBuilt(dir))
        FileManager.default.createFile(atPath: "\(dir)/SimlessRuntime.swiftmodule", contents: Data())
        XCTAssertTrue(RuntimeBuild.isBuilt(dir))
    }

    /// The key never stands for "no Xcode": it names the developer folder in use.
    func testTheToolsCacheNamesTheDeveloperFolder() {
        XCTAssertFalse(RuntimeBuild.developerDir.isEmpty)
        XCTAssertTrue(RuntimeBuild.toolsCache.hasPrefix("\(Paths.cache)/runtime/tools-"))
        XCTAssertNotEqual(RuntimeBuild.toolsKey(developerDir: RuntimeBuild.developerDir, toolchains: nil), RuntimeBuild.toolsKey(developerDir: "", toolchains: nil))
    }

    func testAModuleFromAnotherCompilerIsRecognized() {
        XCTAssertTrue(Patch.isModuleFromAnotherCompiler("error: module compiled with Swift 6.3 cannot be imported by the Swift 6.4 compiler: /x/SimlessRuntime.swiftmodule"))
        XCTAssertTrue(Patch.isModuleFromAnotherCompiler("error: cannot load module 'SimlessRuntime' built with SDK 'iphoneos26.0' when using SDK 'iphoneos27.2'"))
        XCTAssertFalse(Patch.isModuleFromAnotherCompiler("error: cannot find 'Foo' in scope"))
    }
}
