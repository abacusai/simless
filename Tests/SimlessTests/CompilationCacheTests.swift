// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

import XCTest
@testable import simless

/// Worktrees share one compilation cache by default. Builds hold a shared lock on it, and nothing deletes it while one
/// does: deleting it under a build (or several building side by side) crashed Xcode's build service ("The Xcode build
/// system has crashed").
final class CompilationCacheTests: XCTestCase {
    private func workspace(_ name: String, cache: String? = nil) -> Workspace {
        var config = Config(project: "App.xcodeproj", scheme: "App", appTarget: "App", testTarget: "AppTests", kitDir: "App/Simless", sourceDirs: ["App"])
        config.compilationCache = cache
        return Workspace(root: NSTemporaryDirectory() + "simless-cas-\(name)-" + UUID().uuidString, config: config)
    }

    private func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "simless-cas-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    func testModeResolutionIsEnvThenConfigThenShared() {
        typealias M = CompilationCacheMode
        XCTAssertEqual(M.resolve(env: nil, config: nil), .shared)
        XCTAssertEqual(M.resolve(env: nil, config: "worktree"), .worktree)
        XCTAssertEqual(M.resolve(env: "off", config: "worktree"), .off, "the environment wins")
        XCTAssertEqual(M.resolve(env: "shared", config: "off"), .shared)
        XCTAssertEqual(M.resolve(env: "bogus", config: "off"), .off, "an unknown value counts as unset")
        XCTAssertEqual(M.resolve(env: "bogus", config: "bogus"), .shared)
    }

    func testBuildSettingsFollowTheMode() {
        let ws = workspace("a")
        let shared = ws.buildSettings(for: .shared), own = ws.buildSettings(for: .worktree), off = ws.buildSettings(for: .off)
        XCTAssertTrue(shared.contains("COMPILATION_CACHE_CAS_PATH=\(Paths.cache)/CompilationCache"))
        XCTAssertTrue(shared.contains("COMPILATION_CACHE_ENABLE_CACHING=YES"))
        XCTAssertTrue(own.contains("COMPILATION_CACHE_CAS_PATH=\(ws.work)/CompilationCache"))
        XCTAssertEqual(own.filter { $0.hasPrefix("COMPILATION_CACHE_CAS_PATH=") }.count, 1)
        XCTAssertTrue(off.contains("COMPILATION_CACHE_ENABLE_CACHING=NO"))
        XCTAssertFalse(off.contains { $0.hasPrefix("COMPILATION_CACHE_CAS_PATH=") })
        XCTAssertFalse(Workspace.sharedSettings.contains { $0.hasPrefix("COMPILATION_CACHE") })
        XCTAssertNotEqual(workspace("a").worktreeCompilationCache, workspace("b").worktreeCompilationCache)
    }

    func testTheMarkerMovesASharedWorktreeToItsOwnCache() throws {
        let ws = workspace("m")
        XCTAssertEqual(ws.cacheMode, .shared)
        try mkdirp(ws.work)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: ws.work) }
        FileManager.default.createFile(atPath: ws.cacheFallbackMarker, contents: nil)
        XCTAssertEqual(ws.cacheMode, .worktree)
        XCTAssertEqual(ws.compilationCache, ws.worktreeCompilationCache)
        let off = workspace("o", cache: "off")
        XCTAssertEqual(off.cacheMode, .off)
    }

    func testDeletionIsSkippedWhileABuildHoldsTheCacheShared() throws {
        let dir = try tempDir()
        let cache = "\(dir)/CompilationCache", lockPath = "\(dir)/CompilationCache.lock"
        try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
        let build = try XCTUnwrap(FileLock(path: lockPath))
        build.lockShared()
        XCTAssertFalse(Cleanup.removeSharedCache(path: cache, lockPath: lockPath, why: "test"))
        XCTAssertTrue(exists(cache), "a build is using it")
        // Another build may join meanwhile; the exclusive try still fails.
        let other = try XCTUnwrap(FileLock(path: lockPath))
        other.lockShared()
        build.unlock()
        XCTAssertFalse(Cleanup.removeSharedCache(path: cache, lockPath: lockPath, why: "test"))
        other.unlock()
        XCTAssertTrue(Cleanup.removeSharedCache(path: cache, lockPath: lockPath, why: "test"))
        XCTAssertFalse(exists(cache))
    }

    func testExclusiveLockBlocksBuildsAndUpgradeWorksWithoutOthers() throws {
        let dir = try tempDir()
        let lockPath = "\(dir)/x.lock"
        let mine = try XCTUnwrap(FileLock(path: lockPath)), rival = try XCTUnwrap(FileLock(path: lockPath))
        mine.lockShared()
        XCTAssertTrue(mine.tryExclusive(), "own shared hold doesn't block its upgrade")
        XCTAssertFalse(rival.tryExclusive())
        mine.unlock()
        XCTAssertTrue(rival.tryExclusive())
    }

    func testRenameThenDeleteLeavesNothingAndNoHalfTreeAtThePath() throws {
        let dir = try tempDir()
        let cache = "\(dir)/CompilationCache"
        try FileManager.default.createDirectory(atPath: "\(cache)/sub", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(cache)/sub/f", contents: Data([1]))
        let trash = try XCTUnwrap(Cleanup.trashAndRemove(cache))
        XCTAssertNotEqual(trash, cache)
        XCTAssertTrue(trash.hasPrefix(cache + ".trash-"))
        XCTAssertFalse(exists(cache))
        XCTAssertFalse(exists(trash))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir), [])
        XCTAssertNil(Cleanup.trashAndRemove(cache), "nothing to remove")
    }

    func testAPoisonedCacheClearsOnlyThatWorktreesCache() throws {
        let dir = try tempDir()
        let mine = "\(dir)/mine/CompilationCache", other = "\(dir)/other/CompilationCache"
        for d in [mine, other] { try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
        var builds = 0
        let r = Cleanup.retryingPoisonedCache(mine) { () -> Shell.Result in
            builds += 1
            return builds == 1 ? Shell.Result(code: 65, out: "error: compilation cache poisoned") : Shell.Result(code: 0, out: "")
        }
        XCTAssertEqual(r.code, 0)
        XCTAssertEqual(builds, 2)
        XCTAssertFalse(exists(mine))
        XCTAssertTrue(exists(other), "another worktree's cache is never touched")
    }

    func testBuildServiceCrashAndPoisonDetection() {
        XCTAssertTrue(CompilationCache.isBuildServiceCrash("error: The Xcode build system has crashed. Build again to continue."))
        XCTAssertTrue(CompilationCache.isBuildServiceCrash("Exception Type: EXC_BAD_ACCESS (SIGBUS)"))
        XCTAssertFalse(CompilationCache.isBuildServiceCrash("error: cannot find 'x' in scope"))
        XCTAssertTrue(CompilationCache.isPoisoned("caching backend error: x"))
    }
}
